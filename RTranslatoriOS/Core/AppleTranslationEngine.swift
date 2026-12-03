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
/// - **iOS 26.0**：新增 `TranslationSession(installedSource:target:)`。注意这个方法只认
///   **已经装在设备上**的语言包，它拿到的 session 无法请求用户下载（会抛 `notInstalled`）。
///   真机实测把它当主路径会导致「第一次用必定失败」，所以这里统一走 `translationTask`：
///   它是系统唯一能弹出「下载语言包」授权的入口。
///
/// 另外：Translation 框架**在模拟器上不工作**（Apple 的硬性限制），只能在真机验证。
@available(iOS 18.0, *)
struct AppleTranslationEngine: TranslationEngine {
    var displayName: String { "Apple 设备端翻译" }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        return try await AppleTranslationBridge.shared.translate(
            trimmed,
            from: source,
            to: target
        )
    }
}
#endif
