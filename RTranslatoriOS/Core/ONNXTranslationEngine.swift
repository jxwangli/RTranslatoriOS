import Foundation

/// RTranslator 原版模型后端。
///
/// 使用与 RTranslator v2.00 完全一致的 NLLB ONNX 推理流程：
/// - ONNX Runtime C API
/// - SentencePiece BPE 分词（Swift 实现，无需 C++ 静态库）
/// - encoder → cache_initializer → decoder(KV cache) → embed/lm_head → detokenize
///
/// 需要以下模型文件放在 Documents/RTranslatorModels/：
/// - NLLB_encoder.onnx
/// - NLLB_decoder.onnx
/// - NLLB_cache_initializer.onnx
/// - NLLB_embed_and_lm_head.onnx
/// - sentencepiece_bpe.model
final class ONNXTranslationEngine: TranslationEngine {
    var displayName: String { "RTranslator ONNX（NLLB 离线）" }

    private let modelManager: ModelManager

    init(modelManager: ModelManager = .shared) {
        self.modelManager = modelManager
    }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        // 检查 NLLB 所需的完整模型集合
        let available = await MainActor.run { modelManager.nllbModelsAvailable }
        guard available else {
            let missing = await MainActor.run { modelManager.missingNLLBFiles }
            throw TranslationEngineError.modelMissing(missing.joined(separator: ", "))
        }

        // ORT 推理是同步阻塞的，放到后台线程避免卡 UI。
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try NLLBTranslator.shared.translate(trimmed, from: source, to: target)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 供设置页检测引擎状态。
    func warmUp() async throws {
        let available = await MainActor.run { modelManager.nllbModelsAvailable }
        guard available else { return }
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try NLLBTranslator.shared.prepare()
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } as Void
    }
}
