import ReplayKit
import CoreMedia
import AudioToolbox

/// ReplayKit 广播上传扩展：抓其他 App 的系统音频（`.audioApp`），重采样成 16kHz 单声道，
/// 通过 127.0.0.1 上的 TCP 送给主 App 做识别翻译。
///
/// 为什么不用 App Group 共享内存：App Groups 能力不支持免费个人证书，免费重签时扩展
/// 拿不到共享容器。回环 socket 不需要任何 entitlement，只要扩展被正确嵌入就能工作。
class SampleHandler: RPBroadcastSampleHandler {
    private let server = AudioSocketServer()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        server.onClientConnected = { NSLog("[RTranslator] 主 App 已连接") }
        server.onClientDisconnected = { NSLog("[RTranslator] 主 App 已断开") }
        server.start()
        NSLog("[RTranslator] 广播已启动，端口 %d", Int(AudioSocket.port))
    }

    override func broadcastPaused() {
        NSLog("[RTranslator] 广播暂停")
    }

    override func broadcastResumed() {
        NSLog("[RTranslator] 广播恢复")
    }

    override func broadcastFinished() {
        server.stop()
        NSLog("[RTranslator] 广播结束")
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp else { return }
        // 没有客户端在听就不用花 CPU 重采样。
        guard server.hasClient else { return }
        guard let samples = resampleTo16kMono(sampleBuffer) else { return }
        server.send(kind: .audio, payload: samples)
    }

    // MARK: - Resample

    private func resampleTo16kMono(_ sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        guard let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else { return nil }
        let asbd = asbdPointer.pointee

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
        guard status == noErr else { return nil }

        let channels = Int(asbd.mChannelsPerFrame)
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0, channels > 0, let data = bufferList.mBuffers.mData else { return nil }

        let floats = data.assumingMemoryBound(to: Float.self)
        var mono = [Float](repeating: 0, count: frameCount)
        for frame in 0..<frameCount {
            var sum: Float = 0
            for channel in 0..<channels {
                sum += floats[frame * channels + channel]
            }
            mono[frame] = sum / Float(channels)
        }

        let sourceRate = asbd.mSampleRate
        if abs(sourceRate - 16_000) < 1 { return mono }
        return resample(mono, from: sourceRate, to: 16_000)
    }

    private func resample(_ input: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        let ratio = sourceRate / targetRate
        let outputCount = Int(Double(input.count) / ratio)
        guard outputCount > 0 else { return [] }
        var output = [Float](repeating: 0, count: outputCount)
        for index in 0..<outputCount {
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
}
