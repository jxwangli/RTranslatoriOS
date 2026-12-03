import Foundation

/// `--selftest` 下的最小诊断输出。
///
/// 同时写 stderr 与 os_log：进程被系统直接杀掉（jetsam / SIGKILL）时 stderr
/// 可能来不及落盘，而 `NSLog` 已经进了 os_log，事后能从系统日志里捞出来。
///
/// 只在带 `--selftest` 启动时生效，正常使用不会产生任何输出。
enum DebugTrace {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("--selftest")

    static func note(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let text = message()
        NSLog("%@", text)
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}
