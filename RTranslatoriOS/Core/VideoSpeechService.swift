import Foundation
import AVFoundation
import Speech

/// 一条句级字幕。start / end 是相对媒体文件开头的秒数。
struct SubtitleCue: Identifiable, Equatable {
    let id = UUID()
    let start: TimeInterval
    let end: TimeInterval
    var source: String
    var translation: String = ""
}

/// 识别本地音视频文件中的语音，产出带时间轴的字幕。
///
/// 两条硬限制决定了这里的实现方式：
/// 1. `SFSpeechRecognizer` 单次请求只能处理约 1 分钟的音频，长视频必须切片；
/// 2. 返回的 `segments` 是**词级**的，直接当字幕会一行一个词，必须自己合并成句。
///
/// 所以流程是：整条音轨解码成 16kHz 单声道 → 按能量最低点切成 12~45 秒片段
/// → 每段单独识别 → 词级结果按标点/时长合并成句 → 加上片段起始偏移得到绝对时间轴。
@MainActor
final class VideoSpeechService: ObservableObject {
    @Published private(set) var cues: [SubtitleCue] = []
    @Published private(set) var isProcessing = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusText = ""
    @Published private(set) var errorMessage: String?

    private var worker: Task<Void, Never>?

    static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }

    /// 开始识别。可以反复调用，旧的识别会被取消。
    func generateSubtitles(url: URL, locale: Locale) {
        worker?.cancel()
        cues = []
        errorMessage = nil
        progress = 0
        isProcessing = true
        statusText = "准备中…"

        worker = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.run(url: url, locale: locale)
            } catch is CancellationError {
                self.statusText = "已停止"
            } catch {
                self.errorMessage = error.localizedDescription
                self.statusText = "识别失败"
            }
            self.isProcessing = false
            self.worker = nil
        }
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        isProcessing = false
        statusText = "已停止"
    }

    /// 译文由上层（翻译引擎）回填，避免这里依赖具体的翻译实现。
    func setTranslation(id: UUID, _ text: String) {
        guard let index = cues.firstIndex(where: { $0.id == id }) else { return }
        cues[index].translation = text
    }

    // MARK: - 主流程

    private func run(url: URL, locale: Locale) async throws {
        guard await Self.requestAuthorization() == .authorized else {
            throw SpeechServiceError.speechAuthorizationDenied
        }
        guard SFSpeechRecognizer(locale: locale) != nil else {
            throw SpeechServiceError.recognizerUnavailable
        }

        statusText = "正在解码音轨…"
        let samples = try await Task.detached(priority: .userInitiated) {
            try AudioTrackDecoder.samples(from: url)
        }.value

        let sampleRate = AudioTrackDecoder.sampleRate
        guard samples.count > Int(sampleRate) / 2 else {
            throw NSError(domain: "VideoSpeechService", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "这个文件几乎没有声音，无法识别。"])
        }

        let ranges = AudioTrackDecoder.segmentRanges(samples: samples, sampleRate: sampleRate)
        var collected: [SubtitleCue] = []

        for (index, range) in ranges.enumerated() {
            try Task.checkCancellation()
            progress = Double(index) / Double(max(ranges.count, 1))
            statusText = "识别中 \(index + 1)/\(ranges.count)…"

            let slice = Array(samples[range])
            guard let segmentURL = try? AudioTrackDecoder.writeWAV(samples: slice, sampleRate: sampleRate) else {
                continue
            }
            defer { try? FileManager.default.removeItem(at: segmentURL) }

            let offset = Double(range.lowerBound) / sampleRate
            // 某一段没识别出内容（纯音乐、静音）会抛 1110，跳过即可，不影响其他段。
            guard let transcription = try? await Self.recognize(url: segmentURL, locale: locale) else {
                continue
            }
            collected.append(contentsOf: Self.makeCues(from: transcription.segments, offset: offset))
            cues = collected
        }

        cues = collected
        progress = 1
        statusText = collected.isEmpty ? "没有识别到语音" : "识别完成，共 \(collected.count) 句"
    }

    /// 单段识别，等到 isFinal 再返回。
    private static func recognize(url: URL, locale: Locale) async throws -> SFTranscription? {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw SpeechServiceError.recognizerUnavailable
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let gate = ResumeGate()
        return try await withCheckedThrowingContinuation { continuation in
            recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    guard gate.claim() else { return }
                    continuation.resume(throwing: error)
                    return
                }
                guard let result, result.isFinal else { return }
                guard gate.claim() else { return }
                continuation.resume(returning: result.bestTranscription)
            }
        }
    }

    // MARK: - 词级 segments → 句级字幕

    private static func makeCues(from segments: [SFTranscriptionSegment], offset: TimeInterval) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var buffer: [SFTranscriptionSegment] = []

        func flush() {
            defer { buffer.removeAll() }
            guard let first = buffer.first, let last = buffer.last else { return }
            let text = join(buffer.map { $0.substring })
            guard !text.isEmpty else { return }
            cues.append(
                SubtitleCue(
                    start: offset + first.timestamp,
                    end: offset + last.timestamp + max(last.duration, 0.3),
                    source: text
                )
            )
        }

        for segment in segments {
            buffer.append(segment)
            let text = segment.substring
            let endsSentence = text.hasSuffix(".") || text.hasSuffix("?") || text.hasSuffix("!")
                || text.hasSuffix("。") || text.hasSuffix("？") || text.hasSuffix("！")
                || text.hasSuffix(",") || text.hasSuffix("，")
            guard let first = buffer.first, let last = buffer.last else { continue }
            let span = (last.timestamp + last.duration) - first.timestamp
            let characters = buffer.reduce(0) { $0 + $1.substring.count }
            if endsSentence || span >= 6 || characters >= 42 {
                flush()
            }
        }
        flush()
        return cues
    }

    /// 中文之间不加空格，拉丁文之间加一个空格。
    private static func join(_ parts: [String]) -> String {
        var result = ""
        for part in parts where !part.isEmpty {
            guard let last = result.last, let first = part.first else {
                result = part
                continue
            }
            let needsSpace = !(isCJK(last) || isCJK(first))
            result += (needsSpace ? " " : "") + part
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value)
        }
    }
}

