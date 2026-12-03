import SwiftUI

@MainActor
struct SettingsView: View {
    @EnvironmentObject private var engineState: EngineState
    @EnvironmentObject private var audioRoute: AudioRouteManager
    @StateObject private var modelManager = ModelManager.shared

    @State private var modelURL: String = ""
    @State private var modelFilename: String = "zh-en.onnx"
    @State private var downloadProgress: Double?
    @State private var errorMessage: String?

    @State private var marianSource: Language = .english
    @State private var marianTarget: Language = .chineseSimplified
    @State private var marianBaseURL: String = ""
    @State private var marianDownloading = false
    @State private var marianProgressText = ""

    @State private var selfTestRunning = false
    @State private var selfTestResults: [SelfTest.Result] = []

    private var currentMarianMissing: [String] {
        modelManager.missingMarianFiles(from: marianSource, to: marianTarget)
    }

    var body: some View {
        NavigationStack {
            Form {
                engineSection
                selfTestSection
                marianSection
                nllbSection
                bluetoothSection
                importSection
                downloadSection

                if let errorMessage {
                    Section("错误") {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }

                Section("关于") {
                    Text("本项目为 RTranslator 的 iOS 移植。原项目 niedev/RTranslator，Apache-2.0。模型与第三方库许可请单独核对。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
        }
    }

    // MARK: - 引擎

    private var engineSection: some View {
        Section("翻译引擎") {
            Picker("引擎", selection: $engineState.kind) {
                ForEach(EngineState.EngineKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            Text(engineState.kind.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 翻译自检

    private var selfTestSection: some View {
        Section("翻译自检") {
            Button {
                Task { await runSelfTest() }
            } label: {
                HStack {
                    Text(selfTestRunning ? "正在翻译…" : "跑 10 句看实际效果")
                    Spacer()
                    if selfTestRunning {
                        ProgressView()
                    } else {
                        Image(systemName: "play.circle")
                    }
                }
            }
            .disabled(selfTestRunning)

            if !selfTestResults.isEmpty {
                ForEach(selfTestResults) { result in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(result.pair)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(String(format: "%.2fs", result.seconds))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Text(result.source)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let output = result.output {
                            Text(output)
                        } else {
                            Text(result.failure ?? "翻译失败")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.vertical, 2)
                }

                if !selfTestRunning {
                    let ok = selfTestResults.filter(\.succeeded).count
                    Text("成功 \(ok) / \(selfTestResults.count) 句")
                        .font(.caption)
                        .foregroundStyle(ok == selfTestResults.count ? .green : .orange)
                }
            } else {
                Text("用当前引擎翻 10 句固定内容（含中英双向、长句、数字、否定），每句显示译文和耗时。首次翻译某种语言时 Apple 会弹窗询问是否下载语言包。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func runSelfTest() async {
        selfTestRunning = true
        selfTestResults = []
        defer { selfTestRunning = false }

        let engine = engineState.engine
        _ = await SelfTest.run(engine: engine) { result in
            withAnimation(.easeInOut(duration: 0.15)) {
                selfTestResults.append(result)
            }
        }
    }

    // MARK: - Marian

    private var marianSection: some View {
        Section("Marian 模型（按语言对）") {
            Text("RTranslator v3 同源的 Marian 架构，每个语言对约 400 MB（int8 量化）。轻量版不含模型，需放到 Documents 目录或自行下载。缺直连模型时自动经英语中转。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if modelManager.installedMarianPairs.isEmpty {
                Text("尚未安装任何语言对")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(modelManager.installedMarianPairs, id: \.self) { pair in
                    HStack {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Text(pair)
                        if modelManager.isMarianPairBundled(identifier: pair) {
                            Text("内置")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.15), in: Capsule())
                                .foregroundStyle(.green)
                        }
                        Spacer()
                        if !modelManager.isMarianPairBundled(identifier: pair) {
                            Button(role: .destructive) {
                                modelManager.removeMarianPair(identifier: pair)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Picker("源语言", selection: $marianSource) {
                ForEach(Language.allCases) { Text($0.displayName).tag($0) }
            }
            Picker("目标语言", selection: $marianTarget) {
                ForEach(Language.allCases) { Text($0.displayName).tag($0) }
            }

            TextField("文件基地址，如 https://host/opus-mt-en-zh/", text: $marianBaseURL)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .font(.caption)

            if currentMarianMissing.isEmpty {
                Label("该语言对已就绪", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Text("该语言对缺少 \(currentMarianMissing.count) 个文件：\(currentMarianMissing.joined(separator: "、"))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await downloadMarianPair() }
            } label: {
                if marianDownloading {
                    HStack {
                        ProgressView()
                        Text(marianProgressText.isEmpty ? "下载中" : marianProgressText)
                    }
                } else {
                    Label("下载该语言对", systemImage: "arrow.down.circle")
                }
            }
            .disabled(marianBaseURL.isEmpty || marianDownloading)
        }
    }

    // MARK: - NLLB

    private var nllbSection: some View {
        Section("NLLB 模型（RTranslator v2 原版）") {
            HStack {
                Image(systemName: modelManager.nllbModelsAvailable ? "checkmark.circle.fill" : "circle.dashed")
                    .foregroundStyle(modelManager.nllbModelsAvailable ? .green : .secondary)
                Text(modelManager.nllbModelsAvailable ? "NLLB 模型完整，可离线翻译" : "NLLB 模型缺失 \(modelManager.missingNLLBFiles.count) 个文件")
                    .font(.caption)
            }
            if !modelManager.nllbModelsAvailable {
                Text("缺少：\(modelManager.missingNLLBFiles.joined(separator: "、"))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text("需要 NLLB_encoder / NLLB_decoder / NLLB_cache_initializer / NLLB_embed_and_lm_head 四个 ONNX 文件与 sentencepiece_bpe.model，总量约 1.2 GB。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 蓝牙

    private var bluetoothSection: some View {
        Section("蓝牙音频输出") {
            HStack {
                Image(systemName: audioRoute.isBluetoothOutput ? "airpodspro" : "speaker.wave.2")
                VStack(alignment: .leading) {
                    Text("当前输出：\(audioRoute.currentOutputName)")
                    Text(audioRoute.isBluetoothOutput ? "已连接蓝牙耳机" : "使用内置扬声器")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                BluetoothRoutePickerView()
                    .frame(width: 44, height: 32)
            }
            Button("刷新音频路由") {
                audioRoute.configure()
            }
            Text("麦克风使用手机内置拾音，译文通过所选蓝牙耳机播放。HFP 兼容性最好但音质较低；A2DP 音质更高。音频会话在开始聆听时自动配置，这里只刷新当前路由。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 已导入文件

    private var importSection: some View {
        Section("已导入的模型文件") {
            Text(modelManager.modelsDirectory.path)
                .font(.caption)
                .textSelection(.enabled)
                .foregroundStyle(.secondary)

            if modelManager.installedModels.isEmpty {
                Text("尚未导入模型")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(modelManager.installedModels, id: \.self) { url in
                    HStack {
                        Image(systemName: "doc")
                        Text(url.lastPathComponent)
                        Spacer()
                        Button(role: .destructive) {
                            modelManager.removeModel(at: url)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    // MARK: - 单文件下载

    private var downloadSection: some View {
        Section("下载单个模型文件") {
            TextField("模型直链 URL", text: $modelURL)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            TextField("本地文件名，如 zh-en.onnx", text: $modelFilename)
                .textInputAutocapitalization(.never)
            Button {
                Task { await downloadModel() }
            } label: {
                if let downloadProgress {
                    ProgressView(value: downloadProgress)
                } else {
                    Label("下载", systemImage: "arrow.down.circle")
                }
            }
            .disabled(modelURL.isEmpty || downloadProgress != nil)
        }
    }

    // MARK: - 动作

    private func downloadModel() async {
        guard let url = URL(string: modelURL) else {
            errorMessage = "URL 无效"
            return
        }
        downloadProgress = 0
        errorMessage = nil
        defer { downloadProgress = nil }
        do {
            try await modelManager.download(from: url, filename: modelFilename) { progress in
                Task { @MainActor in self.downloadProgress = progress }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func downloadMarianPair() async {
        var text = marianBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.hasSuffix("/") { text += "/" }
        guard let base = URL(string: text) else {
            errorMessage = "基地址无效"
            return
        }

        marianDownloading = true
        errorMessage = nil
        defer {
            marianDownloading = false
            marianProgressText = ""
        }

        do {
            try await modelManager.downloadMarianPair(
                from: marianSource,
                to: marianTarget,
                baseURL: base
            ) { progress, name in
                Task { @MainActor in
                    self.marianProgressText = "\(name) \(Int(progress * 100))%"
                }
            }
        } catch {
            errorMessage = "下载 \(marianSource.rawValue)-\(marianTarget.rawValue) 失败：\(error.localizedDescription)"
        }
    }
}
