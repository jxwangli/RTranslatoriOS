import Foundation

/// 主 App 与 ReplayKit 广播扩展之间的共享音频环形缓冲区。
///
/// 参考 voiceping-ai/ios-android-offline-speech-translation 的实现：
/// 基于 App Group 容器内的 mmap 文件做无锁单生产者/单消费者队列。
/// 广播扩展把系统音频（.audioApp）转成 16kHz mono Float32 写入，
/// 主 App 读取后送语音识别引擎，从而支持翻译第三方 App 的视频/音乐声音。
///
/// 布局（little-endian）：
///   Bytes 0-3   writeOffset
///   Bytes 4-7   readOffset
///   Bytes 8-11  sampleRate (16000)
///   Bytes 12-15 isActive
///   Bytes 16-19 requestStop
///   Bytes 20..   Float32 samples
final class SharedAudioRingBuffer {
    static let headerSize = 20
    static let capacity = 480_000            // 30 秒 @ 16kHz
    static let totalSize = headerSize + capacity * MemoryLayout<Float>.size
    static let fileName = "rtranslator_audio_ring.pcm"
    /// 需在主 App 与广播扩展的 entitlements 中同时启用该 App Group。
    static let appGroupID = "group.com.rtranslator.ios"

    private let fileHandle: FileHandle
    private let mappedData: UnsafeMutableRawPointer
    private let isProducer: Bool

    init?(isProducer: Bool) {
        self.isProducer = isProducer
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: Self.appGroupID
        ) else { return nil }

        let url = container.appendingPathComponent(Self.fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forUpdating: url) else { return nil }

        handle.seekToEndOfFile()
        if handle.offsetInFile < UInt64(Self.totalSize) {
            handle.truncateFile(atOffset: UInt64(Self.totalSize))
        }
        let mapped = mmap(nil, Self.totalSize, PROT_READ | PROT_WRITE, MAP_SHARED, handle.fileDescriptor, 0)
        guard mapped != MAP_FAILED, let mapped else {
            try? handle.close()
            return nil
        }

        self.fileHandle = handle
        self.mappedData = mapped
        if isProducer {
            writeUInt32(0, value: 0)          // writeOffset
            writeUInt32(4, value: 0)          // readOffset
            writeUInt32(8, value: 16_000)     // sampleRate
            writeUInt32(16, value: 0)         // requestStop
        }
    }

    deinit {
        munmap(mappedData, Self.totalSize)
        try? fileHandle.close()
    }

    private func readUInt32(_ offset: Int) -> UInt32 {
        mappedData.load(fromByteOffset: offset, as: UInt32.self)
    }

    private func writeUInt32(_ offset: Int, value: UInt32) {
        mappedData.storeBytes(of: value, toByteOffset: offset, as: UInt32.self)
    }

    var writeOffset: UInt32 {
        get { readUInt32(0) }
        set { writeUInt32(0, value: newValue) }
    }

    var readOffset: UInt32 {
        get { readUInt32(4) }
        set { writeUInt32(4, value: newValue) }
    }

    var isActive: Bool { readUInt32(12) == 1 }
    func setActive(_ active: Bool) { writeUInt32(12, value: active ? 1 : 0) }

    var requestStop: Bool { readUInt32(16) == 1 }
    func setRequestStop(_ stop: Bool) { writeUInt32(16, value: stop ? 1 : 0) }

    private var audioDataPtr: UnsafeMutablePointer<Float> {
        (mappedData + Self.headerSize).assumingMemoryBound(to: Float.self)
    }

    /// 广播扩展写入采样。
    func write(_ samples: [Float]) {
        guard isProducer else { return }
        var pos = Int(writeOffset)
        let ptr = audioDataPtr
        for sample in samples {
            ptr[pos] = sample
            pos = (pos + 1) % Self.capacity
        }
        writeOffset = UInt32(pos)
    }

    /// 主 App 读取所有新增采样。
    func readAvailable() -> [Float] {
        guard !isProducer else { return [] }
        let writePos = Int(writeOffset)
        var readPos = Int(readOffset)
        guard readPos != writePos else { return [] }

        let available = writePos >= readPos
            ? writePos - readPos
            : Self.capacity - readPos + writePos
        var samples: [Float] = []
        samples.reserveCapacity(available)
        let ptr = audioDataPtr
        while readPos != writePos {
            samples.append(ptr[readPos])
            readPos = (readPos + 1) % Self.capacity
        }
        readOffset = UInt32(readPos)
        return samples
    }
}
