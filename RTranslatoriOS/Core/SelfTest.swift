import Foundation
import UIKit

/// 翻译自检：跑一组固定句子，把原文、译文、耗时都摊开来看。
///
/// 两个入口：
/// - **设置页按钮**：装完点一下，当场看真实译文。
/// - **命令行**：`xcrun simctl launch --console <device> com.rtranslator.ios --selftest`
///
/// 注意：Apple 的 Translation 框架**在模拟器上不工作**（Apple 的硬性限制），
/// 模拟器里跑只会得到 `Unable to Translate`。要看真实效果必须在 iPhone 真机上跑。
@MainActor
enum SelfTest {
    struct Item {
        let text: String
        let from: Language
        let to: Language
        var pair: String { "\(from.rawValue)->\(to.rawValue)" }
    }

    struct Result: Identifiable {
        let id = UUID()
        let source: String
        let pair: String
        let output: String?
        let failure: String?
        let seconds: Double

        var succeeded: Bool { output != nil }
    }

    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("--selftest")
    }

    /// 覆盖短句、长句、口语、数字、否定，以及中英双向。
    static let items: [Item] = [
        Item(text: "Hello.", from: .english, to: .chineseSimplified),
        Item(text: "How are you today?", from: .english, to: .chineseSimplified),
        Item(text: "Where is the nearest subway station?", from: .english, to: .chineseSimplified),
        Item(text: "I would like a cup of coffee with milk, no sugar.", from: .english, to: .chineseSimplified),
        Item(text: "The meeting has been postponed until next Monday.", from: .english, to: .chineseSimplified),
        Item(text: "I don't think he will come.", from: .english, to: .chineseSimplified),
        Item(text: "请把护照给我看一下。", from: .chineseSimplified, to: .english),
        Item(text: "这个多少钱？可以便宜一点吗？", from: .chineseSimplified, to: .english),
        Item(text: "我们明天下午三点在公司门口集合。", from: .chineseSimplified, to: .english),
        Item(text: "Good morning, nice to meet you.", from: .english, to: .japanese)
    ]

    /// 逐句翻译，每句完成就回调一次，方便 UI 边跑边显示。
    ///
    /// `items` 传 nil 时跑完整清单；命令行模式下会按引擎能力裁剪。
    static func run(
        engine: TranslationEngine,
        items: [Item]? = nil,
        onStart: (@MainActor (Item) -> Void)? = nil,
        onResult: (@MainActor (Result) -> Void)? = nil
    ) async -> [Result] {
        var results: [Result] = []
        for item in items ?? Self.items {
            onStart?(item)
            let started = Date()
            let result: Result
            do {
                let output = try await engine.translate(item.text, from: item.from, to: item.to)
                result = Result(
                    source: item.text, pair: item.pair,
                    output: output, failure: nil,
                    seconds: Date().timeIntervalSince(started)
                )
            } catch {
                result = Result(
                    source: item.text, pair: item.pair,
                    output: nil, failure: error.localizedDescription,
                    seconds: Date().timeIntervalSince(started)
                )
            }
            results.append(result)
            onResult?(result)
        }
        return results
    }

    // MARK: - 命令行模式

    private static func emit(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func runAndExit(engineState: EngineState) async {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        emit("SELFTEST START app=\(version) ios=\(UIDevice.current.systemVersion) engine=\(engineState.kind.rawValue)")

        // 等 SwiftUI 把 background 里的宿主视图挂上，translationTask 才会给出 session
        try? await Task.sleep(nanoseconds: 2_500_000_000)

        let engine = engineState.engine
        emit("SELFTEST ENGINE \(engine.displayName)")

        // Marian 按语言对装模型，没装的方向必然失败，先剔掉再跑，
        // 这样日志里的 FAIL 才是真问题。
        var items = Self.items
        if engineState.kind == .marian {
            items = items.filter {
                MarianTranslator.shared.canTranslate(from: $0.from, to: $0.to)
            }
            emit("SELFTEST ITEMS \(items.count)/\(Self.items.count) 个语言对已安装")
        }

        let results = await run(engine: engine, items: items, onStart: { item in
            // 先打出「要跑哪一句」，万一推理过程崩了，日志里也能看到断点。
            emit("SELFTEST TRY \(item.pair) | \(item.text)")
        }) { result in
            if let output = result.output {
                emit(String(
                    format: "SELFTEST %@ OK %.2fs | %@ | %@",
                    result.pair, result.seconds, result.source, output
                ))
            } else {
                emit(String(
                    format: "SELFTEST %@ FAIL %.2fs | %@ | %@",
                    result.pair, result.seconds, result.source, result.failure ?? "unknown"
                ))
            }
        }

        let ok = results.filter(\.succeeded).count
        let average = results.isEmpty ? 0 : results.reduce(0) { $0 + $1.seconds } / Double(results.count)
        emit(String(format: "SELFTEST DONE ok=%d fail=%d avg=%.2fs", ok, results.count - ok, average))
        exit(0)
    }
}
