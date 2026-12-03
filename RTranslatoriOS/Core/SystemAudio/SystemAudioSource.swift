import Foundation
import Speech
import AVFoundation

/// 从 ReplayKit 广播扩展的共享环形缓冲区读取系统音频，
/// 并用 SFSpeechRecognizer 做流式语音识别。
///
/// 用法：用户从控制中心启动广播扩展后调用 start(locale:)；
/// 每次识别到完整语句会通过 onTranscript 回调，上层翻译并朗读。
@MainActor
final class SystemAudioSource: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var transcript = ""
    @Published private(set) var errorMessage: String?

    /// 识别到新语句时回调（已做完增量合并）。
    var onTranscript: ((String) -> Void)?

    private var ringBuffer: SharedAudioRingBuffer?
    private var pollTimer: Timer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    private var observerTokens: [NSObjectProtocol] = []
    private var lastEmittedText = ""

    deinit {
        pollTimer?.invalidate()
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    /// 检查 App Group 容器是否可用（广播扩展能否与主 App 共享数据）。
    static var appGroupAvailable: Bool {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SharedAudioRingBuffer.appGroupID
        ) != nil
    }

    func start(locale: Locale) async {
        guard !isActive else { return }
        errorMessage = nil

        guard let rb = SharedAudioRingBuffer(isProducer: false) else {
            errorMessage = "无法打开 App Group 共享容器，请检查广播扩展的 App Group 配置。"
            return
        }
        ringBuffer = rb

        do {
            try await requestSpeechAuthorization()
            try startRecognition(locale: locale)
        } catch {
            errorMessage = error.localizedDescription
            ringBuffer = nil
            return
        }

        transcript = ""
        lastEmittedText = ""
        isActive = true
        registerNotifications()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.drainBuffer() }
        }
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        pollTimer?.invalidate()
        pollTimer = nil
        unregisterNotifications()
        audioEngine?.stop()
        audioEngine = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        ringBuffer?.setRequestStop(true)
        ringBuffer = nil
    }

    // MARK: - Speech recognition

    private func requestSpeechAuthorization() async throws {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else {
            throw NSError(domain: "SystemAudioSource", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "语音识别未授权"])
        }
    }

    private func startRecognition(locale: Locale) throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw NSError(domain: "SystemAudioSource", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "该语言的语音识别当前不可用"])
        }

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in
            // 系统音频通过环形缓冲注入，不用麦克风 tap 的数据。
        }

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            Task { @MainActor in
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.transcript = text
                    if result.isFinal {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty && trimmed != self.lastEmittedText {
                            self.lastEmittedText = trimmed
                            self.onTranscript?(trimmed)
                        }
                    }
                }
                if error != nil {
                    self.errorMessage = error?.localizedDescription
                }
            }
        }

        engine.prepare()
        try engine.start()

        audioEngine = engine
        recognitionRequest = request
        recognitionTask = task
    }

    /// 把广播扩展写入的 16kHz mono 采样转换成 native 格式后送给识别器。
    private func drainBuffer() {
        guard let ringBuffer, isActive else { return }
        let samples = ringBuffer.readAvailable()
        guard !samples.isEmpty, let request = recognitionRequest else { return }

        guard let engine = audioEngine else { return }
        let nativeFormat = engine.inputNode.outputFormat(forBus: 0)
        let targetSampleRate = nativeFormat.sampleRate

        // 16kHz mono Float32 -> native format
        let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        if let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count)) {
            buffer.frameLength = AVAudioFrameCount(samples.count)
            if let channel = buffer.floatChannelData {
                for (index, sample) in samples.enumerated() { channel.pointee[index] = sample }
            }
            if Int(targetSampleRate) == 16_000 {
                request.append(buffer)
            } else if let converter = AVAudioConverter(from: sourceFormat, to: nativeFormat) {
                let ratio = targetSampleRate / 16_000
                let outCapacity = AVAudioFrameCount(Double(samples.count) * ratio)
                if let converted = AVAudioPCMBuffer(pcmFormat: nativeFormat, frameCapacity: outCapacity) {
                    var consumed = false
                    try? converter.convert(to: converted, error: nil) { _, outStatus in
                        if consumed { outStatus.pointee = .noDataNow }
                        else { outStatus.pointee = .haveData; consumed = true }
                        return buffer
                    }
                    request.append(converted)
                }
            }
        }
    }

    // MARK: - Darwin notifications

    private func registerNotifications() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center, Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let source = Unmanaged<SystemAudioSource>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in source.drainBuffer() }
            },
            DarwinNotifications.audioReady, nil, .deliverImmediately
        )
        CFNotificationCenterAddObserver(
            center, Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let source = Unmanaged<SystemAudioSource>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in source.stop() }
            },
            DarwinNotifications.broadcastStopped, nil, .deliverImmediately
        )
    }

    private func unregisterNotifications() {
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
    }
}
