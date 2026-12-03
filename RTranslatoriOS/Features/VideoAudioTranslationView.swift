import SwiftUI
import AVKit
import PhotosUI

/// 视频声音翻译。
///
/// 重要限制：iOS 不允许 App 直接捕获其他 App 的系统音频。
/// 本页处理“视频在本 App 内播放”的场景：从相册选择视频，
/// 用 SFSpeechURLRecognitionRequest 识别文件音轨，翻译后通过蓝牙路由朗读。
@MainActor
struct VideoAudioTranslationView: View {
    @EnvironmentObject private var engineState: EngineState
    @EnvironmentObject private var audioRoute: AudioRouteManager
    @StateObject private var videoSpeech = VideoSpeechService()
    @StateObject private var synthesizer = SpeechSynthesizer()

    @State private var selectedItem: PhotosPickerItem?
    @State private var videoURL: URL?
    @State private var source: Language = .english
    @State private var target: Language = .chineseSimplified
    @State private var translatedText: String = ""
    @State private var status: String = "请选择相册中的视频"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    PhotosPicker(selection: $selectedItem, matching: .videos) {
                        Label("从相册选择视频", systemImage: "film")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    if let videoURL {
                        VideoPlayer(player: AVPlayer(url: videoURL))
                            .frame(height: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(.quaternary)
                            .frame(height: 220)
                            .overlay(Text("尚未选择视频").foregroundStyle(.secondary))
                    }

                    HStack {
                        Picker("声音语言", selection: $source) {
                            ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                        }
                        Picker("译文语言", selection: $target) {
                            ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                        }
                    }

                    Button {
                        Task { await startRecognition() }
                    } label: {
                        Label(
                            videoSpeech.isRecognizing ? "停止识别" : "翻译视频声音",
                            systemImage: videoSpeech.isRecognizing ? "stop.circle.fill" : "play.circle.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(videoURL == nil && !videoSpeech.isRecognizing)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("识别结果").font(.headline)
                        Text(videoSpeech.transcript.isEmpty ? "—" : videoSpeech.transcript)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("翻译结果").font(.headline)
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

                    VStack(alignment: .leading, spacing: 6) {
                        Text("音频输出").font(.headline)
                        HStack {
                            Image(systemName: audioRoute.isBluetoothOutput ? "airpodspro" : "speaker.wave.2")
                            Text("当前输出：\(audioRoute.currentOutputName)")
                            Spacer()
                            BluetoothRoutePickerView()
                                .frame(width: 44, height: 32)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Label("范围说明", systemImage: "info.circle")
                            .font(.headline)
                        Text("支持本 App 内播放的视频。第三方 App 的系统音频受 iOS 沙盒限制，不能直接截取；可通过 ReplayKit 广播扩展间接获取，但不保证通用。")
                        Text("当前引擎：\(engineState.engine.displayName)")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                    if let error = videoSpeech.errorMessage {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }

                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("视频音频")
            .task {
                audioRoute.configure()
            }
            .task(id: selectedItem) {
                await loadSelectedVideo()
            }
            .onChange(of: videoSpeech.transcript) { _, newValue in
                guard !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { await translate(newValue) }
            }
        }
    }

    private func loadSelectedVideo() async {
        guard let selectedItem else { return }
        status = "正在载入视频…"
        do {
            guard let data = try await selectedItem.loadTransferable(type: Data.self) else {
                status = "无法读取该视频"
                return
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("mov")
            try data.write(to: url)
            videoURL = url
            translatedText = ""
            status = "视频已载入，可开始翻译声音。"
        } catch {
            status = "载入失败：\(error.localizedDescription)"
        }
    }

    private func startRecognition() async {
        if videoSpeech.isRecognizing {
            videoSpeech.stop()
            status = "已停止识别"
            return
        }
        guard let videoURL else { return }
        status = "正在识别视频声音…"
        do {
            try await videoSpeech.recognize(url: videoURL, locale: source.speechLocale)
            status = "识别完成"
        } catch {
            status = "识别失败：\(error.localizedDescription)"
        }
    }

    private func translate(_ text: String) async {
        do {
            translatedText = try await engineState.engine.translate(text, from: source, to: target)
        } catch {
            status = "翻译失败：\(error.localizedDescription)"
        }
    }
}
