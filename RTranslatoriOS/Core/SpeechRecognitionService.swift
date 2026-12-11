import Foundation
import AVFoundation
import Speech

enum CaptureMode: String {
    case streaming = "实时"
    case segmented = "分段"
    case capture = "采集"
}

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
            var lines = ["麦克风启动失败，实时 / 分段 / 采集三条通道都没起来："]
            lines.append(contentsOf: details.map { "· " + $0 })
            lines.append("点下面的「麦克风自检」跑一遍五层检测（权限 / 会话 / AudioQueue / RemoteIO / AVCapture），报告可以直接复制。")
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

/// 基于 Apple Speech 框架的语音识别（实时流式 + 分段兜底）。
///
/// 真机踩过的坑：对讲机报 `com.apple.coreaudio.avfaudio 561145187`。
/// 那是 `AVAudioEngine.start()` 起不了输入 IO 的 `'!rec'`，不是权限问题。
/// 诊断面板抓到的现场是「输入路由=空、入路=0，但输入可用=是」——
/// 会话激活后输入路由还没建立就启引擎，五套类别组合都会报同一个错。
///
/// 现在的启动顺序：激活 → 等路由（≤1s，顺带把内置麦克风设为首选）→ 启引擎（失败间隔 250ms 重试 3 次）。
/// 全线失败时不再只报错，而是切到 `AVAudioRecorder` 分段模式（4 秒一段整段识别），
/// 这条链路走 AudioQueue、不经过 AVAudioEngine 的 RemoteIO，是另一条真正独立的通道。
@MainActor
final class SpeechRecognitionService: ObservableObject {
    @Published private(set) var transcript: String = ""
    @Published private(set) var isListening: Bool = false
    @Published private(set) var authorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined
    /// 过程状态（正在聆听 / 被打断 / 自动续接），给界面直接显示。
    @Published private(set) var statusText: String = "准备就绪"
    @Published private(set) var lastErrorText: String?
    @Published private(set) var captureMode: CaptureMode = .streaming
    /// 实时通道失败后有没有试过分段兜底（用来把「采集模式」这一行显示准）。
    @Published private(set) var fallbackAttempted = false
    /// 四层自检报告。点「麦克风自检」才有内容。
    @Published private(set) var selfCheckReport: String?
    @Published private(set) var isSelfChecking = false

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
    private var lastStartFailure: String?

    // 分段兜底
    private var recorder: AVAudioRecorder?
    private var recorderVariant: RecorderVariant = .pcm16
    private var segmentTimer: Timer?
    private var segmentTasks: [SFSpeechRecognitionTask] = []
    private var segmentIndex = 0
    private let chunkSeconds: TimeInterval = 4

    // 采集兜底（AVCaptureSession）
    private var captureRecorder: CaptureAudioRecorder?
    private var captureTimer: Timer?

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
        lastStartFailure = nil
        fallbackAttempted = false
        transcript = ""
        rotationCount = 0
        recoveriesInARow = 0
        lastRotationAt = nil

        // 别的页面还在录就先停掉，不然两个引擎抢麦克风，后启动的必然 '!rec'
        if let other = Self.activeInstance, other !== self {
            other.stop()
        }
        Self.activeInstance = self
        wantsListening = true

