import Foundation

#if canImport(Translation)
import Translation

/// 使用 iOS 18+ 系统 Translation 框架的 TranslationSession 做设备端翻译。
/// 这是让 iOS 原型立刻可运行的默认后端；RTranslator 模型后端见 ONNXTranslationEngine。
@available(iOS 18.0, *)
struct AppleTranslationEngine: TranslationEngine {
    var displayName: String { "Apple 设备端翻译" }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        let configuration = TranslationSession.Configuration(
            source: Locale.Language(identifier: source.localeIdentifier),
            target: Locale.Language(identifier: target.localeIdentifier)
        )
        let session = TranslationSession(configuration: configuration)
        let response = try await session.translate(trimmed)
        return response.targetText
    }
}
#endif
