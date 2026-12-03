import Foundation
import UIKit

/// 可在模拟器 / 真机上自动跑的翻译自检。
///
/// 用法：
/// ```
/// xcrun simctl launch --console <device> com.rtranslator.ios --selftest
/// ```
/// 会把每句的原文、译文、耗时打到 stdout，跑完退出进程。
@MainActor
enum SelfTest {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("--selftest")
    }

    private struct TestCase {
        let text: String
        let from: Language
        let to: Language
    }

    /// 覆盖短句、长句、口语、专名、数字、否定，以及中英双向。
    private static let cases: [TestCase] = [
        TestCase(text: "Hello.", from: .english, to: .chineseSimplified),
        TestCase(text: "How are you today?", from: .english, to: .chineseSimplified),
        TestCase(text: "Where is the nearest subway station?", from: .english, to: .chineseSimplified),
        TestCase(text: "I would like a cup of coffee with milk, no sugar.", from: .english, to: .chineseSimplified),
        TestCase(text: "The meeting has been postponed until next Monday.", from: .english, to: .chineseSimplified),
        TestCase(text: "I don't think he will come.", from: .english, to: .chineseSimplified),
        TestCase(text: "请把护照给我看一下。", from: .chineseSimplified, to: .english),
        TestCase(text: "这个多少钱？可以便宜一点吗？", from: .chineseSimplified, to: .english),
        TestCase(text: "我们明天下午三点在公司门口集合。", from: .chineseSimplified, to: .english),
        TestCase(text: "Good morning, nice to meet you.", from: .english, to: .japanese)
    ]

    private static func emit(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func run(engineState: EngineState) async {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        emit("SELFTEST START app=\(version) ios=\(UIDevice.current.systemVersion) engine=\(engineState.kind.rawValue)")

        // 等 SwiftUI 把 background 里的宿主视图挂上，translationTask 才会给出 session
        try? await Task.sleep(nanoseconds: 2_500_000_000)

        let engine = engineState.engine
        emit("SELFTEST ENGINE \(engine.displayName)")

        var ok = 0
        var fail = 0
        var total: Double = 0

        for (index, item) in cases.enumerated() {
            let started = Date()
            do {
                let output = try await engine.translate(item.text, from: item.from, to: item.to)
                let cost = Date().timeIntervalSince(started)
                total += cost
                ok += 1
                emit(String(
                    format: "SELFTEST [%d] OK %.2fs %@->%@ | %@ | %@",
                    index + 1, cost, item.from.rawValue, item.to.rawValue, item.text, output
                ))
            } catch {
                fail += 1
                emit("SELFTEST [\(index + 1)] FAIL \(item.from.rawValue)->\(item.to.rawValue) | \(item.text) | \(error.localizedDescription)")
            }
        }

        let average = ok > 0 ? total / Double(ok) : 0
        emit(String(format: "SELFTEST DONE ok=%d fail=%d avg=%.2fs", ok, fail, average))
        exit(0)
    }
}
