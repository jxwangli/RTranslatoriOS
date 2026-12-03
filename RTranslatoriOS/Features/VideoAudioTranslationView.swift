import SwiftUI
import AVKit
import PhotosUI

/// 视频声音翻译。
///
/// 重要限制：iOS 不允许 App 直接捕获其他 App 的系统音频。
/// 因此本页只处理“视频在本 App 内播放”的场景：用户从相册选择视频，
/// 用 AVPlayer 播放，再通过 AVAssetReader 提取音轨做识别/翻译，
/// 译文通过当前蓝牙路由播放。
///
/// 若要翻译第三方 App（如视频网站）的声音，需要用户从控制中心启动 ReplayKit 广播，
/// 由 Broadcast Upload Extension 接收 .audioApp 样本，复杂度高且不保证所有 App 可用。
@MainActor
struct VideoAudioTranslationView: View {
    @EnvironmentObject private var audioRoute: AudioRouteManager
    @State private var selectedItem: PhotosPickerItem?
    @State private var videoURL: URL?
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
                            .frame(height: 240)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(.quaternary)
                            .frame(height: 240)
                            .overlay(Text("尚未选择视频").foregroundStyle(.secondary))
                    }

                    Section {
                        HStack {
                            Image(systemName: audioRoute.isBluetoothOutput ? "airpodspro" : "speaker.wave.2")
                            Text("当前输出：\(audioRoute.currentOutputName)")
                            Spacer()
                            BluetoothRoutePickerView()
                                .frame(width: 44, height: 32)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Label("可实现的范围", systemImage: "info.circle")
                            .font(.headline)
                        Text("1. 视频在本 App 内播放：可用 AVAssetReader 读取音轨 → 语音识别 → 翻译 → TTS → 蓝牙耳机。")
                        Text("2. 第三方 App 中的视频声音：iOS 不提供系统音频捕获 API，无法直接截取。可通过 ReplayKit 广播扩展间接获取，但需要用户手动启动广播，且取决于对方 App 是否输出音频样本。")
                        Text("3. 音频输出支持 HFP / A2DP / LE Audio 的蓝牙耳机；HFP 兼容最好但音质较低。")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)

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
            status = "视频已载入。音轨识别与翻译流水线待接入 AVAssetReader + Speech 框架。"
        } catch {
            status = "载入失败：\(error.localizedDescription)"
        }
    }
}
