import Foundation

/// 翻译引擎统一接口。Apple 在线/离线翻译、RTranslator ONNX 模型、演示用 Mock 都遵循此协议。
protocol TranslationEngine {
    var displayName: String { get }
    func translate(_ text: String, from source: Language, to target: Language) async throws -> String
}

enum TranslationEngineError: LocalizedError {
    case notAvailable
    case notImplemented
    case modelMissing(String)
    case emptyInput
    case engineUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .notAvailable:
            return "当前环境不支持该翻译引擎。"
        case .notImplemented:
            return "该引擎尚未接入完整推理代码。"
        case .modelMissing(let key):
            return "缺少模型文件：\(key)。请在设置中下载或手动导入。"
        case .emptyInput:
            return "请输入要翻译的内容。"
        case .engineUnavailable(let detail):
            return "翻译引擎暂不可用：\(detail)"
        }
    }
}
