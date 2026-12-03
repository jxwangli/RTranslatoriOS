import SwiftUI
import AVKit
import PhotosUI

/// 音视频字幕翻译。
///
/// iOS 不允许 App 直接抓其他 App 的系统音频，但**控制中心的屏幕录制会把正在播放的声音
/// 一起录进视频**。所以「看视频要字幕」的正确路径是：录屏 → 相册 → 在这里选这个视频 →
/// 生成双语字幕 → 导出 srt 给播放器用。这条路不需要广播扩展，也不需要付费开发者账号。
@MainActor
struct VideoAudioTranslationView: View {
    @EnvironmentObject private var engineState: EngineState
    @EnvironmentObject private var audioRoute: AudioRouteManager
    @StateObject private var speech = VideoSpeechService()
    @StateObject private var synthesizer = SpeechSynthesizer()

    @State private var selectedItem: PhotosPickerItem?
    @State private var videoURL: URL?
    @State private var player: AVPlayer?
    @State private var timeObserver: Any?
    @State private var currentTime: TimeInterval = 0

    @State private var source: Language = .english
    @State private var target: Language = .chineseSimplified
    @State private var status = "先选视频，或按下面的说明用系统录屏抓一段声音"

    @State private var translating = false
    @State private var translatedCount = 0
    @State private var srtURL: URL?

    private var currentCue: SubtitleCue? {
        speech.cues.first { currentTime >= $0.start && currentTime < $0.end }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    PhotosPicker(selection: $selectedItem, matching: .videos) {
                        Label("从相册选择视频", systemImage: "film")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let player {
                        VideoPlayer(player: player)
                            .frame(height: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(.quaternary)
                            .frame(height: 200)
                            .overlay(Text("尚未选择视频").foregroundStyle(.secondary))
                    }

                    HStack {
                        Picker("声音语言", selection: $source) {
                            ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                        }
                        Picker("字幕语言", selection: $target) {
                            ForEach(Language.allCases) { Text($0.displayName).tag($0) }
                        }
                    }

                    controls

                    if !speech.cues.isEmpty {
                        subtitleList
                    }

                    exportRow

                    infoSection
                }
                .padding()
            }
            .navigationTitle("视频字幕")
            .task { audioRoute.configure() }
            .task(id: selectedItem) { await loadSelectedVideo() }
            .onChange(of: speech.isProcessing) { _, processing in
                if !processing { Task { await translateAll() } }
            }
            .onDisappear {
                detachPlayer()
                speech.cancel()
            }
        }
    }

    // MARK: - 控件

    private var controls: some View {
        VStack(spacing: 10) {
            if speech.isProcessing {
                Button(role: .destructive) {
                    speech.cancel()
                } label: {
                    Label("停止识别", systemImage: "stop.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                ProgressView(value: speech.progress)
                Text(speech.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    startRecognition()
                } label: {
                    Label("生成字幕", systemImage: "captions.bubble")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(videoURL == nil)

                if translating {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("翻译中 \(translatedCount)/\(speech.cues.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if !speech.statusText.isEmpty {
                    Text(speech.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = speech.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var subtitleList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("双语字幕").font(.headline)
                Spacer()
                Text("\(speech.cues.count) 句")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ScrollViewReader { proxy in
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(speech.cues) { cue in
                        cueRow(cue)
                            .id(cue.id)
                            .onTapGesture { seek(to: cue.start) }
                    }
                }
                .onChange(of: currentCue?.id) { _, id in
                    guard let id else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
    }

    private func cueRow(_ cue: SubtitleCue) -> some View {
        let isCurrent = cue.id == currentCue?.id
        return VStack(alignment: .leading, spacing: 3) {
            Text(timeLabel(cue.start))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(cue.source)
                .font(.callout)
                .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
            if cue.translation.isEmpty {
                Text("…").font(.callout).foregroundStyle(Color.secondary.opacity(0.5))
            } else {
                Text(cue.translation)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06))
        )
    }

    private var exportRow: some View {
        HStack(spacing: 12) {
            if let srtURL {
                ShareLink(item: srtURL) {
                    Label("导出 SRT", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            Button {
                guard let cue = currentCue else { return }
                synthesizer.speak(cue.translation.isEmpty ? cue.source : cue.translation, language: target)
            } label: {
                Label("朗读当前句", systemImage: "speaker.wave.2")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(currentCue == nil)
        }
    }

    private var infoSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("怎么抓到别的 App 的声音", systemImage: "info.circle")
                .font(.headline)
            Text("1. 下拉打开控制中心，点「屏幕录制」开始录屏")
            Text("2. 去要看的视频里正常播放，声音会被一起录进去")
            Text("3. 停止录屏，回到这里选刚录的那段视频，点「生成字幕」")
            Text("4. 导出 SRT 后可以用任何播放器加载；也能在这里点句子跳转试听")
                .padding(.bottom, 4)

            Text("限制：受 DRM 保护的内容录屏会被静音或黑屏，抓不到；Apple 单次识别上限约 1 分钟，已按静音点自动切片绕开。当前引擎：\(engineState.engine.displayName)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 动作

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
            srtURL = nil
            attachPlayer(url)
            status = "已载入，点「生成字幕」开始识别"
        } catch {
            status = "载入失败：\(error.localizedDescription)"
        }
    }

    private func startRecognition() {
        guard let videoURL else { return }
        srtURL = nil
        player?.pause()
        speech.generateSubtitles(url: videoURL, locale: source.speechLocale)
    }

    private func translateAll() async {
        guard !speech.cues.isEmpty else { return }
        translating = true
        translatedCount = 0
        for cue in speech.cues where cue.translation.isEmpty {
            do {
                let text = try await engineState.engine.translate(cue.source, from: source, to: target)
                speech.setTranslation(id: cue.id, text)
            } catch {
                // 单句失败不影响其他句子
            }
            translatedCount += 1
        }
        translating = false
        refreshSRT()
    }

    private func refreshSRT() {
        guard !speech.cues.isEmpty else {
            srtURL = nil
            return
        }
        var text = ""
        for (index, cue) in speech.cues.enumerated() {
            let body = cue.translation.isEmpty ? cue.source : "\(cue.translation)\n\(cue.source)"
            text += "\(index + 1)\n\(Self.srtTime(cue.start)) --> \(Self.srtTime(cue.end))\n\(body)\n\n"
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("subtitles.srt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            srtURL = url
        } catch {
            srtURL = nil
        }
    }

    // MARK: - 播放器

    private func attachPlayer(_ url: URL) {
        detachPlayer()
        let newPlayer = AVPlayer(url: url)
        player = newPlayer
        currentTime = 0
        timeObserver = newPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { time in
            let seconds = time.seconds
            currentTime = seconds.isFinite ? max(seconds, 0) : 0
        }
    }

    private func detachPlayer() {
        if let timeObserver {
            player?.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player?.pause()
        player = nil
    }

    private func seek(to seconds: TimeInterval) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        currentTime = seconds
    }

    private func timeLabel(_ seconds: TimeInterval) -> String {
        Self.srtTime(seconds).replacingOccurrences(of: ",", with: ".")
    }

    private static func srtTime(_ time: TimeInterval) -> String {
        let clamped = max(time, 0)
        let total = Int(clamped)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        let millis = Int(((clamped - Double(total)) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, secs, min(millis, 999))
    }
}
