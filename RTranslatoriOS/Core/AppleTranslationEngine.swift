import Foundation

#if canImport(Translation)
import Translation

/// 使用 iOS 26+ 系统 Translation 框架的 TranslationSession 做设备端翻译。
/// 直接构造 TranslationSession 的 API 从 iOS 26 起可用；更低系统版本会回退到 Mock 引擎。
/// RTranslator 模型后端见 ONNXTranslationEngine。
@available(iOS 26.0, *)
struct AppleTranslationEngine: TranslationEngine {
    var displayName: String { "Apple 设备端翻译" }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        let session = TranslationSession(
            installedSource: Locale.Language(identifier: source.localeIdentifier),
            target: Locale.Language(identifier: target.localeIdentifier)
        )
        let response = try await session.translate(trimmed)
        return response.targetText
    }
}
#endif
