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

    var body: some View {
        NavigationStack {
            Form {
                Section("翻译引擎") {
                    Picker("引擎", selection: $engineState.kind) {
                        ForEach(EngineState.EngineKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    Text("Apple 引擎可在 iOS 26.0+ 上直接运行。RTranslator ONNX 引擎已内置原版 NLLB 推理代码，需导入 5 个模型文件后可用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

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
                }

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
                    Button("应用音频路由设置") {
                        audioRoute.configure()
                    }
                    Text("麦克风使用手机内置拾音，译文通过所选蓝牙耳机播放。HFP 模式兼容性最好但音质较低；A2DP 音质更高。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("模型文件") {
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
                            }
                        }
                    }
                }

                Section("下载模型") {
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

                if let errorMessage {
                    Section("错误") {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }

                Section("关于") {
                    Text("本项目为 RTranslator 的 iOS 移植骨架。RTranslator 原项目：niedev/RTranslator，Apache-2.0。模型与第三方库许可请单独核对。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
        }
    }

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
}
