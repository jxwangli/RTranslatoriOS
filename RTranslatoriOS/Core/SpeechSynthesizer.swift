import Foundation
import AVFoundation

/// 基于 AVSpeechSynthesizer 的 TTS，替代 RTranslator 在 Android 上使用的系统 TTS。
@MainActor
final class SpeechSynthesizer: ObservableObject {
    private let synthesizer = AVSpeechSynthesizer()

    func speak(_ text: String, language: Language) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // 正在录音时不能改音频类别（改了会把麦克风通道拆掉，识别当场断），
        // 交给 AudioSessionController 判断。
        AudioSessionController.shared.ensurePlayback()
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: language.localeIdentifier)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }
}
