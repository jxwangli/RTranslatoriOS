import Foundation
import Speech

/// 识别本地视频文件中的语音。
/// SFSpeechURLRecognitionRequest 支持直接读取视频/音频文件音轨，无需手动 AVAssetReader 解码。
@MainActor
final class VideoSpeechService: ObservableObject {
    @Published private(set) var transcript: String = ""
    @Published private(set) var isRecognizing: Bool = false
    @Published private(set) var errorMessage: String?

    private var recognitionTask: SFSpeechRecognitionTask?

    static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    func recognize(url: URL, locale: Locale) async throws {
        stop()

        let status = await Self.requestAuthorization()
        guard status == .authorized else {
            throw SpeechServiceError.speechAuthorizationDenied
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw SpeechServiceError.recognizerUnavailable
        }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = true
        transcript = ""
        errorMessage = nil
        isRecognizing = true

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.transcript = result.bestTranscription.formattedString
                }
                if let error {
                    self.errorMessage = error.localizedDescription
                    self.isRecognizing = false
                    self.recognitionTask = nil
                } else if result?.isFinal == true {
                    self.isRecognizing = false
                    self.recognitionTask = nil
                }
            }
        }
    }

    func stop() {
        recognitionTask?.cancel()
        recognitionTask = nil
        isRecognizing = false
    }
}
