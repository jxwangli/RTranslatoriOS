import Foundation

#if canImport(ONNXRuntime)
import ONNXRuntime
#endif

/// RTranslator 模型后端骨架。
///
/// RTranslator v2/v3 把 NLLB / Whisper / Bergamot 等模型转成 ONNX int8，
/// 并用 SentencePiece、Bergamot、fastText 做分词/语言识别。iOS 侧需要：
/// 1. 把这些 C++ 库编译成 iOS 静态库（或改用 Core ML / ONNX Runtime iOS）。
/// 2. 按 RTranslator 的拆分方式加载 encoder / decoder / kv-cache 模型。
/// 3. 复用 Tokenizer 逻辑，实现 beam search。
///
/// 当前文件保留接口和模型检查，推理部分留 TODO，方便后续在 Mac/Xcode 上接入。
final class ONNXTranslationEngine: TranslationEngine {
    var displayName: String { "RTranslator ONNX" }

    private let modelManager: ModelManager

    init(modelManager: ModelManager = .shared) {
        self.modelManager = modelManager
    }

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        // ModelManager 是 @MainActor，切回主线程读取模型状态。
        let (key, hasModel) = await MainActor.run {
            (
                modelManager.modelKey(from: source, to: target),
                modelManager.hasModel(for: source, to: target)
            )
        }
        guard hasModel else {
            throw TranslationEngineError.modelMissing(key)
        }

        #if canImport(ONNXRuntime)
        // TODO: 创建 ORTSession，加载 encoder/decoder，调用 SentencePiece tokenizer，
        // 按 RTranslator 的 KV-cache 方案逐步生成 token，再做 detokenize。
        throw TranslationEngineError.notImplemented
        #else
        // 未添加 ONNX Runtime 依赖时，保持可编译状态。
        throw TranslationEngineError.notAvailable
        #endif
    }
}
