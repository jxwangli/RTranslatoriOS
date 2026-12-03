import SwiftUI
import ReplayKit

/// 系统音频翻译：通过 ReplayKit 广播扩展捕获其他 App 的声音
/// （视频、音乐、通话等），识别 → 翻译 → 通过蓝牙耳机朗读。
///
/// 参考 voiceping-ai/ios-android-offline-speech-translation 的架构：
/// 广播扩展写 App Group 共享环形缓冲，主 App 读取后送语音识别。
@MainActor
struct SystemAudioTranslationView: View {
    @EnvironmentObject private var engineState: EngineState
    @EnvironmentObject private var audioRoute: AudioRouteManager
    @StateObject private var audioSource = SystemAudioSource()
    @StateObject private var synthesizer = SpeechSynthesizer()

    @State private var source: Language = .english
    @State private var target: Language = .chineseSimplified
    @State private var translatedText: String = ""

    /// 三个状态：没开始 / 开始了但广播没连上 / 广播连通。
    private var statusIcon: String {
        guard audioSource.isActive else { return "rectangle.on.rectangle" }
        return audioSource.isBroadcastRunning ? "waveform.path.ecg" : "hourglass"
    }

    private var statusColor: Color {
        guard audioSource.isActive else { return .secondary }
        return audioSource.isBroadcastRunning ? .green : .orange
    }

    private var statusTitle: String {
        guard audioSource.isActive else { return "未开始" }
        return audioSource.isBroadcastRunning ? "正在捕获系统音频" : "已开始识别，等待广播"
    }

    private var statusDetail: String {
        guard audioSource.isActive else { return "先启动广播，再点下面的按钮" }
        return audioSource.isBroadcastRunning
            ? "广播已连接，声音来自其他 App"
            : "控制中心里还没开广播，按下面的顺序操作"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Image(systemName: statusIcon)
                            .foregroundStyle(statusColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(statusTitle)
                            Text(statusDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if audioSource.isActive {
                            Button("停止") { audioSource.stop() }
                                .buttonStyle(.bordered)
                        }
                    }

                    if #available(iOS 16.0, *) {
                        HStack(spacing: 12) {
                            BroadcastPickerView()
                                .frame(width: 44, height: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("点左边图标启动广播")
                                Text("效果等同控制中心长按「屏幕录制」")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        Task { await audioSource.start(locale: source.speechLocale) }
                    } label: {
                        Label("开始识别系统音频", systemImage: "play.circle")
                    }
                    .disabled(audioSource.isActive)

                    if !SystemAudioSource.appGroupAvailable {
                        Text("当前签名没有 App Groups 能力，广播扩展与主 App 无法共享音频。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("音频来源")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("启动顺序")
                            .font(.caption.bold())
                        Text("1. 下拉打开控制中心，长按「屏幕录制」圆圈")
                        Text("2. 在列表里选「RTranslator 系统音频」→「开始直播」")
                        Text("3. 回到本页点「开始识别系统音频」")
                        Text("列表里没有这一项，说明当前安装包没带广播扩展（它需要单独的扩展 target 和 App Groups 能力，免费证书不支持）。")
                            .padding(.top, 2)
                    }
                    .font(.caption2)
                }

                Section("语言") {
                    Picker("声音语言", selection: $source) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("译文语言", selection: $target) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                }

                Section("识别结果") {
                    Text(audioSource.transcript.isEmpty ? "—" : audioSource.transcript)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Section("翻译结果") {
                    Text(translatedText.isEmpty ? "—" : translatedText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        synthesizer.speak(translatedText, language: target)
                    } label: {
                        Label("朗读译文", systemImage: "speaker.wave.2")
                    }
                    .disabled(translatedText.isEmpty)
                }

                Section("音频输出") {
                    HStack {
                        Image(systemName: audioRoute.isBluetoothOutput ? "airpodspro" : "speaker.wave.2")
                        Text("当前输出：\(audioRoute.currentOutputName)")
                        Spacer()
                        BluetoothRoutePickerView().frame(width: 44, height: 32)
                    }
                }

                if let error = audioSource.errorMessage {
                    Section {
                        Text(error).foregroundStyle(.red)
                    } header: {
                        Text("错误")
                    } footer: {
                        Text("最常见的原因是广播没启动：控制中心 → 长按「屏幕录制」→ 选「RTranslator 系统音频」→ 开始直播，再回来重试。")
                            .font(.caption2)
                    }
                }

                Section("说明") {
                    Text("通过 ReplayKit 广播扩展，可捕获其他 App 播放的声音并实时翻译。部分应用（如受 DRM 保护的内容）会退出音频捕获，无法保证所有 App 都通用。当前引擎：\(engineState.engine.displayName)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("系统音频")
            .task { audioRoute.configure() }
            .onChange(of: audioSource.transcript) { _, newValue in
                guard !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { await translate(newValue) }
            }
        }
    }

    private func translate(_ text: String) async {
        do {
            translatedText = try await engineState.engine.translate(text, from: source, to: target)
        } catch {
            // 部分结果尚未成句，忽略翻译失败
        }
    }
}

/// 封装 RPSystemBroadcastPickerView 为 SwiftUI 视图。
@available(iOS 16.0, *)
struct BroadcastPickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView()
        picker.preferredExtension = "com.rtranslator.ios.BroadcastExtension"
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
