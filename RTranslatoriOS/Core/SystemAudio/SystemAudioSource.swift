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
    /// 广播扩展是否真的在跑（由扩展在 broadcastStarted 时置位，读共享内存）。
    @Published private(set) var isBroadcastRunning = false
    /// 启动后一帧音频都没收到过，说明广播没开或没在放声音。
    @Published private(set) var isWaitingForAudio = false

    /// 识别到新语句时回调（已做完增量合并）。
    var onTranscript: ((String) -> Void)?

    private var ringBuffer: SharedAudioRingBuffer?
    private var pollTimer: Timer?
    private var watchdog: Timer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var observerTokens: [NSObjectProtocol] = []
    private var lastEmittedText = ""
    private var receivedSamples = false

    deinit {
        pollTimer?.invalidate()
        watchdog?.invalidate()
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
        receivedSamples = false

        guard let rb = SharedAudioRingBuffer(isProducer: false) else {
            errorMessage = "无法打开 App Group 共享容器：当前签名没有 App Groups 能力（免费证书不支持），广播扩展和主 App 无法交换音频。"
            return
        }
        ringBuffer = rb
        isBroadcastRunning = rb.isActive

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

        // 8 秒还没收到一帧音频，基本可以断定广播没启动。
        // 不直接中断——用户可能先去开广播再回来，这里只给指引。
        isWaitingForAudio = true
        watchdog = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, !self.receivedSamples else { return }
                self.errorMessage = self.isBroadcastRunning
                    ? "广播已连接但没收到声音：请确认正在播放有声音的内容（受 DRM 保护的音乐/视频抓不到音频）。"
                    : "广播没有启动：请下拉打开控制中心 → 长按「屏幕录制」→ 选择「RTranslator 系统音频」→ 开始直播，再回到这里。"
            }
        }
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        isWaitingForAudio = false
        pollTimer?.invalidate()
        pollTimer = nil
        watchdog?.invalidate()
        watchdog = nil
        unregisterNotifications()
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
                          userInfo: [NSLocalizedDescriptionKey: "语音识别未授权：到「设置 → RTranslator iOS → 语音识别」打开后重试"])
        }
    }

    private func startRecognition(locale: Locale) throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw NSError(domain: "SystemAudioSource", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "该语言的语音识别当前不可用（离线模型未下载或系统不支持）"])
        }

        // 音频全部来自共享环形缓冲，不需要 AVAudioEngine，也不碰麦克风。
        // 早先版本为了拿 nativeFormat 启动了引擎并装了空 tap，等于白占一份麦克风，
        // 在没有麦克风的设备和通话场景下还会互相干扰。
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true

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
                if let error {
                    self.errorMessage = Self.describe(error)
                }
            }
        }

        recognitionRequest = request
        recognitionTask = task
    }

    /// SFSpeech 的报错基本都是英文枚举描述，翻成能照着做的中文。
    private static func describe(_ error: Error) -> String {
        let text = error.localizedDescription
        let lower = text.lowercased()
        if lower.contains("no speech") || lower.contains("1110") {
            return "没有检测到语音：确认广播已启动，且正在播放有声音的内容。"
        }
        if lower.contains("cancel") {
            return "识别被中断（广播停止或音频路由切换都会这样），重新点一次即可。"
        }
        if lower.contains("not authorized") || lower.contains("denied") {
            return "语音识别未授权：到「设置 → RTranslator iOS → 语音识别」打开。"
        }
        if lower.contains("network") || lower.contains("internet") {
            return "语音识别需要网络：该语言的离线模型可能还没下载完。"
        }
        return text
    }

    /// 把广播扩展写入的 16kHz mono 采样直接送给识别器。
    private func drainBuffer() {
        guard let ringBuffer, isActive else { return }
        isBroadcastRunning = ringBuffer.isActive

        let samples = ringBuffer.readAvailable()
        guard !samples.isEmpty, let request = recognitionRequest else { return }

        receivedSamples = true
        if isWaitingForAudio {
            isWaitingForAudio = false
            errorMessage = nil
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        channel.update(from: samples, count: samples.count)
        request.append(buffer)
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
