import Foundation
import AVFoundation

/// 音频会话的一套「起点配置」。
struct AudioSessionAttempt: Equatable {
    let category: AVAudioSession.Category
    let mode: AVAudioSession.Mode
    let options: AVAudioSession.CategoryOptions
    /// 人话说明，直接显示在诊断面板里。
    let note: String

    var summary: String {
        let cat = category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let modeText = mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        let opts = Self.optionNames(options)
        return "\(cat)/\(modeText)" + (opts.isEmpty ? "" : "[\(opts.joined(separator: ","))]")
    }

    static func optionNames(_ options: AVAudioSession.CategoryOptions) -> [String] {
        var names: [String] = []
        if options.contains(.mixWithOthers) { names.append("mixWithOthers") }
        if options.contains(.duckOthers) { names.append("duckOthers") }
        if options.contains(.allowBluetooth) { names.append("allowBluetooth") }
        if options.contains(.allowBluetoothA2DP) { names.append("allowBluetoothA2DP") }
        if options.contains(.defaultToSpeaker) { names.append("defaultToSpeaker") }
        if options.contains(.allowAirPlay) { names.append("allowAirPlay") }
        return names
    }
}

enum AudioSessionError: LocalizedError {
    case invalidInputFormat(sampleRate: Double, channels: AVAudioChannelCount)

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat(let sampleRate, let channels):
            return "麦克风输入格式异常（\(Int(sampleRate)) Hz / \(channels) 声道）：音频会话没有真正激活，或输入被其他 App 占着。"
        }
    }
}

/// 统一管理音频会话。
///
/// 早前对讲机、朗读、路由三处各写一份
/// `setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker])`，
/// 这份组合有两个真机上的坑：
/// 1. `.voiceChat` 会走语音处理（回声消除）通道，和 `.allowBluetoothA2DP` 同时出现时，
///    系统建不起输入 IO，`AVAudioEngine.start()` 直接抛 `'!rec'`（561145187）；
/// 2. 会话在页面 `task` 里被提前激活，用户再点「开始」时是第二次 setCategory + setActive，
///    中间状态不干净；失败后引擎停在坏状态，之后再点也一直失败。
///
/// 现在改成「候选列表 + 逐个尝试 + 每次新建引擎」，并把真正生效的那套记录给诊断面板。
@MainActor
final class AudioSessionController {
    static let shared = AudioSessionController()

