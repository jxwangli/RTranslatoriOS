import Foundation

#if canImport(Translation)
import Translation

/// 使用系统 Translation 框架的设备端翻译。
///
/// 版本差异（这是 Apple 自己的 API 演进，不是本项目的限制）：
/// - **iOS 17.4**：只有 `translationPresentation` 这种「弹系统翻译面板」的用法，
///   拿不到可编程的 session，无法做实时同传。
/// - **iOS 18.0**：`TranslationSession` 与 `translationTask` 出现，可以挂一个隐藏视图
///   把 session 交给我们的代码 —— 走 `AppleTranslationBridge`。
/// - **iOS 26.0**：新增 `TranslationSession(installedSource:target:)`，可以脱离视图直接
///   构造 session，延迟更低 —— 直接走这条路。
///
/// 所以本引擎在 iOS 18.0 及以上可用；17.x 请用 Marian / NLLB 引擎。
@available(iOS 18.0, *)
struct AppleTranslationEngine: TranslationEngine {
    var displayName: String { "Apple 设备端翻译" }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        if #available(iOS 26.0, *) {
            let session = TranslationSession(
                installedSource: Locale.Language(identifier: source.localeIdentifier),
                target: Locale.Language(identifier: target.localeIdentifier)
            )
            let response = try await session.translate(trimmed)
            return response.targetText
        } else {
            return try await AppleTranslationBridge.shared.translate(
                trimmed,
                from: source,
                to: target
            )
        }
    }
}
#endif
