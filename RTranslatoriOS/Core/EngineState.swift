import Foundation
import SwiftUI

/// 全局翻译引擎选择状态。
@MainActor
final class EngineState: ObservableObject {
    enum EngineKind: String, CaseIterable, Identifiable {
        case apple
        case onnx
        case mock

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .apple: return "Apple 设备端翻译（iOS 26.0+）"
            case .onnx: return "RTranslator ONNX（NLLB 离线）"
            case .mock: return "演示引擎（Mock）"
            }
        }
    }

    @Published var kind: EngineKind = {
        #if canImport(Translation)
        if #available(iOS 26.0, *) {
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
        case .apple:
            #if canImport(Translation)
            if #available(iOS 26.0, *) {
                return AppleTranslationEngine()
            }
            #endif
            return MockTranslationEngine()
        }
    }
}
