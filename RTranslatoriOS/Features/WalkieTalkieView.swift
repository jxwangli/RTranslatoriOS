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
    @State private var errorMessage: String?
    @State private var isStarting = false
    @State private var showDiagnostics = false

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
                            isStarting ? "正在启动…" : (speech.isListening ? "停止聆听" : "开始聆听"),
                            systemImage: speech.isListening ? "stop.circle.fill" : "mic.circle.fill"
                        )
                        .font(.headline)
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(isStarting)

                    Text(statusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if speech.isListening, speech.captureMode == .segmented {
                        Text("当前是分段模式：每 4 秒识别一句，译文比说话晚 4–6 秒。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    if errorMessage != nil, !speech.isListening {
                        Button("重新尝试启动") {
                            Task { await toggleListening() }
                        }
                        .buttonStyle(.bordered)
                    }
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
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)

                        Button {
                            Task { await speech.runSelfCheck() }
                        } label: {
                            Label(speech.isSelfChecking ? "正在自检…" : "麦克风自检（四层）", systemImage: "waveform.badge.mic")
                        }
                        .disabled(speech.isSelfChecking)

                        if let report = speech.selfCheckReport {
                            Text(report)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }

                        DisclosureGroup("诊断信息（出问题时可截图给开发者）", isExpanded: $showDiagnostics) {
                            Text(speech.diagnosticsText)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    } header: {
                        Text("错误")
                    }

                    Section {
                        Text("如果自检里 AudioQueue 和 RemoteIO 都是「拒」，说明系统层面不让这个 App 开麦，按这个顺序排：")
                            .font(.caption)
                        ForEach(Self.troubleshootingSteps, id: \.self) { step in
                            Text(step).font(.caption)
                        }
                    } header: {
                        Text("排查顺序")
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
            .onChange(of: speech.lastErrorText) { _, newValue in
                guard let newValue else { return }
                errorMessage = newValue
            }
        }
    }

    private var statusLine: String {
        if isStarting { return "正在启动麦克风…" }
        if errorMessage != nil, !speech.isListening { return "启动失败" }
        return speech.statusText
    }

    /// 真机上「权限已允许、路由也在、两条录音链路一起被拒」时，按这个顺序基本能排完。
    private static let troubleshootingSteps: [String] = [
        "1. 设置 → 辅助功能 → 语音控制：关掉（它会一直占着麦克风）",
        "2. 设置 → 辅助功能 → 声音识别：关掉（同上）",
        "3. 控制中心确认没有在录屏/直播；后台没有通话、会议、微信语音",
        "4. 设置 → 隐私与安全性 → 麦克风 → RTranslator 关掉再打开",
        "5. 设置 → 通用 → 传输或还原 iPhone → 还原 → 还原位置与隐私，再重新允许麦克风",
        "6. 最后重启手机（CoreAudio 卡死的状态只有重启能清）",
    ]

    private func toggleListening() async {
        errorMessage = nil
        if speech.isListening {
            speech.stop()
            return
        }
        guard !isStarting else { return }
        isStarting = true
        defer { isStarting = false }

        do {
            try await speech.start(locale: source.speechLocale)
        } catch {
            // 失败详情里已经有每套配置的原因，整段给用户看，别只留一句 domain 错误码
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            showDiagnostics = true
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
