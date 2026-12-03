import Foundation
import AVFoundation
import Speech

enum SpeechServiceError: LocalizedError {
    case speechAuthorizationDenied
    case microphoneDenied
    case recognizerUnavailable
    case alreadyListening
    case engineStartFailed([String])

    var errorDescription: String? {
        switch self {
        case .speechAuthorizationDenied:
            return "未获得语音识别权限，请在系统设置中开启。"
        case .microphoneDenied:
            return "未获得麦克风权限，请在系统设置中开启。"
        case .recognizerUnavailable:
            return "当前语言或设备不支持语音识别。"
        case .alreadyListening:
            return "已经在聆听中。"
        case .engineStartFailed(let details):
            var lines = ["麦克风启动失败，已自动试过 \(details.count) 套音频配置："]
            lines.append(contentsOf: details.map { "· " + $0 })
            lines.append("按常见程度：先关掉正在用麦克风的 App（通话、会议、录音、语音输入）再点一次；不行就断开蓝牙耳机再试。")
            return lines.joined(separator: "\n")
        }
    }
}

/// 音频线程与主线程之间的识别请求盒子。
///
/// 一次语音识别最长约 1 分钟，到期要换新请求接着识别。把请求放进带锁的盒子，
/// 麦克风 tap 就能一直往「当前那个请求」里塞音频，换请求时不用拆 tap、不用重启引擎。
final class RecognitionRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request = request
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let current = request
        lock.unlock()
        current?.append(buffer)
    }
}

/// 基于 Apple Speech 框架的语音识别。
/// 在 iOS 原型中替代 RTranslator 的 Whisper ONNX 推理；后续可替换为同一协议下的 Whisper 引擎。
///
/// 真机启动失败的教训（对讲机报 `com.apple.coreaudio.avfaudio 561145187`）：
/// 那是 `AVAudioEngine.start()` 起不了输入 IO 的 `'!rec'`，不是权限问题。
/// 所以这里不再「一套配置硬顶」，而是按 `AudioSessionController.recordingCandidates`
/// 逐套尝试、每套都新建引擎，并处理打断与路由变化，避免一次失败后永久失败。
@MainActor
final class SpeechRecognitionService: ObservableObject {
    @Published private(set) var transcript: String = ""
    @Published private(set) var isListening: Bool = false
    @Published private(set) var authorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined
    /// 过程状态（正在聆听 / 被打断 / 自动续接），给界面直接显示。
    @Published private(set) var statusText: String = "准备就绪"
    @Published private(set) var lastErrorText: String?

    private let requestBox = RecognitionRequestBox()
    private var audioEngine: AVAudioEngine?
    private var tapInstalled = false
    private var recognizer: SFSpeechRecognizer?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var currentLocale: Locale = Locale(identifier: "en-US")
    private var wantsListening = false
    private var rotationCount = 0
    private var recoveriesInARow = 0
    private var lastRotationAt: Date?
    private var observers: [NSObjectProtocol] = []

    /// 全 App 只允许一个识别实例持有麦克风。
    /// 「对讲机」和「系统音频 → 麦克风外放」各有一个实例，两个 AVAudioEngine 同时抢输入时，
    /// 后启动的那个会直接报 `'!rec'`——看着像系统问题，其实是自己占了自己。
    private static weak var activeInstance: SpeechRecognitionService?

    func requestAuthorization() async {
        let status = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        authorizationStatus = status
    }

    func start(locale: Locale) async throws {
        guard authorizationStatus == .authorized else {
            throw SpeechServiceError.speechAuthorizationDenied
        }
        guard await Self.requestMicrophonePermission() else {
            throw SpeechServiceError.microphoneDenied
        }
        guard !isListening else { throw SpeechServiceError.alreadyListening }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw SpeechServiceError.recognizerUnavailable
        }

        self.recognizer = recognizer
        currentLocale = locale
        lastErrorText = nil
        transcript = ""
        rotationCount = 0
        recoveriesInARow = 0
        lastRotationAt = nil

        // 别的页面还在录就先把它停掉，不然两个引擎抢麦克风，后启动的必然 '!rec'
        if let other = Self.activeInstance, other !== self {
            other.stop()
        }
        Self.activeInstance = self

