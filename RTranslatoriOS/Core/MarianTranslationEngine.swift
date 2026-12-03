import Foundation

/// opus-mt / Marian ONNX 引擎的 App 层适配。
///
/// 与 `ONNXTranslationEngine`（NLLB）并列，对应 RTranslator v3.00 那条
/// Bergamot 路线的「小模型」特性：每个语言对约 30–80 MB，而不是 NLLB 的 1.2 GB。
/// 模型按语言对独立安装，缺直连时自动经英语中转。
final class MarianTranslationEngine: TranslationEngine {
    var displayName: String { "Marian / opus-mt ONNX（按语言对）" }

    private let translator: MarianTranslator

    init(translator: MarianTranslator = .shared) {
        self.translator = translator
    }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        // 先用主线程侧的文件检查快速失败，给出可读的缺失说明。
        let ready = await MainActor.run {
            translator.canTranslate(from: source, to: target)
        }
        guard ready else {
            let detail = await MainActor.run {
                translator.missingFiles(from: source, to: target).joined(separator: ", ")
            }
            let pairName = MarianTranslator.pairIdentifier(from: source, to: target)
            throw TranslationEngineError.modelMissing(
                detail.isEmpty ? pairName : "\(pairName)（\(detail)）"
            )
        }

        // ORT 推理同步阻塞，放到后台队列，避免卡住 UI。
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try translator.translate(trimmed, from: source, to: target)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 供设置页做「预热」，提前把 session 建好，首次翻译不用等加载。
    func warmUp(from source: Language, to target: Language) async throws {
        let ready = await MainActor.run {
            translator.canTranslate(from: source, to: target)
        }
        guard ready else { return }
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    _ = try translator.translate("hello", from: source, to: target)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } as Void
    }
}
