import Foundation

#if canImport(Translation)
import Translation

/// 使用 iOS 17.4+ 系统 Translation 框架，可在部分语言上实现设备端翻译。
/// 这是让 iOS 原型立刻可运行的默认后端；RTranslator 模型后端见 ONNXTranslationEngine。
@available(iOS 17.4, *)
struct AppleTranslationEngine: TranslationEngine {
    var displayName: String { "Apple 设备端翻译" }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        let sourceLanguage = Locale.Language(identifier: source.localeIdentifier)
        let targetLanguage = Locale.Language(identifier: target.localeIdentifier)
        return try await TranslationManager.shared.translate(
            trimmed,
            from: sourceLanguage,
            to: targetLanguage
        )
    }
}
#endif
