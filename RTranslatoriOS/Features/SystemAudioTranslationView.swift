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

    var body: some View {
        NavigationStack {
            Form {
                Section("音频来源") {
                    HStack {
                        Image(systemName: audioSource.isActive ? "waveform.path.ecg" : "rectangle.on.rectangle")
                            .foregroundStyle(audioSource.isActive ? .green : .secondary)
                        VStack(alignment: .leading) {
                            Text(audioSource.isActive ? "正在捕获系统音频" : "未捕获")
                            Text("从控制中心启动“RTranslator 系统音频”广播")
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
                        BroadcastPickerView()
                            .frame(height: 40)
                    }

                    Button {
                        Task { await audioSource.start(locale: source.speechLocale) }
                    } label: {
                        Label("开始识别系统音频", systemImage: "play.circle")
                    }
                    .disabled(audioSource.isActive)

                    if !SystemAudioSource.appGroupAvailable {
                        Text("警告：App Group 不可用，请检查 entitlements 配置。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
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
                    Section("错误") {
                        Text(error).foregroundStyle(.red)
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
