import Foundation

/// 用于 UI 预览和模拟器演示的假翻译引擎，不依赖任何模型。
struct MockTranslationEngine: TranslationEngine {
    var displayName: String { "演示引擎（Mock）" }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }
        // 模拟一点异步延迟，让 UI loading 状态可见。
        try await Task.sleep(nanoseconds: 250_000_000)
        return "[\(source.rawValue) → \(target.rawValue)] \(trimmed)"
    }
}
