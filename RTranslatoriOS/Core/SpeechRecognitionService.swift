import Foundation
import AVFoundation
import Speech

enum SpeechServiceError: LocalizedError {
    case speechAuthorizationDenied
    case microphoneDenied
    case recognizerUnavailable
    case alreadyListening

    var errorDescription: String? {
        switch self {
        case .speechAuthorizationDenied: return "未获得语音识别权限，请在系统设置中开启。"
        case .microphoneDenied: return "未获得麦克风权限，请在系统设置中开启。"
        case .recognizerUnavailable: return "当前语言或设备不支持语音识别。"
        case .alreadyListening: return "已经在聆听中。"
        }
    }
}

/// 基于 Apple Speech 框架的语音识别。
/// 在 iOS 原型中替代 RTranslator 的 Whisper ONNX 推理；后续可替换为同一协议下的 Whisper 引擎。
@MainActor
final class SpeechRecognitionService: ObservableObject {
    @Published private(set) var transcript: String = ""
    @Published private(set) var isListening: Bool = false
    @Published private(set) var authorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined

    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var hasInstalledTap = false

    func requestAuthorization() async {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        authorizationStatus = status
    }

    func start(locale: Locale) async throws {
        guard authorizationStatus == .authorized else {
            throw SpeechServiceError.speechAuthorizationDenied
        }
        guard await requestMicrophonePermission() else {
            throw SpeechServiceError.microphoneDenied
        }
        guard !isListening else { throw SpeechServiceError.alreadyListening }

        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw SpeechServiceError.recognizerUnavailable
        }
        self.recognizer = recognizer

        let session = AVAudioSession.sharedInstance()
        // playAndRecord：麦克风拾音的同时，允许把翻译语音输出到蓝牙耳机。
        // allowBluetooth -> HFP（耳机麦克风+扬声器）；allowBluetoothA2DP -> 高音质输出（仍用手机麦克风）。
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        )
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        recognitionRequest.shouldReportPartialResults = true
        self.request = recognitionRequest

        transcript = ""
        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        if hasInstalledTap {
            inputNode.removeTap(onBus: 0)
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            recognitionRequest.append(buffer)
        }
        hasInstalledTap = true

        audioEngine.prepare()
        try audioEngine.start()
        isListening = true

        recognitionTask = recognizer.recognitionTask(with: recognitionRequest) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.transcript = result.bestTranscription.formattedString
                }
                if error != nil || result?.isFinal == true {
                    self.stop()
                }
            }
        }
    }

    func stop() {
        if hasInstalledTap {
            audioEngine.inputNode.removeTap(onBus: 0)
            hasInstalledTap = false
        }
        audioEngine.stop()
        request?.endAudio()
        recognitionTask?.cancel()
        request = nil
        recognitionTask = nil
        isListening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