    /// 按「最贴合对讲机需求」到「最能起来」排序。
    static let recordingCandidates: [AudioSessionAttempt] = [
        .init(category: .playAndRecord,
              mode: .voiceChat,
              options: [.allowBluetooth, .defaultToSpeaker],
              note: "语音通话（带回声消除），蓝牙耳机走 HFP"),
        .init(category: .playAndRecord,
              mode: .default,
              options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker],
              note: "通用录音 + 蓝牙播放"),
        .init(category: .playAndRecord,
              mode: .voiceChat,
              options: [.defaultToSpeaker],
              note: "语音通话，不用蓝牙（耳机可能是它抢走了输入）"),
        .init(category: .playAndRecord,
              mode: .default,
              options: [.defaultToSpeaker],
              note: "只用手机麦克风 + 扬声器"),
        .init(category: .record,
              mode: .measurement,
              options: [],
              note: "纯录音兜底（只录不放，朗读会没声音）"),
    ]

    private(set) var appliedAttempt: AudioSessionAttempt?

    private init() {}

    /// 应用一套配置并真正激活会话。失败抛错，调用方换下一套。
    func apply(_ attempt: AudioSessionAttempt) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(attempt.category, mode: attempt.mode, options: attempt.options)
        try session.setActive(true, options: [])
        appliedAttempt = attempt
    }

    /// 带等待的激活。
    ///
    /// 先放下旧 IO → 等 60ms → setCategory → setActive → 再等 80ms，
    /// 之后由调用方 `waitForInputRoute()` 确认路由真的就位再启引擎。
    ///
    /// 第一次尝试不要先 deactivate：真机上连续 setActive(false)/(true) 会打乱路由，
    /// 也容易把用户正在播的音乐掐掉。只有重试时才需要「先松手」。
    func activate(_ attempt: AudioSessionAttempt, resetFirst: Bool = true) async throws {
        let session = AVAudioSession.sharedInstance()
        if resetFirst {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        try session.setCategory(attempt.category, mode: attempt.mode, options: attempt.options)
        try session.setActive(true, options: [])
        appliedAttempt = attempt
        try? await Task.sleep(nanoseconds: 80_000_000)
    }

    /// 等输入路由真正建立起来（顺带把内置麦克风设为首选，避免被蓝牙输入顶掉）。
    @discardableResult
    func waitForInputRoute(timeout: TimeInterval = 1.0) async -> Bool {
        let session = AVAudioSession.sharedInstance()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !session.currentRoute.inputs.isEmpty, session.inputNumberOfChannels > 0 {
                return true
            }
            if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return !session.currentRoute.inputs.isEmpty && session.inputNumberOfChannels > 0
    }

    /// 一行现场快照，失败时附在错误信息里，不用连 Xcode 也能判断卡在哪。
    func snapshot() -> String {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: "+")
        let available = (session.availableInputs ?? []).map { $0.portType.rawValue }.joined(separator: "+")
        return "输入路由=\(route.isEmpty ? "空" : route)"
            + "｜可用输入=\(available.isEmpty ? "空" : available)"
            + "｜入路=\(session.inputNumberOfChannels)"
            + "｜\(Int(session.sampleRate))Hz"
    }

    /// 释放会话。失败重试前必须先松手，否则下一次 setActive 还是同一个错。
    func deactivate() {
        appliedAttempt = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 播放译文用。正在录音时绝对不能改类别——改了就把麦克风通道拆了。
    func ensurePlayback() {
        let session = AVAudioSession.sharedInstance()
        if session.category == .playAndRecord || session.category == .record {
            try? session.setActive(true, options: [])
            return
        }
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true, options: [])
    }

    // MARK: - 诊断

    /// 出错时直接显示在界面上的现场信息。用户截个图就能定位问题，不用连 Xcode 看日志。
    var diagnosticsText: String {
        let session = AVAudioSession.sharedInstance()
        var lines: [String] = []
        lines.append("生效配置：\(appliedAttempt?.summary ?? "无（会话未激活）")")
        if let appliedAttempt { lines.append("配置说明：\(appliedAttempt.note)") }
        lines.append("会话类别：\(session.category.rawValue)")
        lines.append("会话模式：\(session.mode.rawValue)")
        let options = AudioSessionAttempt.optionNames(session.categoryOptions)
        lines.append("类别选项：\(options.isEmpty ? "—" : options.joined(separator: ","))")
        lines.append("采样率：\(Int(session.sampleRate)) Hz · 入 \(session.inputNumberOfChannels) 路 · 出 \(session.outputNumberOfChannels) 路")
        lines.append("输入可用：\(session.isInputAvailable ? "是" : "否")")
        lines.append("输入路由：\(Self.routeText(session.currentRoute.inputs))")
        lines.append("输出路由：\(Self.routeText(session.currentRoute.outputs))")
        lines.append("麦克风权限：\(Self.recordPermissionText)")
        lines.append("输入静音：\(AVAudioApplication.shared.isInputMuted ? "是（麦克风被静音）" : "否")")
        lines.append("其他音频在播：\(session.isOtherAudioPlaying ? "是" : "否")")
        return lines.joined(separator: "\n")
    }

    static var recordPermissionText: String {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return "已允许"
        case .denied: return "已拒绝（去设置里打开）"
        case .undetermined: return "未询问"
        @unknown default: return "未知"
        }
    }

    private static func routeText(_ ports: [AVAudioSessionPortDescription]) -> String {
        guard !ports.isEmpty else { return "无" }
        return ports.map { "\($0.portName)[\($0.portType.rawValue)]" }.joined(separator: " / ")
    }

    /// 把 CoreAudio 的四字符错误码翻成能照着做的话。
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if let text = codeText(ns.code) { return text }
        return ns.localizedDescription
    }

    /// domain + code，方便直接对日志。
    static func nsCode(_ error: Error) -> String {
        let ns = error as NSError
        return "(\(ns.domain) \(ns.code))"
    }

    /// 输入路由是不是已经就位（有输入端口且通道数 > 0）。
    var isInputRouteReady: Bool {
        let session = AVAudioSession.sharedInstance()
        return !session.currentRoute.inputs.isEmpty && session.inputNumberOfChannels > 0
    }

    static func codeText(_ code: Int) -> String? {
        switch code {
        case 561_145_187: // '!rec'
            return "麦克风无法启动（561145187 / '!rec'）：音频会话没能打开输入通道。"
        case 561_017_449: // '!pla'
            return "音频输出无法启动（561017449 / '!pla'）：输出路由被别的 App 占用或正在切换。"
        case 561_015_905: // '!act'
            return "音频会话被占用（561015905 / '!act'）：有别的 App 正在独占音频，先切走再回来。"
        case 560_030_580: // '!cat'
            return "当前音频类别不支持这个操作（560030580 / '!cat'）：配置组合被系统拒绝。"
        case 560_557_684: // '!int'
            return "音频被系统打断（560557684 / '!int'）：来电或其他 App 抢走了音频。"
        default:
            return nil
        }
    }
}
