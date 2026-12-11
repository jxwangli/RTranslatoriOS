import Foundation
import AVFoundation
import UIKit
import CallKit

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
        lines.append("正在进行的通话：\(activeCallText())")
        lines.append("输入被静音：\(AVAudioApplication.shared.isInputMuted ? "是" : "否")")
        lines.append("")

        // MARK: 1 权限 —— 两条 API 的结果必须一致
        let audioGranted = AVAudioApplication.shared.recordPermission == .granted
        let audioPermText = permissionText()
        let capturePerm = AVCaptureDevice.authorizationStatus(for: .audio)
        lines.append("[1/5] 权限")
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
        lines.append("[2/5] 会话激活（record / measurement）")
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
        // record() 返回 false 也可能是「要求的采样率/格式不被当前输入设备接受」，
        // 不只是「别人占着麦」。所以把原生格式也试一遍，彻底分开这两种情况。
        lines.append("")
        lines.append("[3/5] AudioQueue 通道（AVAudioRecorder）")
        let nativeRate = session.sampleRate > 0 ? session.sampleRate : 48_000
        let nativeChannels = max(1, session.inputNumberOfChannels)
        let variants: [(String, [String: Any], String)] = [
            ("16k/单声道 PCM", [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: 16_000.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ], "wav"),
            ("原生 \(Int(nativeRate))Hz/\(nativeChannels)路 PCM", [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: nativeRate,
                AVNumberOfChannelsKey: nativeChannels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ], "wav"),
            ("原生 \(Int(nativeRate))Hz/\(nativeChannels)路 AAC", [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: nativeRate,
                AVNumberOfChannelsKey: nativeChannels,
                AVEncoderBitRateKey: 64_000,
            ], "m4a"),
        ]
        var queueOK = false
        for (index, variant) in variants.enumerated() {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("rtr-miccheck-\(index).\(variant.2)")
            try? FileManager.default.removeItem(at: url)
            do {
                let recorder = try AVAudioRecorder(url: url, settings: variant.1)
                let prepared = recorder.prepareToRecord()
                let started = recorder.record()
                var line = "  \(variant.0)：prepare=\(prepared) · record=\(started)"
                if started {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    let time = recorder.currentTime
                    line += " · 0.7s 后 \(String(format: "%.2f", time))s"
                    if time > 0.05 { queueOK = true }
                    recorder.stop()
                }
                lines.append(line)
            } catch {
                lines.append("  \(variant.0)：创建失败 \(error.localizedDescription) \(code(error))")
            }
            try? FileManager.default.removeItem(at: url)
            try? await Task.sleep(nanoseconds: 150_000_000)
        }

        // MARK: 4 RemoteIO 通道
        lines.append("")
        lines.append("[4/5] RemoteIO 通道（AVAudioEngine）")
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

        // MARK: 5 AVCapture 通道 —— 唯一不经过 AVAudioSession IO 启动路径的链路
        // 先放掉上面激活的 record 会话，否则它会和采集会话抢同一个硬件。
        session.stopAndRelease()
        try? await Task.sleep(nanoseconds: 300_000_000)
        lines.append("")
        lines.append("[5/5] AVCaptureSession 通道（媒体采集服务，独立于上面两条）")
        var captureOK = false
        do {
            let capture = CaptureAudioRecorder()
            try capture.start()
            try? await Task.sleep(nanoseconds: 800_000_000)
            let count = capture.stop().count
            captureOK = count >= 3_200 // 0.8 秒 @16kHz，至少 0.2 秒有效样本
            lines.append("  startRunning 成功 · 0.8s 收到 \(count) 个 16k 采样（约 \(String(format: "%.2f", Double(count) / 16_000.0)) 秒）")
        } catch {
            lines.append("  失败：\(error.localizedDescription)")
        }

        session.stopAndRelease()

        // MARK: 结论
        lines.append("")
        lines.append("==== 结论 ====")
        lines.append("权限=\(audioPermText) · 路由=\(routeOK ? "有" : "无") · AudioQueue=\(queueOK ? "通" : "拒") · RemoteIO=\(engineOK ? "通" : "拒") · AVCapture=\(captureOK ? "通" : "拒")")
        if engineOK || queueOK {
            lines.append("→ 至少有一条音频 IO 通道能开麦，功能可用（走不通的那条会被自动跳过）。")
        } else if captureOK {
            lines.append("→ 两条音频 IO 链路都被拒，但 AVCaptureSession 能录到声音：")
            lines.append("  硬件和系统都正常，问题只在 App 的音频会话 IO；对讲机会自动切到「采集模式」，功能可用。")
            lines.append("  这条结论同时说明权限、蓝牙、语音控制都不是原因，不用再逐项折腾设置。")
        } else if routeOK {
            lines.append("→ 路由和权限都正常，但两条录音链路一起被拒：这是系统层面拒绝本进程开麦，不是 App 配置问题。")
            lines.append("   按顺序处理：")
            lines.append("   1. 设置 → 辅助功能 → 语音控制：关掉（它会一直占着麦克风）")
            lines.append("   2. 设置 → 辅助功能 → 声音识别：关掉（同上）")
            lines.append("   3. 把蓝牙彻底关掉再试：HFP 耳机可能一直占着一路输入")
            lines.append("   4. 控制中心确认没有在录屏/直播；没有通话、会议、微信语音在后台")
            lines.append("   5. 设置 → 屏幕使用时间 → 内容与隐私限制 → 隐私 → 麦克风：确认没设为「不允许」")
            lines.append("   6. 设置 → 隐私与安全性 → 麦克风 → RTranslator 关掉再打开（清掉这份授权记录）")
            lines.append("   7. 还不行：设置 → 通用 → 传输或还原 iPhone → 还原 → 还原位置与隐私，然后重开 App 重新允许")
            lines.append("   8. 最后再重启手机（CoreAudio 卡死的状态只有重启能清）")
            lines.append("")
            lines.append("   另外：对讲机页的「改用键盘听写」不经过本 App 麦克风，可以先用来保证翻译能用。")
        } else {
            lines.append("→ 会话连输入路由都没拿到：先把别的音频 App 全部退出，再点一次自检。")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 小工具

    private static func activeCallText() -> String {
        let observer = CXCallObserver()
        let live = observer.calls.filter { !$0.hasEnded }
        return live.isEmpty ? "无" : "\(live.count) 通（正在占用麦克风）"
    }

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
