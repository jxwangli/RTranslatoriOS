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

    /// 在录音/播放前调用，允许系统把输出路由到已连接的蓝牙耳机。
    func configure() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        )
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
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
