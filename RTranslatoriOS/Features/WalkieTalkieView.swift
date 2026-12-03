import SwiftUI

@MainActor
struct WalkieTalkieView: View {
    @EnvironmentObject private var engineState: EngineState
    @EnvironmentObject private var audioRoute: AudioRouteManager
    @StateObject private var speech = SpeechRecognitionService()
    @StateObject private var synthesizer = SpeechSynthesizer()

    @State private var source: Language = .english
    @State private var target: Language = .chineseSimplified
    @State private var heardText: String = ""
    @State private var translatedText: String = ""
    @State private var status: String = "准备就绪"
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("语言") {
                    Picker("聆听语言", selection: $source) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("输出语言", selection: $target) {
                        ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                    }
                }

                Section("音频输出") {
                    HStack {
                        Image(systemName: audioRoute.isBluetoothOutput ? "airpodspro" : "speaker.wave.2")
                        Text(audioRoute.currentOutputName)
                        Spacer()
                        BluetoothRoutePickerView()
                            .frame(width: 44, height: 32)
                    }
                    Text("手机麦克风拾音，译文会通过当前选中的蓝牙耳机播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button {
                        Task { await toggleListening() }
                    } label: {
                        Label(
                            speech.isListening ? "停止聆听" : "开始聆听",
                            systemImage: speech.isListening ? "stop.circle.fill" : "mic.circle.fill"
                        )
                        .font(.headline)
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)

                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("识别到") {
                    Text(heardText.isEmpty ? "—" : heardText)
                        .textSelection(.enabled)
                }

                Section("翻译") {
                    Text(translatedText.isEmpty ? "—" : translatedText)
                        .textSelection(.enabled)
                    Button {
                        synthesizer.speak(translatedText, language: target)
                    } label: {
                        Label("朗读译文", systemImage: "speaker.wave.2")
                    }
                    .disabled(translatedText.isEmpty)
                }

                if let errorMessage {
                    Section("错误") {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("对讲机")
            .task {
                audioRoute.configure()
                await speech.requestAuthorization()
            }
            .onChange(of: speech.transcript) { _, newValue in
                heardText = newValue
                guard !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { await translate(newValue) }
            }
        }
    }

    private func toggleListening() async {
        errorMessage = nil
        if speech.isListening {
            speech.stop()
            status = "已停止"
            return
        }
        do {
            try await speech.start(locale: source.speechLocale)
            status = "正在聆听 \(source.displayName)…"
        } catch {
            errorMessage = error.localizedDescription
            status = "启动失败"
        }
    }

    private func translate(_ text: String) async {
        do {
            translatedText = try await engineState.engine.translate(text, from: source, to: target)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
