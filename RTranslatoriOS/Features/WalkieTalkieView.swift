import SwiftUI
import UIKit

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
    /// 系统键盘听写：识别由键盘进程完成，本 App 只拿文本，完全不碰麦克风。
    /// 这是「系统拒绝本 App 开麦」时仍能完成对讲翻译的最后一条通道。
    @State private var useDictation = false
    @State private var dictatedText = ""
    @State private var pendingTranslate: Task<Void, Never>?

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
                    if useDictation {
                        Label("键盘听写模式", systemImage: "keyboard.mic")
                            .font(.headline)

                        TextField("点键盘上的麦克风按钮说话，识别出的文字会出现在这里", text: $dictatedText, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(3...6)

                        HStack {
                            Button("清空文字") { dictatedText = "" }
                            Spacer()
                            Button("关闭听写模式") {
                                useDictation = false
                                dictatedText = ""
                            }
                        }
                        .buttonStyle(.bordered)

                        Text("听写由系统键盘进程完成，本 App 只接收文字、不碰麦克风。系统层面拒绝本 App 开麦时，这条路通常仍可用。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else {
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

                        if speech.isListening, speech.captureMode == .capture {
                            Text("当前是采集模式（AVCaptureSession）：绕开音频会话 IO，每 4 秒识别一句，译文晚 4–6 秒。")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }

                        if errorMessage != nil, !speech.isListening {
                            Button("重新尝试启动") {
                                Task { await toggleListening() }
                            }
                            .buttonStyle(.bordered)
                        }

                        Button {
                            speech.stop()
                            pendingTranslate?.cancel()
                            errorMessage = nil
                            useDictation = true
                        } label: {
                            Label("改用键盘听写（绕过本 App 麦克风）", systemImage: "keyboard.mic")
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
                            Label(speech.isSelfChecking ? "正在自检…" : "麦克风自检（五层）", systemImage: "waveform.badge.mic")
                        }
                        .disabled(speech.isSelfChecking)

                        if let report = speech.selfCheckReport {
                            Text(report)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                            Button("复制自检报告") { UIPasteboard.general.string = report }
                                .buttonStyle(.bordered)
                        }

                        DisclosureGroup("诊断信息（出问题时可截图给开发者）", isExpanded: $showDiagnostics) {
                            Text(speech.diagnosticsText)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                            Button("复制诊断信息") { UIPasteboard.general.string = speech.diagnosticsText }
                                .buttonStyle(.bordered)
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
                guard !useDictation else { return }
                heardText = newValue
                guard !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { await translate(newValue) }
            }
            .onChange(of: dictatedText) { _, newValue in
                guard useDictation else { return }
                heardText = newValue
                pendingTranslate?.cancel()
                pendingTranslate = Task {
                    // 听写会一段一段往里塞字，等停顿 0.4 秒再翻，省掉逐字请求
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    guard !Task.isCancelled else { return }
                    let text = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    await translate(text)
                }
            }
            .onChange(of: speech.lastErrorText) { _, newValue in
                guard let newValue else { return }
                errorMessage = newValue
            }
        }
    }

    private var statusLine: String {
        if useDictation { return "键盘听写模式：点输入框右侧的麦克风键说话" }
        if isStarting { return "正在启动麦克风…" }
        if errorMessage != nil, !speech.isListening { return "启动失败" }
        return speech.statusText
    }

    /// 真机上「权限已允许、路由也在、两条录音链路一起被拒」时，按这个顺序基本能排完。
    private static let troubleshootingSteps: [String] = [
        "1. 设置 → 辅助功能 → 语音控制：关掉（它会一直占着麦克风）",
        "2. 设置 → 辅助功能 → 声音识别：关掉（同上）",
        "3. 把蓝牙彻底关掉再试（HFP 耳机只容许一路输入）",
        "4. 控制中心确认没有在录屏/直播；后台没有通话、会议、微信语音",
        "5. 设置 → 屏幕使用时间 → 内容与隐私限制 → 隐私 → 麦克风：确认没设为「不允许」",
        "6. 设置 → 隐私与安全性 → 麦克风 → RTranslator 关掉再打开",
        "7. 设置 → 通用 → 传输或还原 iPhone → 还原 → 还原位置与隐私，再重新允许",
        "8. 最后重启手机（CoreAudio 卡死的状态只有重启能清）",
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
