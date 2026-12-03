import ReplayKit
import CoreMedia
import AudioToolbox

/// ReplayKit 广播上传扩展：捕获其他 App 的系统音频（.audioApp），
/// 转成 16kHz mono Float32 写入 App Group 共享环形缓冲，供主 App 识别翻译。
///
/// 参考 voiceping-ai/ios-android-offline-speech-translation 的 SampleHandler 实现。
class SampleHandler: RPBroadcastSampleHandler {
    private var ringBuffer: SharedAudioRingBuffer?
    private var stopCheckTimer: DispatchSourceTimer?
    private var didFinish = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ringBuffer = SharedAudioRingBuffer(isProducer: true)
        ringBuffer?.setActive(true)
        ringBuffer?.setRequestStop(false)
        registerStopNotification()
        startStopCheckTimer()
        post(DarwinNotifications.broadcastStarted)
    }

    override func broadcastPaused() {
        ringBuffer?.setActive(false)
    }

    override func broadcastResumed() {
        ringBuffer?.setActive(true)
    }

    override func broadcastFinished() {
        stopCheckTimer?.cancel()
        stopCheckTimer = nil
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
        ringBuffer?.setActive(false)
        ringBuffer = nil
        post(DarwinNotifications.broadcastStopped)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp, !didFinish else { return }
        guard let ringBuffer else { return }
        if ringBuffer.requestStop {
            didFinish = true
            finishBroadcastWithError(NSError(
                domain: "com.rtranslator.ios", code: 0,
                userInfo: [NSLocalizedFailureReasonErrorKey: "用户停止了广播"]
            ))
            return
        }

        guard let samples = resampleTo16kMono(sampleBuffer) else { return }
        ringBuffer.write(samples)
        post(DarwinNotifications.audioReady)
    }

    // MARK: - Resample

    private func resampleTo16kMono(_ sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription).pointee
        var bufferList = AudioBufferList()
        var blockBuffer: CMBlockBuffer?
        let status = withUnsafeMutablePointer(to: &bufferList) { blPtr in
            CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: blPtr,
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
        guard frameCount > 0, let data = bufferList.mBuffers.mData else { return nil }

        let floats = data.assumingMemoryBound(to: Float.self)
        var mono = [Float](repeating: 0, count: frameCount)
        for frame in 0..<frameCount {
            var sum: Float = 0
            for channel in 0..<channels {
                sum += floats[frame * channels + channel]
            }
            mono[frame] = sum / Float(max(channels, 1))
        }

        let sourceRate = asbd.mSampleRate
        if abs(sourceRate - 16_000) < 1 { return mono }
        return resample(mono, from: sourceRate, to: 16_000)
    }

    private func resample(_ input: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        let ratio = sourceRate / targetRate
        let outputCount = Int(Double(input.count) / ratio)
        var output = [Float](repeating: 0, count: outputCount)
        for i in 0..<outputCount {
            let position = Double(i) * ratio
            let index = Int(position)
            let fraction = Float(position - Double(index))
            if index + 1 < input.count {
                output[i] = input[index] * (1 - fraction) + input[index + 1] * fraction
            } else if index < input.count {
                output[i] = input[index]
            }
        }
        return output
    }

    // MARK: - IPC

    private func post(_ name: CFString) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name), nil, nil, true
        )
    }

    private func registerStopNotification() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let handler = Unmanaged<SampleHandler>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async {
                    guard !handler.didFinish else { return }
                    handler.didFinish = true
                    handler.finishBroadcastWithError(NSError(
                        domain: "com.rtranslator.ios", code: 0,
                        userInfo: [NSLocalizedFailureReasonErrorKey: "用户停止了广播"]
                    ))
                }
            },
            DarwinNotifications.stopBroadcast.rawValue, nil, .deliverImmediately
        )
    }

    private func startStopCheckTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.2)
        timer.setEventHandler { [weak self] in
            guard let self, !self.didFinish else { return }
            guard let rb = self.ringBuffer, rb.requestStop else { return }
            self.didFinish = true
            self.finishBroadcastWithError(NSError(
                domain: "com.rtranslator.ios", code: 0,
                userInfo: [NSLocalizedFailureReasonErrorKey: "用户停止了广播"]
            ))
        }
        timer.resume()
        stopCheckTimer = timer
    }
}
