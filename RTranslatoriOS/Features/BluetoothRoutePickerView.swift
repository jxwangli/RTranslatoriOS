import SwiftUI
import MediaPlayer

/// 系统音频路由选择器。用户可在弹出的列表中选择 AirPods、蓝牙耳机或扬声器。
/// 这是 Apple 公开 API；不需要 CoreBluetooth 权限。
struct BluetoothRoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsVolumeSlider = false
        view.showsRouteButton = true
        view.tintColor = .label
        view.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        return view
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}
