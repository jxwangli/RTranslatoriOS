import Foundation
import AVFoundation
import CoreMedia

/// 基于 AVCaptureSession 的麦克风采集。
///
/// 这是第三条独立的录音链路：
/// - AVAudioEngine  → AudioUnit / RemoteIO
/// - AVAudioRecorder → AudioQueue
/// - 本类            → 媒体采集服务（mediaserverd）+ AVCaptureDevice 授权
///
/// 前两条都被系统拒绝时（prepare 成功但 record=false、engine.start 报 '!rec'），
/// 这一条仍可能可用，因为它不走 AVAudioSession 的 IO 启动路径。
/// 采集结果统一转成 16kHz / 单声道 / Float32，并可直接写成 16bit PCM WAV。
final class CaptureAudioRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let workQueue = DispatchQueue(label: "rtr.capture.audio")
    private let lock = NSLock()
    private var samples: [Float] = []
    private(set) var isRunning = false

    // MARK: - 生命周期

    func start() throws {
        guard let device = AVCaptureDevice.default(for: .audio) else {
            throw CaptureRecorderError.noDevice
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw CaptureRecorderError.cannotAddInput
        }
        session.addInput(input)

        output.setSampleBufferDelegate(self, queue: workQueue)
        guard session.canAddOutput(output) else {
            throw CaptureRecorderError.cannotAddOutput
        }
        session.addOutput(output)

        lock.lock()
        samples.removeAll(keepingCapacity: true)
        lock.unlock()

        session.startRunning()
        guard session.isRunning else {
            throw CaptureRecorderError.cannotStart
        }
        isRunning = true
    }

    /// 停掉采集并取走全部样本（已经转成 16kHz 单声道 Float32）。
    func stop() -> [Float] {
        if session.isRunning { session.stopRunning() }
        isRunning = false
        lock.lock()
        let result = samples
        samples.removeAll(keepingCapacity: true)
        lock.unlock()
        return result
    }

    /// 不停止采集，只看已经拿到多少样本（启动探测用）。
    func sampleCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return samples.count
    }

    // MARK: - AVCaptureAudioDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let mono = Self.decode(sampleBuffer) else { return }
        lock.lock()
        samples.append(contentsOf: mono)
        lock.unlock()
    }

    // MARK: - 样本解码

    /// 把 CMSampleBuffer 解成 16kHz 单声道 Float32。
    /// 支持 Float32 / Int16、交错与非交错布局；其它格式返回 nil（这一段直接丢弃）。
    static func decode(_ sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
            return nil
        }
        let asbd = asbdPointer.pointee
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(asbd.mChannelsPerFrame)
        let bits = Int(asbd.mBitsPerChannel)
        guard frames > 0, channels > 0, bits == 16 || bits == 32 else { return nil }

        var bufferList = AudioBufferList()
        var blockBuffer: CMBlockBuffer?
        let status = withUnsafeMutablePointer(to: &bufferList) { pointer in
            CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: pointer,
                bufferListSize: MemoryLayout<AudioBufferList>.size,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                blockBufferOut: &blockBuffer
            )
        }
        guard status == noErr, blockBuffer != nil else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bytesPerSample = bits / 8

        var mono = [Float](repeating: 0, count: frames)

        if isNonInterleaved {
            // 每个 AudioBuffer 是一个独立通道，逐帧混合。
            // Swift 里 mBuffers 直接就是 AudioBuffer（不是元组），取它的地址即可，
            // 避免手写结构体偏移（AudioBuffer 含指针，对齐不是 4 字节）。
            // bufferList 只按单个 AudioBuffer 的空间取得，最多安全访问 1 个；
            // 内置麦克风本身就是单声道，钳到 1 不会丢信息，也避免越界。
            let channelCount = min(channels, Int(bufferList.mNumberBuffers), 1)
            let buffers = withUnsafeMutablePointer(to: &bufferList.mBuffers) { pointer in
                UnsafeMutableBufferPointer(start: pointer, count: channelCount)
            }
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channelCount {
                    guard let base = buffers[channel].mData?.advanced(by: frame * bytesPerSample) else { continue }
                    sum += readSample(base, isFloat: isFloat)
                }
                mono[frame] = sum / Float(max(1, channels))
            }
        } else {
            // 交错：同一个 buffer 里按 帧 × 通道 排列
            let count = Int(bufferList.mNumberBuffers)
            guard count > 0, let data = bufferList.mBuffers.mData else { return nil }
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels {
                    let offset = (frame * channels + channel) * bytesPerSample
                    sum += readSample(data.advanced(by: offset), isFloat: isFloat)
                }
                mono[frame] = sum / Float(channels)
            }
        }

        return resample(mono, from: asbd.mSampleRate, to: 16_000)
    }

    private static func readSample(_ pointer: UnsafeMutableRawPointer, isFloat: Bool) -> Float {
        if isFloat {
            return pointer.assumingMemoryBound(to: Float.self).pointee
        }
        let value = pointer.assumingMemoryBound(to: Int16.self).pointee
        return Float(value) / 32_768.0
    }

    private static func resample(_ input: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        guard sourceRate > 0, targetRate > 0 else { return input }
        let ratio = sourceRate / targetRate
        if abs(ratio - 1) < 0.01 { return input }
        let count = Int(Double(input.count) / ratio)
        guard count > 0 else { return [] }
        var output = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let position = Double(index) * ratio
            let base = Int(position)
            let fraction = Float(position - Double(base))
            if base + 1 < input.count {
                output[index] = input[base] * (1 - fraction) + input[base + 1] * fraction
            } else if base < input.count {
                output[index] = input[base]
            }
        }
        return output
    }

    // MARK: - WAV 输出

    /// 写成 16kHz / 单声道 / 16bit PCM WAV，直接喂给 SFSpeechURLRecognitionRequest。
    static func writeWAV(_ samples: [Float], to url: URL) throws {
        let pcmCount = samples.count
        let dataLength = pcmCount * 2
        var data = Data()
        data.reserveCapacity(44 + dataLength)

        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(UInt32(36 + dataLength), to: &data)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE(UInt32(16), to: &data)       // fmt chunk 长度
        appendLE(UInt16(1), to: &data)        // PCM
        appendLE(UInt16(1), to: &data)        // 单声道
        appendLE(UInt32(16_000), to: &data)
        appendLE(UInt32(16_000 * 2), to: &data)
        appendLE(UInt16(2), to: &data)        // block align
        appendLE(UInt16(16), to: &data)       // bit depth
        data.append(contentsOf: Array("data".utf8))
        appendLE(UInt32(dataLength), to: &data)

        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            appendLE(Int16(clamped * 32_767), to: &data)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}

enum CaptureRecorderError: LocalizedError {
    case noDevice
    case cannotAddInput
    case cannotAddOutput
    case cannotStart

    var errorDescription: String? {
        switch self {
        case .noDevice:
            return "系统找不到麦克风采集设备（AVCaptureDevice.default(for: .audio) 为空）。"
        case .cannotAddInput:
            return "AVCaptureSession 拒绝麦克风输入。"
        case .cannotAddOutput:
            return "AVCaptureSession 拒绝音频数据输出。"
        case .cannotStart:
            return "AVCaptureSession.startRunning() 没有进入运行态。"
        }
    }
}
