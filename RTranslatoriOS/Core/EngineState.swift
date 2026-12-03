import Foundation
import SwiftUI

/// 全局翻译引擎选择状态。
@MainActor
final class EngineState: ObservableObject {
    enum EngineKind: String, CaseIterable, Identifiable {
        case apple
        case marian
        case onnx
        case mock

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .apple: return "Apple 设备端翻译（iOS 18.0+）"
            case .marian: return "Marian / opus-mt（小模型，按语言对）"
            case .onnx: return "RTranslator ONNX（NLLB 离线）"
            case .mock: return "演示引擎（Mock）"
            }
        }

        /// 设置页里的一行说明。
        var summary: String {
            switch self {
            case .apple:
                return "系统内置离线模型，零下载。iOS 18.0+ 可用，iOS 26 起延迟更低。"
            case .marian:
                return "中英双向已内置，装完即用；每个语言对约 400 MB，是 RTranslator v3 同源的 Marian 架构。"
            case .onnx:
                return "RTranslator v2 原版 NLLB 拆分模型，约 1.2 GB，质量更高但占内存。"
            case .mock:
                return "仅用于界面演示，不做真实翻译。"
            }
        }
    }

    @Published var kind: EngineKind = {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            return .apple
        }
        #endif
        return .mock
    }()

    var engine: TranslationEngine {
        switch kind {
        case .mock:
            return MockTranslationEngine()
        case .onnx:
            return ONNXTranslationEngine()
        case .marian:
            return MarianTranslationEngine()
        case .apple:
            #if canImport(Translation)
            if #available(iOS 18.0, *) {
                return AppleTranslationEngine()
            }
            #endif
            return MockTranslationEngine()
        }
    }
}
