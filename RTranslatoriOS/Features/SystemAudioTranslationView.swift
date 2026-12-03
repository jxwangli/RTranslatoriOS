import SwiftUI
import ReplayKit

/// 系统音频翻译，两条来源：
///
/// 1. **系统音频广播**：ReplayKit 广播扩展捕获其他 App 的声音。需要单独的扩展 target
///    和 App Groups 能力（免费证书不支持），当前安装包里没有这个扩展，所以选它只会
///    提示「列表里没有这一项」。
/// 2. **麦克风外放**：手机外放，用麦克风听，实时识别翻译。零门槛，现在就能用；
///    代价是音质差、环境噪声干扰，戴耳机时完全收不到声音。
@MainActor
struct SystemAudioTranslationView: View {
    private enum CaptureMode: String, CaseIterable, Identifiable {
        case broadcast
        case microphone

        var id: String { rawValue }

        var title: String {
            switch self {
            case .broadcast: return "系统音频广播"
            case .microphone: return "麦克风外放"
            }
        }
    }

    @EnvironmentObject private var engineState: EngineState
    @EnvironmentObject private var audioRoute: AudioRouteManager
    @StateObject private var audioSource = SystemAudioSource()
    @StateObject private var microphone = SpeechRecognitionService()
    @StateObject private var synthesizer = SpeechSynthesizer()

    @State private var mode: CaptureMode = .microphone
    @State private var source: Language = .english
    @State private var target: Language = .chineseSimplified
    @State private var translatedText: String = ""
    @State private var micError: String?
    @State private var lastSubmittedText = ""
    @State private var lastSubmitTime: Date?

    private var isRunning: Bool {
        mode == .broadcast ? audioSource.isActive : microphone.isListening
    }

    private var currentTranscript: String {
        mode == .broadcast ? audioSource.transcript : microphone.transcript
    }

    /// 广播模式的三种状态：没开始 / 开始了但广播没连上 / 广播连通。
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
                    Picker("来源", selection: $mode) {
                        ForEach(CaptureMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: mode) { _, _ in stopAll() }
                } footer: {
                    Text(mode == .microphone
                         ? "外放声音由麦克风拾取后实时翻译：不需要任何签名能力，现在就能用。"
                         : "广播扩展由系统直接抓取其他 App 的声音，音质最好，但需要付费账号签名。")
                        .font(.caption2)
                }

                if mode == .broadcast {
                    broadcastSection
                } else {
                    microphoneSection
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
                    Text(currentTranscript.isEmpty ? "—" : currentTranscript)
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

                if let error = mode == .broadcast ? audioSource.errorMessage : micError {
                    Section {
                        Text(error).foregroundStyle(.red)
                    } header: {
                        Text("错误")
                    } footer: {
                        Text(mode == .broadcast
                             ? "最常见的原因是广播没启动：控制中心 → 长按「屏幕录制」→ 选「RTranslator 系统音频」→ 开始直播，再回来重试。"
                             : "麦克风模式需要麦克风和语音识别两项权限，都在「设置 → RTranslator iOS」里。")
                            .font(.caption2)
                    }
                }

                Section("说明") {
                    Text("当前引擎：\(engineState.engine.displayName)。广播模式受 DRM 限制，部分内容抓不到音频；麦克风模式依赖外放音量与环境安静程度。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("系统音频")
            .task { audioRoute.configure() }
            .onChange(of: audioSource.transcript) { _, newValue in
                guard mode == .broadcast else { return }
                submit(newValue)
            }
            .onChange(of: microphone.transcript) { _, newValue in
                guard mode == .microphone else { return }
                submit(newValue)
            }
            .onDisappear { stopAll() }
        }
    }

    // MARK: - 广播模式

    private var broadcastSection: some View {
        Section {
            HStack {
                Image(systemName: statusIcon).foregroundStyle(statusColor)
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

            Button {
                Task { await audioSource.start(locale: source.speechLocale) }
            } label: {
                Label("开始识别系统音频", systemImage: "play.circle")
            }
            .disabled(audioSource.isActive)

            if !SystemAudioSource.broadcastExtensionInstalled {
                Text("当前安装包没带广播扩展，控制中心里不会出现这一项。先用上面的「麦克风外放」，或换带扩展的构建。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("音频来源")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("启动顺序").font(.caption.bold())
                Text("1. 下拉打开控制中心，长按「屏幕录制」圆圈")
                Text("2. 在列表里选「RTranslator 系统音频」→「开始直播」")
                Text("3. 回到本页点「开始识别系统音频」")
                Text("列表里没有这一项，说明当前安装包没带广播扩展（需要把扩展 target 编进包，见 README）。")
                    .padding(.top, 2)
            }
            .font(.caption2)
        }
    }

    // MARK: - 麦克风模式

    private var microphoneSection: some View {
        Section {
            HStack {
                Image(systemName: microphone.isListening ? "mic.fill" : "mic.slash")
                    .foregroundStyle(microphone.isListening ? .green : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(microphone.isListening ? "正在听外放的声音" : "未开始")
                    Text(microphone.isListening ? "把手机放在声源附近，音量开大一些" : "点下面按钮开始")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Button {
                Task { await startMicrophone() }
            } label: {
                Label(
                    microphone.isListening ? "停止聆听" : "开始聆听",
                    systemImage: microphone.isListening ? "stop.circle" : "play.circle"
                )
            }
            .disabled(false)
        } header: {
            Text("音频来源")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("怎么用").font(.caption.bold())
                Text("1. 把手机放到要听的声音旁边，打开外放")
                Text("2. 点「开始聆听」，识别结果会实时出现在下面")
                Text("3. 想要连续翻译，让它一直跑着即可")
                Text("不能戴耳机：耳机模式下麦克风收不到播放的声音。环境吵、音量小都会明显掉准确率；想彻底解决就用系统录屏走「视频字幕」页。")
                    .padding(.top, 2)
            }
            .font(.caption2)
        }
    }

    // MARK: - 动作

    private func startMicrophone() async {
        if microphone.isListening {
            microphone.stop()
            return
        }
        micError = nil
        translatedText = ""
        await microphone.requestAuthorization()
        do {
            try await microphone.start(locale: source.speechLocale)
        } catch {
            micError = error.localizedDescription
        }
    }

    private func stopAll() {
        audioSource.stop()
        microphone.stop()
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastSubmittedText else { return }
        // 识别会持续给出增量结果，逐字翻译会把引擎打满。这里限制成最多 1.2 秒翻一次，
        // 除非这一次新增的内容足够多（用户语速快 / 一句话刚补全）。
        let now = Date()
        if let last = lastSubmitTime,
           now.timeIntervalSince(last) < 1.2,
           trimmed.count < lastSubmittedText.count + 12 {
            return
        }
        lastSubmittedText = trimmed
        lastSubmitTime = now
        Task { await translate(trimmed) }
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
        // 跟着实际 bundle id 走：换了包名（BUNDLE_ID）也还能指到嵌在包里的扩展。
        picker.preferredExtension = Bundle.main.bundleIdentifier.map { "\($0).BroadcastExtension" }
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