        var failures: [String] = []
        do {
            try await startStreaming(recognizer: recognizer, failures: &failures)
            captureMode = .streaming
            statusText = "正在聆听（实时）"
        } catch {
            // 实时通道全挂：先退到 AVAudioRecorder 分段模式
            fallbackAttempted = true
            do {
                try await startSegmented(recognizer: recognizer)
                captureMode = .segmented
                statusText = "正在聆听（分段模式：每 \(Int(chunkSeconds)) 秒一句）"
            } catch {
                let segmentNote = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                failures.append("分段兜底：\(segmentNote)")

                // AudioQueue 也挂：最后试 AVCaptureSession。
                // 它走媒体采集服务，不经过 AVAudioSession 的 RemoteIO / AudioQueue 启动路径，
                // 前两条被系统拒绝时这一条往往还能用。
                do {
                    try await startCapture()
                    captureMode = .capture
                    statusText = "正在聆听（采集模式：每 \(Int(chunkSeconds)) 秒一句）"
                } catch {
                    wantsListening = false
                    Self.activeInstance = nil
                    let captureNote = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    failures.append("采集兜底：\(captureNote)")
                    failures.append("结论：三条录音链路（RemoteIO / AudioQueue / AVCapture）全被拒。"
                        + "点「麦克风自检」看五层结果。")
                    lastStartFailure = failures.joined(separator: "\n")
                    throw SpeechServiceError.engineStartFailed(failures)
                }
            }
        }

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
        stopSegmented()
        stopCapture()
        AudioSessionController.shared.deactivate()
        statusText = "已停止"
    }

    /// 出错时给界面显示的现场信息。
    var diagnosticsText: String {
        var lines = [AudioSessionController.shared.diagnosticsText]
        lines.append("识别语言：\(currentLocale.identifier)")
        lines.append("采集模式：\(captureModeText)")
        lines.append("引擎运行：\(audioEngine?.isRunning == true ? "是" : "否") · 已续接 \(rotationCount) 次")
        if let lastStartFailure { lines.append("启动失败明细：\n\(lastStartFailure)") }
        if let lastErrorText { lines.append("最近错误：\(lastErrorText)") }
        return lines.joined(separator: "\n")
    }

    private var captureModeText: String {
        if isListening {
            switch captureMode {
            case .streaming: return "实时（AVAudioEngine）"
            case .segmented: return "分段（AVAudioRecorder，每 \(Int(chunkSeconds)) 秒一段）"
            case .capture: return "采集（AVCaptureSession，每 \(Int(chunkSeconds)) 秒一段）"
            }
        }
        if fallbackAttempted { return "实时 / 分段 / 采集三条通道都失败（当前未采集）" }
        return "未启动"
    }

    /// 四层自检：权限 → 会话 → AudioQueue → RemoteIO，结果给用户直接复制。
    func runSelfCheck() async {
        guard !isSelfChecking else { return }
        isSelfChecking = true
        defer { isSelfChecking = false }
        // 自检要独占麦克风，先把自己停掉，否则自检结果会被「自己占自己」污染
        let wasListening = isListening
        if wasListening { stop() }
        selfCheckReport = await MicSelfCheck.run()
    }

    // MARK: - 实时通道（AVAudioEngine）

    /// 逐套音频配置尝试：配置通过 + 路由就位 + 引擎起来，三步都成才算成功。
    private func startStreaming(recognizer: SFSpeechRecognizer, failures: inout [String]) async throws {
        for (index, attempt) in AudioSessionController.recordingCandidates.enumerated() {
            do {
                // 第一次不用先把会话放掉：没有任何东西要释放，反而会打乱刚建好的路由
                try await AudioSessionController.shared.activate(attempt, resetFirst: index > 0)

                let routeReady = await AudioSessionController.shared.waitForInputRoute()
                let snapshot = AudioSessionController.shared.snapshot()
                guard routeReady else {
                    failures.append("\(attempt.summary) → 输入路由没建立（\(snapshot)）")
                    AudioSessionController.shared.deactivate()
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    continue
                }

                let engine = try await startEngineRetrying()
                audioEngine = engine
                rotateRecognitionTask(with: recognizer)
                statusText = "正在聆听（实时）"
                return
            } catch {
                failures.append("\(attempt.summary) → \(AudioSessionController.describe(error))\n   现场：\(AudioSessionController.shared.snapshot())")
                teardownAudio()
                AudioSessionController.shared.deactivate()
                // 系统释放音频 IO 需要一点时间，立刻重设会拿到同一个错
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }

        throw SpeechServiceError.engineStartFailed(failures)
    }

    /// 引擎启动是整条链路上最脆的一步，单独重试几次；每次都换新引擎。
    private func startEngineRetrying(tries: Int = 3) async throws -> AVAudioEngine {
        var lastError: Error = AudioSessionError.invalidInputFormat(sampleRate: 0, channels: 0)
        for index in 0..<tries {
            do {
                return try startEngine()
            } catch {
                lastError = error
                teardownAudio()
                if index < tries - 1 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }
        throw lastError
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
        // 路由刚建立时 outputFormat 可能还是 0 声道，退回 inputFormat 再试一次。
        var format = input.outputFormat(forBus: 0)
        if format.sampleRate <= 0 || format.channelCount == 0 {
            format = input.inputFormat(forBus: 0)
        }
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

    // MARK: - 分段兜底（AVAudioRecorder）

    /// AVAudioEngine 全线失败时的另一条通道：AudioQueue 录音 → 每 4 秒切一段整段识别。
    /// 延迟约 4–6 秒，但能保证「至少能用」。
    ///
    /// 这里必须把两种失败分清楚，否则会误导排查方向：
    /// - `prepareToRecord() == false`：文件/参数不合规，是 App 自己的问题；
    /// - 会话能激活、路由在、`record()` 还是 false：才是系统层拒绝开麦。
    private func startSegmented(recognizer: SFSpeechRecognizer) async throws {
        let attempt = AudioSessionAttempt(
            category: .playAndRecord,
            mode: .default,
            options: [.defaultToSpeaker],
            note: "分段兜底录音"
        )

        var lastError: Error = SegmentError.cannotRecord
        for variant in RecorderVariant.allCases {
            for round in 0..<2 {
                do {
                    try await AudioSessionController.shared.activate(attempt, resetFirst: round > 0)
                    let ready = await AudioSessionController.shared.waitForInputRoute(timeout: 0.8)
                    guard ready else {
                        throw SegmentError.routeMissing(AudioSessionController.shared.snapshot())
                    }

                    let candidate = try makeRecorder(variant: variant)
                    let prepared = candidate.prepareToRecord()
                    guard prepared else {
                        throw SegmentError.prepareFailed(variant.label)
                    }
                    guard candidate.record() else {
                        throw SegmentError.cannotRecord
                    }
                    // 等 0.8 秒确认真的在写数据，不然「能创建但录不到」会被误判成成功
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    let time = candidate.currentTime
                    guard time > 0.3 else {
                        candidate.stop()
                        throw SegmentError.noSamples(currentTime: time)
                    }

                    recorder = candidate
                    recorderVariant = variant
                    scheduleSegmentTimer()
                    return
                } catch {
                    lastError = error
                    teardownAudio()
                    AudioSessionController.shared.deactivate()
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
        }
        throw lastError
    }

    enum RecorderVariant: String, CaseIterable {
        case pcm16
        case aac

        var label: String {
            switch self {
            case .pcm16: return "PCM 16k 单声道 .wav"
            case .aac: return "AAC 16k 单声道 .m4a"
            }
        }

        var fileExtension: String { self == .pcm16 ? "wav" : "m4a" }

        var settings: [String: Any] {
            switch self {
            case .pcm16:
                return [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM),
                    AVSampleRateKey: 16_000.0,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                ]
            case .aac:
                return [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: 16_000.0,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 32_000,
                ]
            }
        }
    }

    private func segmentedDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rtr-segments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeRecorder(variant: RecorderVariant) throws -> AVAudioRecorder {
        segmentIndex += 1
        let name = String(format: "seg-%03d", segmentIndex) + "." + variant.fileExtension
        let url = segmentedDirectory().appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        let recorder = try AVAudioRecorder(url: url, settings: variant.settings)
        recorder.isMeteringEnabled = false
        return recorder
    }

    private func scheduleSegmentTimer() {
        segmentTimer?.invalidate()
        segmentTimer = Timer.scheduledTimer(withTimeInterval: chunkSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let recognizer = self.recognizer else { return }
                self.rotateSegment(with: recognizer)
            }
        }
    }

    private func rotateSegment(with recognizer: SFSpeechRecognizer) {
        guard wantsListening, let current = recorder else { return }
        current.stop()
        let finished = current.url

        // 立刻开下一段，尽量少漏音；开不起来就等下一次
        if let next = try? makeRecorder(variant: recorderVariant),
           next.prepareToRecord(),
           next.record() {
            recorder = next
        } else {
            recorder = nil
        }

        recognizeSegment(finished, with: recognizer)
    }

    private func recognizeSegment(_ url: URL, with recognizer: SFSpeechRecognizer) {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        request.addsPunctuation = true

        let task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            Task { @MainActor in
                guard let self else { return }
                defer { try? FileManager.default.removeItem(at: url) }
                guard let result, result.isFinal else { return }
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                self.transcript = self.transcript.isEmpty ? text : self.transcript + " " + text
            }
        }
        segmentTasks.append(task)
        if segmentTasks.count > 12 { segmentTasks.removeFirst() }
    }

    private func stopSegmented() {
        segmentTimer?.invalidate()
        segmentTimer = nil
        recorder?.stop()
        recorder = nil
        segmentTasks.forEach { $0.cancel() }
        segmentTasks.removeAll()
    }

    enum SegmentError: LocalizedError {
        case cannotRecord
        case prepareFailed(String)
        case routeMissing(String)
        case noSamples(currentTime: TimeInterval)

        var errorDescription: String? {
            switch self {
            case .cannotRecord:
                return "AVAudioRecorder 起不来（record() 返回 false）：会话已激活、路由还在，但系统不给开麦。"
            case .prepareFailed(let variant):
                return "AVAudioRecorder 准备失败（prepareToRecord 返回 false，\(variant)）：文件参数不被接受，是 App 侧的配置问题。"
            case .routeMissing(let snapshot):
                return "分段通道拿不到输入路由（\(snapshot)）。"
            case .noSamples(let currentTime):
                return "AVAudioRecorder 能创建但录不到声音（\(String(format: "%.2f", currentTime)) 秒）：麦克风可能真的被别的进程占着。"
            }
        }
    }

    // MARK: - 采集兜底（AVCaptureSession）

    /// 前两条音频 IO 链路都被拒时的最后一条通道。
    /// AVCaptureSession 走媒体采集服务，不用 AVAudioSession 的 IO 启动路径，
    /// 所以 `record()=false` + `engine.start()='!rec'` 时它往往仍能拿到采样。
    private func startCapture() async throws {
        // 分段兜底失败时会话可能还激活着，会和采集抢硬件
        AudioSessionController.shared.deactivate()
        try? await Task.sleep(nanoseconds: 300_000_000)

        let recorder = CaptureAudioRecorder()
        do {
            try recorder.start()
        } catch {
            throw CaptureFallbackError.cannotStart(error.localizedDescription)
        }
        // 0.6 秒确认真的在出采样，别把「能 startRunning 但录不到」当成功
        try? await Task.sleep(nanoseconds: 600_000_000)
        let count = recorder.sampleCount()
        guard count >= 2_400 else {
            recorder.stop()
            throw CaptureFallbackError.noSamples(count: count)
        }

        captureRecorder = recorder
        scheduleCaptureTimer()
    }

    private func scheduleCaptureTimer() {
        captureTimer?.invalidate()
        captureTimer = Timer.scheduledTimer(withTimeInterval: chunkSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let recognizer = self.recognizer else { return }
                self.rotateCapture(with: recognizer)
            }
        }
    }

    private func rotateCapture(with recognizer: SFSpeechRecognizer) {
        guard wantsListening else { return }
        // 上一段结束时没接上：这一 tick 先尝试重开，别让采集永久停住
        if captureRecorder == nil {
            let retry = CaptureAudioRecorder()
            if (try? retry.start()) != nil { captureRecorder = retry }
            return
        }
        guard let current = captureRecorder else { return }

        let samples = current.stop()
        segmentIndex += 1
        let url = segmentedDirectory().appendingPathComponent(String(format: "cap-%03d.wav", segmentIndex))
        if samples.count > 1_600 {
            try? CaptureAudioRecorder.writeWAV(samples, to: url)
            recognizeSegment(url, with: recognizer)
        }

        // 立刻接上下一段；起不来就等下一次 tick 再试，而不是整个功能停掉
        let next = CaptureAudioRecorder()
        captureRecorder = (try? next.start()) != nil ? next : nil
    }

    private func stopCapture() {
        captureTimer?.invalidate()
        captureTimer = nil
        _ = captureRecorder?.stop()
        captureRecorder = nil
    }

    enum CaptureFallbackError: LocalizedError {
        case cannotStart(String)
        case noSamples(count: Int)

        var errorDescription: String? {
            switch self {
            case .cannotStart(let detail):
                return "AVCaptureSession 起不来（\(detail)）：媒体采集服务也拒绝了这个进程。"
            case .noSamples(let count):
                return "AVCaptureSession 能运行但 0.6 秒只拿到 \(count) 个采样：麦克风硬件没有被真正打开。"
            }
        }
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
        guard wantsListening, captureMode == .streaming else { return }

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
            guard wantsListening, captureMode == .streaming else { return }
            Task { await resume() }
        @unknown default:
            break
        }
    }

    private func handleConfigurationChange(_ note: Notification) {
        guard wantsListening, captureMode == .streaming, let recognizer else { return }
        statusText = "音频路由变化（蓝牙/耳机切换），正在重连麦克风…"
        teardownAudio()
        Task {
            var failures: [String] = []
            do {
                try await startStreaming(recognizer: recognizer, failures: &failures)
                statusText = "正在聆听（实时）"
            } catch {
                lastErrorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                stop()
            }
        }
    }

    private func resume() async {
        guard let recognizer else { return }
        statusText = "正在恢复聆听…"
        var failures: [String] = []
        do {
            try await startStreaming(recognizer: recognizer, failures: &failures)
            statusText = "正在聆听（实时）"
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
