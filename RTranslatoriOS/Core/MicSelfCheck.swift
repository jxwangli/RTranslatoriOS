import Foundation
import AVFoundation
import UIKit

/// 麦克风「到底卡在哪一层」的现场自检。
///
/// 真机上出现过这种状态：输入路由明明在（MicrophoneBuiltIn / 1 路 / 48 kHz），权限已允许，
/// 没有其他音频在播，但 `AVAudioEngine`（AudioUnit RemoteIO）和 `AVAudioRecorder`（AudioQueue）
/// 两条完全独立的链路同时被拒绝开麦。
///
/// 这两条链路走的是不同的客户端类型，能被同时拒掉，只剩一种解释：**系统层拒绝了这个进程**。
/// 常见来源：
/// - 设置 → 辅助功能 → 语音控制 / 声音识别 常驻占用麦克风；
/// - 控制中心正在录屏/直播，或正在通话、会议、语音输入；
/// - 重签安装后 TCC 里的授权记录与当前签名对不上（界面显示「已允许」，底层却按未授权处理）。
///
/// 所以自检把四层依次试一遍，产出可以直接复制发出来的报告，不用猜。
@MainActor
enum MicSelfCheck {

    /// 跑完整自检，返回报告文本。
    static func run() async -> String {
        var lines: [String] = []
        lines.append("==== RTranslator 麦克风自检 ====")
        lines.append("时间：\(stamp())")
        lines.append("设备：\(deviceModel()) · iOS \(UIDevice.current.systemVersion)")
        lines.append("Bundle：\(Bundle.main.bundleIdentifier ?? "?")")
        lines.append("前台：\(UIApplication.shared.applicationState == .active ? "是" : "否（必须在前台才能录）")")
        lines.append("")

        // MARK: 1 权限 —— 两条 API 的结果必须一致
        let audioGranted = AVAudioApplication.shared.recordPermission == .granted
        let audioPermText = permissionText()
        let capturePerm = AVCaptureDevice.authorizationStatus(for: .audio)
        lines.append("[1/4] 权限")
        lines.append("  AVAudioApplication.recordPermission = \(audioPermText)")
        lines.append("  AVCaptureDevice.authorizationStatus(.audio) = \(text(capturePerm))")
        let permissionMismatch = audioGranted != (capturePerm == .authorized)
        if permissionMismatch {
            lines.append("  ⚠️ 两条结论不一致。若 AVCapture 侧是 notDetermined，只是没走过采集链路的授权，可忽略；")
            lines.append("     若一个是 granted 一个是 denied，就是 TCC 记录与当前签名对不上，底层会按未授权拒绝。")
        }

        // MARK: 2 会话
        let session = AVAudioSession.sharedInstance()
        var routeOK = false
        lines.append("")
        lines.append("[2/4] 会话激活（record / measurement）")
        do {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? await Task.sleep(nanoseconds: 80_000_000)
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setActive(true)
            try? await Task.sleep(nanoseconds: 400_000_000)
            let route = routeText(session.currentRoute.inputs)
            routeOK = !session.currentRoute.inputs.isEmpty && session.inputNumberOfChannels > 0
            lines.append("  setCategory + setActive 成功")
            lines.append("  输入路由=\(route) · 入 \(session.inputNumberOfChannels) 路 · \(Int(session.sampleRate))Hz")
            lines.append("  isInputAvailable=\(session.isInputAvailable ? "是" : "否")")
            if permissionMismatch {
                lines.append("  说明：底层把进程当成未授权，setActive 仍可能成功，但开麦一定会被拒")
            }
        } catch {
            lines.append("  失败：\(AudioSessionController.describe(error)) \(code(error))")
        }

        // MARK: 3 AudioQueue 通道
        lines.append("")
        lines.append("[3/4] AudioQueue 通道（AVAudioRecorder）")
        var queueOK = false
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rtr-miccheck.wav")
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            let prepared = recorder.prepareToRecord()
            let started = recorder.record()
            lines.append("  prepareToRecord=\(prepared) · record()=\(started)")
            if started {
                try? await Task.sleep(nanoseconds: 700_000_000)
                let time = recorder.currentTime
                lines.append("  0.7 秒后 currentTime=\(String(format: "%.2f", time))")
                queueOK = time > 0.05
                recorder.stop()
            }
        } catch {
            lines.append("  创建失败：\(error.localizedDescription) \(code(error))")
        }
        try? FileManager.default.removeItem(at: url)

        // MARK: 4 RemoteIO 通道
        lines.append("")
        lines.append("[4/4] RemoteIO 通道（AVAudioEngine）")
        var engineOK = false
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        lines.append("  inputNode.outputFormat=\(Int(format.sampleRate))Hz/\(format.channelCount)ch")
        do {
            engine.prepare()
            try engine.start()
            engineOK = engine.isRunning
            lines.append("  engine.start 成功 · isRunning=\(engine.isRunning)")
            engine.stop()
        } catch {
            lines.append("  失败：\(AudioSessionController.describe(error)) \(code(error))")
        }

        session.stopAndRelease()

        // MARK: 结论
        lines.append("")
        lines.append("==== 结论 ====")
        lines.append("权限=\(audioPermText) · 路由=\(routeOK ? "有" : "无") · AudioQueue=\(queueOK ? "通" : "拒") · RemoteIO=\(engineOK ? "通" : "拒")")
        if engineOK || queueOK {
            lines.append("→ 至少有一条通道能开麦，功能可用（走不通的那条会被自动跳过）。")
        } else if routeOK {
            lines.append("→ 路由和权限都正常，但两条录音链路一起被拒：这是系统层面拒绝本进程开麦，不是 App 配置问题。")
            lines.append("   按顺序处理：")
            lines.append("   1. 设置 → 辅助功能 → 语音控制：关掉（它会一直占着麦克风）")
            lines.append("   2. 设置 → 辅助功能 → 声音识别：关掉（同上）")
            lines.append("   3. 控制中心确认没有在录屏/直播；没有通话、会议、微信语音在后台")
            lines.append("   4. 设置 → 隐私与安全性 → 麦克风 → RTranslator 关掉再打开（清掉这份授权记录）")
            lines.append("   5. 还不行：设置 → 通用 → 传输或还原 iPhone → 还原 → 还原位置与隐私，然后重开 App 重新允许")
            lines.append("   6. 最后再重启手机（CoreAudio 卡死的状态只有重启能清）")
        } else {
            lines.append("→ 会话连输入路由都没拿到：先把别的音频 App 全部退出，再点一次自检。")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 小工具

    private static func permissionText() -> String {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return "granted"
        case .denied: return "denied"
        case .undetermined: return "undetermined"
        @unknown default: return "unknown"
        }
    }

    private static func text(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    private static func routeText(_ ports: [AVAudioSessionPortDescription]) -> String {
        guard !ports.isEmpty else { return "空" }
        return ports.map { $0.portType.rawValue }.joined(separator: "+")
    }

    private static func code(_ error: Error) -> String {
        let ns = error as NSError
        return "(\(ns.domain) \(ns.code))"
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: Date())
    }

    private static func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        return mirror.children.reduce(into: "") { result, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            result.append(Character(UnicodeScalar(UInt8(value))))
        }
    }
}

private extension AVAudioSession {
    /// 自检结束后把会话放掉，避免占着不放导致用户再点「开始」时状态不干净。
    func stopAndRelease() {
        try? setActive(false, options: .notifyOthersOnDeactivation)
    }
}
