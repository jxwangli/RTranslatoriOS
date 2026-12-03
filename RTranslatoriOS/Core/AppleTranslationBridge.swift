import Foundation
import SwiftUI

#if canImport(Translation)
import Translation

/// iOS 18–25 上没有 `TranslationSession(installedSource:target:)`（那是 iOS 26 才加的），
/// 唯一能拿到 session 的途径是 SwiftUI 的 `.translationTask`，而它必须挂在视图上。
///
/// 这里把宿主视图放在根视图的 background 里（0 尺寸、不参与交互），
/// 翻译请求用 AsyncStream 送进 session 的消费循环，结果用 continuation 回传。
///
/// 顺带一个好处：`.translationTask` 是系统唯一会弹「下载语言包」授权的入口，
/// 用户首次翻译没装的语言时会看到系统提示，装完即可离线用。
@available(iOS 18.0, *)
@MainActor
final class AppleTranslationBridge: ObservableObject {
    static let shared = AppleTranslationBridge()

    fileprivate struct Job {
        let text: String
        let continuation: CheckedContinuation<String, Error>
    }

    /// 传给 `.translationTask` 的配置；语言对变化时重建，触发任务重新执行。
    @Published fileprivate var configuration: TranslationSession.Configuration?

    /// AsyncStream 只能有一个消费者，换语言对时换一条新的流。
    fileprivate var stream: AsyncStream<Job>?

    private var sink: AsyncStream<Job>.Continuation?
    private var currentKey: String?
    private var consumerReady = false
    private var consumerWaiters: [CheckedContinuation<Void, Never>] = []

    private init() {}

    func translate(_ text: String, from source: Language, to target: Language) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        let key = "\(source.rawValue)->\(target.rawValue)"
        if currentKey != key || sink == nil {
            currentKey = key
            sink?.finish()
            let (newStream, newSink) = AsyncStream<Job>.makeStream()
            stream = newStream
            sink = newSink
            configuration = TranslationSession.Configuration(
                source: Locale.Language(identifier: source.localeIdentifier),
                target: Locale.Language(identifier: target.localeIdentifier)
            )
        }

        // 宿主视图没挂上时不要无限等待
        let ready = await waitForConsumer()
        guard ready else {
            throw TranslationEngineError.engineUnavailable("翻译会话未能建立，宿主视图未就绪")
        }

        return try await withCheckedThrowingContinuation { continuation in
            guard let sink else {
                continuation.resume(throwing: TranslationEngineError.engineUnavailable("翻译会话未建立"))
                return
            }
            sink.yield(Job(text: trimmed, continuation: continuation))
        }
    }

    private func waitForConsumer() async -> Bool {
        guard !consumerReady else { return true }
        // 最多等 2 秒，让 SwiftUI 把 background 视图装进层级
        for _ in 0..<20 {
            if consumerReady { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return consumerReady
    }

    /// 由宿主视图在 `.translationTask` 回调里调用，持续消费请求直到语言对切换。
    fileprivate func consume(session: TranslationSession) async {
        guard let stream else { return }

        consumerReady = true
        for waiter in consumerWaiters { waiter.resume() }
        consumerWaiters.removeAll()

        for await job in stream {
            do {
                let response = try await session.translate(job.text)
                job.continuation.resume(returning: response.targetText)
            } catch {
                job.continuation.resume(throwing: error)
            }
        }

        consumerReady = false
    }
}

/// 0 尺寸的宿主视图，只为了拿到 `.translationTask` 提供的 TranslationSession。
@available(iOS 18.0, *)
struct AppleTranslationBridgeHost: View {
    @ObservedObject private var bridge = AppleTranslationBridge.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .translationTask(bridge.configuration) { session in
                await bridge.consume(session: session)
            }
    }
}
#endif
