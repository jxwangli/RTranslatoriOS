import Foundation
import AVFoundation

/// 监听并配置音频输出路由。
/// 使用 playAndRecord + allowBluetooth/allowBluetoothA2DP，使手机麦克风采集与蓝牙耳机输出可同时工作。
@MainActor
final class AudioRouteManager: ObservableObject {
    @Published private(set) var currentOutputName: String = "未知"
    @Published private(set) var currentOutputs: [AVAudioSessionPortDescription] = []

    private var routeObserver: NSObjectProtocol?

    init() {
        refresh()
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    deinit {
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
        }
    }

    /// 只刷新路由信息，不再在这里改音频会话。
    ///
    /// 早前这里在页面出现时就 `setCategory(.playAndRecord, mode: .voiceChat, …)` 并激活，
    /// 用户再点「开始聆听」时等于第二次配置会话，中间状态不干净；
    /// 失败后 AVAudioEngine 停在坏状态，之后再点也一直报 `'!rec'`。
    /// 现在会话统一由 `AudioSessionController` 在真正开始录音时配置。
    func configure() {
        refresh()
    }

    func refresh() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        currentOutputs = outputs
        currentOutputName = outputs.first?.portName ?? "未知输出"
    }

    var isBluetoothOutput: Bool {
        currentOutputs.contains { output in
            output.portType == .bluetoothHFP ||
            output.portType == .bluetoothA2DP ||
            output.portType == .bluetoothLE
        }
    }
}