/// 保证 continuation 只被 resume 一次（识别回调可能先给 error 再给 final）。
private final class ResumeGate: @unchecked Sendable {
    private var finished = false
    private let lock = NSLock()

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }
}

/// 音轨解码与切片。全部是纯计算，不碰 UI，可以放到后台线程跑。
enum AudioTrackDecoder {
    static let sampleRate: Double = 16_000

    /// 把文件里的第一条音轨解码成 16kHz 单声道 Float32 采样。
    static func samples(from url: URL) throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else {
            throw NSError(domain: "AudioTrackDecoder", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "这个文件没有音轨，无法识别。"])
        }

        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw NSError(domain: "AudioTrackDecoder", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "无法读取这条音轨（编码不受支持）。"])
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "AudioTrackDecoder", code: 13,
                                          userInfo: [NSLocalizedDescriptionKey: "音轨解码失败。"])
        }

        var result: [Float] = []
        result.reserveCapacity(Int(sampleRate) * 60)
        while let sampleBuffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length > 0 else { continue }
            var bytes = [UInt8](repeating: 0, count: length)
            let status = bytes.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in
                let count = raw.count / MemoryLayout<Float>.size
                guard count > 0, let base = raw.baseAddress else { return }
                let pointer = base.bindMemory(to: Float.self, capacity: count)
                result.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
            }
        }
        return result
    }

    /// 按「最安静的位置」切片，避免在词中间剪断。每段 12~45 秒。
    static func segmentRanges(samples: [Float], sampleRate: Double) -> [Range<Int>] {
        let total = samples.count
        let target = Int(sampleRate * 30)
        let window = Int(sampleRate * 8)
        let longest = Int(sampleRate * 45)
        let shortest = Int(sampleRate * 12)
        let hop = Int(sampleRate * 0.05)

        guard total > longest, total > 0 else { return [0..<max(total, 0)] }

        var ranges: [Range<Int>] = []
        var start = 0
        while start < total {
            if total - start <= longest {
                ranges.append(start..<total)
                break
            }
            var bestCut = start + target
            var bestEnergy = Float.greatestFiniteMagnitude
            var candidate = max(start + shortest, start + target - window)
            let upper = min(start + target + window, total - shortest)
            while candidate <= upper {
                let energy = energy(samples, around: candidate, hop: hop)
                if energy < bestEnergy {
                    bestEnergy = energy
                    bestCut = candidate
                }
                candidate += hop
            }
            let end = min(max(bestCut, start + shortest), total)
            ranges.append(start..<end)
            start = end
        }
        return ranges
    }

    private static func energy(_ samples: [Float], around index: Int, hop: Int) -> Float {
        let lower = max(0, index - hop / 2)
        let upper = min(samples.count, index + hop / 2)
        guard upper > lower else { return 0 }
        var sum: Float = 0
        for position in lower..<upper {
            sum += samples[position] * samples[position]
        }
        return sum / Float(upper - lower)
    }

    /// 把一段采样写成 16-bit 单声道 wav，供 `SFSpeechURLRecognitionRequest` 读取。
    static func writeWAV(samples: [Float], sampleRate: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(max(samples.count, 1))
        ) else {
            throw NSError(domain: "AudioTrackDecoder", code: 14,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建音频缓冲。"])
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            channel.update(from: samples, count: samples.count)
        }
        try file.write(from: buffer)
        return url
    }
}
