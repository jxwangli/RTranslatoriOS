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

    /// 单次请求的完成器。超时与正常返回会竞速，必须保证 continuation 只 resume 一次，
    /// 否则 Swift 运行时直接崩（"tried to resume twice"）。
    fileprivate final class Completion: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let continuation: CheckedContinuation<String, Error>

        init(_ continuation: CheckedContinuation<String, Error>) {
            self.continuation = continuation
        }

        func finish(_ result: Result<String, Error>) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()
            continuation.resume(with: result)
        }
    }

    fileprivate struct Job {
        let id: Int
        let text: String
        let completion: Completion
    }

    /// 传给 `.translationTask` 的配置；语言对变化时重建，触发任务重新执行。
    @Published fileprivate var configuration: TranslationSession.Configuration?

    /// AsyncStream 只能有一个消费者，换语言对时换一条新的流。
    fileprivate var stream: AsyncStream<Job>?
    private var sink: AsyncStream<Job>.Continuation?

    private var currentKey: String?
    private var consumerReady = false
    private var nextID = 0
    /// 流的代次。切换语言对时递增，用来避免旧消费循环退出时把新循环的就绪标志抹掉。
    private var streamGeneration = 0
    /// 尚未收到结果的请求，用于语言对切换时统一回收，避免 continuation 永久悬挂。
    private var pending: [Int: Completion] = [:]

    private init() {}

    func translate(
        _ text: String,
        from source: Language,
        to target: Language,
        timeout: TimeInterval = 45
    ) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationEngineError.emptyInput }

        let key = "\(source.rawValue)->\(target.rawValue)"
        if currentKey != key || sink == nil {
            // 旧语言对的请求不能再等下去了
            failAllPending(reason: "语言对已切换为 \(source.displayName)→\(target.displayName)")
            currentKey = key
            streamGeneration += 1
            sink?.finish()
            let (newStream, newSink) = AsyncStream<Job>.makeStream()
            stream = newStream
            sink = newSink
            consumerReady = false
            configuration = TranslationSession.Configuration(
                source: Locale.Language(identifier: source.localeIdentifier),
                target: Locale.Language(identifier: target.localeIdentifier)
            )
        }

        // 宿主视图没挂上时不要无限等待
        guard await waitForConsumer() else {
            throw TranslationEngineError.engineUnavailable("翻译会话未能建立，宿主视图未就绪")
        }

        let id = nextID
        nextID += 1

        return try await withCheckedThrowingContinuation { continuation in
            let completion = Completion(continuation)

            guard let sink else {
                completion.finish(.failure(TranslationEngineError.engineUnavailable("翻译会话未建立")))
                return
            }

            pending[id] = completion
            sink.yield(Job(id: id, text: trimmed, completion: completion))

            // 超时兜底：语言包没下载、App 被切后台导致 translationTask 被取消时，
            // session.translate 可能永不返回，没有这道保险调用方会一直卡住。
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                guard let expired = self.pending.removeValue(forKey: id) else { return }
                expired.finish(.failure(TranslationEngineError.engineUnavailable(
                    "翻译超时（\(Int(timeout)) 秒没有返回）。常见原因：该语言包正在下载或尚未安装、网络不通，或 App 在后台被系统挂起。请确认网络后重试。"
                )))
            }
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

    private func failAllPending(reason: String) {
        let all = pending
        pending.removeAll()
        for (_, completion) in all {
            completion.finish(.failure(TranslationEngineError.engineUnavailable(reason)))
        }
    }

    /// 把系统 `TranslationError` 翻成用户能看懂的中文。
    private func describe(_ error: Error) -> Error {
        let raw = String(describing: error)
        let lower = raw.lowercased()

        // TranslationError.notInstalled：语言支持但没装，且当前 session 无法请求下载
        if lower.contains("notinstalled") || lower.contains("not installed") {
            return TranslationEngineError.engineUnavailable(
                "该语言包尚未下载。请保持联网，重新发起一次翻译并在系统弹窗中允许下载；也可以到「设置 > 通用 > 语言与地区」添加对应语言。"
            )
        }
        // TranslationError.unableToTranslate：系统拿不到模型（模拟器上必定出现）
        if lower.contains("unable to translate") || lower.contains("unabletotranslate") {
            return TranslationEngineError.engineUnavailable(
                "系统无法完成这次翻译，通常是该语言对的语言包还没下载好。请联网后重试，首次使用某种语言需要在弹窗里允许下载。"
            )
        }
        if lower.contains("unsupported") || lower.contains("notsupported") {
            return TranslationEngineError.engineUnavailable("Apple 系统暂不支持该语言对：\(raw)")
        }
        if lower.contains("nothingtotranslate") || lower.contains("nothing to translate") {
            return TranslationEngineError.emptyInput
        }
        if lower.contains("cancel") {
            return TranslationEngineError.engineUnavailable("翻译被系统取消，通常是 App 退到后台导致，回到前台重试即可。")
        }
        if lower.contains("alreadyinprogress") || lower.contains("in progress") {
            return TranslationEngineError.engineUnavailable("上一句还在翻译中，请稍后重试。")
        }
        return TranslationEngineError.engineUnavailable("Apple 翻译失败：\(raw)")
    }

    /// 由宿主视图在 `.translationTask` 回调里调用，持续消费请求直到语言对切换。
    fileprivate func consume(session: TranslationSession) async {
        guard let stream else { return }
        let generation = streamGeneration

        consumerReady = true

        for await job in stream {
            do {
                let response = try await session.translate(job.text)
                pending.removeValue(forKey: job.id)
                job.completion.finish(.success(response.targetText))
            } catch {
                pending.removeValue(forKey: job.id)
                job.completion.finish(.failure(describe(error)))
            }
        }

        // 只有自己仍是当前代次时才复位，否则会把已重建的新循环标成未就绪
        if generation == streamGeneration {
            consumerReady = false
        }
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