        try await startAudioAndRecognition(recognizer: recognizer)
        wantsListening = true
        isListening = true
        installObservers()
    }

    func stop() {
        wantsListening = false
        isListening = false
        if Self.activeInstance === self { Self.activeInstance = nil }
        removeObservers()
        recognitionTask?.cancel()
        recognitionTask = nil
        requestBox.set(nil)
        teardownAudio()
        AudioSessionController.shared.deactivate()
        statusText = "已停止"
    }

    /// 出错时给界面显示的现场信息。
    var diagnosticsText: String {
        var lines = [AudioSessionController.shared.diagnosticsText]
        lines.append("识别语言：\(currentLocale.identifier)")
        lines.append("引擎运行：\(audioEngine?.isRunning == true ? "是" : "否") · 已续接 \(rotationCount) 次")
        if let lastErrorText { lines.append("最近错误：\(lastErrorText)") }
        return lines.joined(separator: "\n")
    }

    // MARK: - 启动

    /// 逐套音频配置尝试：配置通过 + 引擎起来 + 识别任务开起来，三步都成才算成功。
    private func startAudioAndRecognition(recognizer: SFSpeechRecognizer) async throws {
        var failures: [String] = []

        for attempt in AudioSessionController.recordingCandidates {
            do {
                try AudioSessionController.shared.apply(attempt)
                let engine = try startEngine()
                audioEngine = engine
                rotateRecognitionTask(with: recognizer)
                statusText = "正在聆听（\(attempt.note)）"
                return
            } catch {
                failures.append("\(attempt.summary) → \(AudioSessionController.describe(error))")
                teardownAudio()
                AudioSessionController.shared.deactivate()
                // 系统释放音频 IO 需要一点时间，立刻重设会拿到同一个错
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }

        throw SpeechServiceError.engineStartFailed(failures)
    }

    /// 每次都新建引擎：失败过的 AVAudioEngine 会一直停在坏状态，接着用它会一直报同一个错。
    private func startEngine() throws -> AVAudioEngine {
        let session = AVAudioSession.sharedInstance()
        guard session.isInputAvailable else {
            throw AudioSessionError.invalidInputFormat(sampleRate: session.sampleRate, channels: 0)
        }
        // 控制中心里把「麦克风」按静音后，引擎照样能起来但一个采样都没有，先解掉。
        if AVAudioApplication.shared.isInputMuted {
            try? AVAudioApplication.shared.setInputMuted(false)
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioSessionError.invalidInputFormat(sampleRate: format.sampleRate, channels: format.channelCount)
        }

        let box = requestBox
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            box.append(buffer)
        }
        engine.prepare()

        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }

        tapInstalled = true
        return engine
    }

    private func teardownAudio() {
        if let engine = audioEngine {
            if engine.isRunning { engine.stop() }
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
        }
        tapInstalled = false
        audioEngine = nil
    }

    // MARK: - 识别任务

    private func rotateRecognitionTask(with recognizer: SFSpeechRecognizer) {
        let now = Date()
        // 两次续接间隔太短，说明识别器压根没在出结果（离线模型缺失、网络不通），
        // 计数用来兜住「无限续接」。
        if let last = lastRotationAt, now.timeIntervalSince(last) < 1.5 {
            recoveriesInARow += 1
        }
        lastRotationAt = now

        recognitionTask?.cancel()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        // 默认允许走服务器：部分语言没有离线识别模型，强制离线会直接失败
        request.requiresOnDeviceRecognition = false
        requestBox.set(request)

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                self?.handle(result: result, error: error)
            }
        }
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?) {
        guard wantsListening else { return }

        if let result, !result.bestTranscription.formattedString.isEmpty {
            transcript = result.bestTranscription.formattedString
            recoveriesInARow = 0
        }

        let finished = (result?.isFinal == true) || error != nil
        guard finished else { return }

        let recoverable = error.map(Self.isRecoverable) ?? true
        if recoverable, recoveriesInARow < 6, let recognizer {
            // 单次识别约 1 分钟上限，到点自动接上，用户不用重新点「开始聆听」
            rotateRecognitionTask(with: recognizer)
            rotationCount += 1
            statusText = "正在聆听（已自动续接 \(rotationCount) 次）"
            return
        }

        lastErrorText = error.map(Self.describeSpeech) ?? "语音识别中断了，重新点一次「开始聆听」。"
        stop()
    }

    /// 1110 没听到声音、203 重试、216 被取消这类都只是「本次请求结束」，换一个请求接着录就行。
    static func isRecoverable(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == "kAFAssistantErrorDomain" {
            return [203, 216, 1101, 1107, 1110].contains(ns.code)
        }
        return ns.code == 216 || ns.code == 301
    }

    static func describeSpeech(_ error: Error) -> String {
        let ns = error as NSError
        let text = ns.localizedDescription
        let lower = text.lowercased()
        if ns.domain == "kAFAssistantErrorDomain" && ns.code == 1110 {
            return "没听到声音（1110）：确认麦克风没被静音，说话离手机近一点。"
        }
        if lower.contains("no speech") {
            return "没听到声音：确认麦克风没被静音，说话离手机近一点。"
        }
        if lower.contains("not authorized") || lower.contains("denied") || ns.code == 1101 {
            return "语音识别未授权：到「设置 → RTranslator iOS → 语音识别」打开。"
        }
        if lower.contains("network") || lower.contains("internet") || lower.contains("connection") {
            return "语音识别需要网络：该语言的离线模型可能还没下载完。"
        }
        return text
    }

    // MARK: - 打断与路由变化

    private func installObservers() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleInterruption(note) }
        })
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleConfigurationChange(note) }
        })
    }

    private func removeObservers() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            statusText = "被系统打断（来电或其他 App 占用麦克风），结束后自动续上"
        case .ended:
            guard wantsListening else { return }
            Task { await resume() }
        @unknown default:
            break
        }
    }

    private func handleConfigurationChange(_ note: Notification) {
        guard wantsListening, let recognizer else { return }
        statusText = "音频路由变化（蓝牙/耳机切换），正在重连麦克风…"
        teardownAudio()
        Task {
            do {
                try await startAudioAndRecognition(recognizer: recognizer)
            } catch {
                lastErrorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                stop()
            }
        }
    }

    private func resume() async {
        guard let recognizer else { return }
        statusText = "正在恢复聆听…"
        do {
            try await startAudioAndRecognition(recognizer: recognizer)
            statusText = "正在聆听（已恢复）"
        } catch {
            lastErrorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            stop()
        }
    }

    private static func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
