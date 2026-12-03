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
                return "RTranslator v3 同源的 Marian 架构，每语言对约 400 MB。轻量版需自行导入模型。"
            case .onnx:
                return "RTranslator v2 原版 NLLB 拆分模型，约 1.2 GB，质量更高但占内存。"
            case .mock:
                return "仅用于界面演示，不做真实翻译。"
            }
        }
    }

    @Published var kind: EngineKind = {
        // 启动参数可强制指定引擎，例如 `--engine=marian`。
        // 模拟器上 Apple 翻译框架不可用，只能靠它来验证其他引擎。
        if let override = EngineState.launchOverride() { return override }
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            return .apple
        }
        #endif
        return .mock
    }()

    /// 解析 `--engine=<kind>` 启动参数。
    private static func launchOverride() -> EngineKind? {
        let prefix = "--engine="
        for argument in ProcessInfo.processInfo.arguments where argument.hasPrefix(prefix) {
            let raw = String(argument.dropFirst(prefix.count))
            if let kind = EngineKind(rawValue: raw) { return kind }
        }
        return nil
    }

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
