import Foundation
import Speech
import AVFoundation

/// 从 ReplayKit 广播扩展接收系统音频并做流式识别。
///
/// 音频通过 `127.0.0.1` 的 TCP 传送（见 `AudioSocket.swift`），不走 App Group，
/// 因此免费证书签名的包也能用——只要广播扩展被正确嵌入 App。
///
/// 用法：用户从控制中心启动「RTranslator 系统音频」后，在页面上点开始；
/// 客户端会自动连接（广播没开时每 0.4 秒重试一次，直到用户停止）。
@MainActor
final class SystemAudioSource: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var transcript = ""
    @Published private(set) var errorMessage: String?
    /// 已经连上广播扩展。
    @Published private(set) var isBroadcastRunning = false
    /// 启动后一帧音频都没收到过。
    @Published private(set) var isWaitingForAudio = false

    /// 识别到新语句时回调（已做完增量合并）。
    var onTranscript: ((String) -> Void)?

    private var client: AudioSocketClient?
    private var watchdog: Timer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var lastEmittedText = ""
    private var receivedSamples = false

    /// 包内是否真的带了广播扩展。没有的话控制中心永远看不到这一项，
    /// 这是「点了没反应」最常见的原因，先于其他诊断告诉用户。
    static var broadcastExtensionInstalled: Bool {
        guard let pluginsURL = Bundle.main.builtInPlugInsURL else { return false }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: pluginsURL.path)) ?? []
        return entries.contains { $0.hasSuffix(".appex") }
    }

    func start(locale: Locale) async {
        guard !isActive else { return }
        errorMessage = nil
        receivedSamples = false
        isBroadcastRunning = false

        do {
            try await requestSpeechAuthorization()
            try startRecognition(locale: locale)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        let client = AudioSocketClient()
        client.onConnected = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.isBroadcastRunning = true
                self.errorMessage = nil
            }
        }
        client.onDisconnected = { [weak self] in
            Task { @MainActor in
                self?.isBroadcastRunning = false
            }
        }
        client.onAudio = { [weak self] samples in
            Task { @MainActor in
                self?.append(samples)
            }
        }
        self.client = client

        transcript = ""
        lastEmittedText = ""
        isActive = true
        client.start()

        // 8 秒还没收到一帧音频，按三种可能分别给指引，不让用户干等 60 秒。
        isWaitingForAudio = true
        watchdog = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive, !self.receivedSamples else { return }
                if !Self.broadcastExtensionInstalled {
                    self.errorMessage = "当前安装包没带广播扩展，控制中心里不会出现「RTranslator 系统音频」。先用「麦克风外放」模式，或换带扩展的构建。"
                } else if self.isBroadcastRunning {
                    self.errorMessage = "已连上广播但没收到声音：请确认正在播放有声音的内容（受 DRM 保护的音乐/视频抓不到音频）。"
                } else {
                    self.errorMessage = "还没连上广播：下拉打开控制中心 → 长按「屏幕录制」→ 选「RTranslator 系统音频」→ 开始直播，再回到这里。"
                }
            }
        }
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        isWaitingForAudio = false
        watchdog?.invalidate()
        watchdog = nil
        client?.stop()
        client = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isBroadcastRunning = false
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

        // 音频全部来自 socket，不需要 AVAudioEngine，也不碰麦克风。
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

    /// 扩展送来的是 16kHz 单声道 Float32 采样，可以直接喂给识别器。
    private func append(_ samples: [Float]) {
        guard isActive, !samples.isEmpty, let request = recognitionRequest else { return }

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
}
