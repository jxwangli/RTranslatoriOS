import Foundation

/// 管理 iOS App Documents 下的 RTranslator 模型文件。
/// 模型可通过设置页下载，或用 iTunes/Finder 文件共享手动导入（参考 RTranslator Sideloading）。
@MainActor
final class ModelManager: ObservableObject {
    static let shared = ModelManager()

    @Published private(set) var installedModels: [URL] = []

    let modelsDirectory: URL

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        modelsDirectory = documents.appendingPathComponent("RTranslatorModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        refresh()
    }

    func refresh() {
        installedModels = (try? FileManager.default.contentsOfDirectory(
            at: modelsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
    }

    /// RTranslator NLLB 离线翻译所需的完整文件集合。
    static let nllbRequiredFiles: [String] = [
        "NLLB_encoder.onnx",
        "NLLB_decoder.onnx",
        "NLLB_cache_initializer.onnx",
        "NLLB_embed_and_lm_head.onnx",
        "sentencepiece_bpe.model"
    ]

    /// RTranslator 官方 NLLB 模型下载地址（GitHub Release）。
    /// 与 RTranslator v2.00 的模型文件名保持一致。
    static let nllbModelBaseURL = "https://github.com/niedev/RTranslator/releases/download/v2.00/"

    var nllbModelsAvailable: Bool {
        missingNLLBFiles.isEmpty
    }

    var missingNLLBFiles: [String] {
        Self.nllbRequiredFiles.filter { name in
            !installedModels.contains { $0.lastPathComponent == name }
        }
    }

    func modelKey(from source: Language, to target: Language) -> String {
        "\(source.rawValue)-\(target.rawValue).onnx"
    }

    func hasModel(for source: Language, to target: Language) -> Bool {
        let key = modelKey(from: source, to: target)
        return installedModels.contains { $0.lastPathComponent == key }
    }

    /// 下载模型文件到 Documents/RTranslatorModels。
    /// - Parameters:
    ///   - url: 模型直链，例如 RTranslator Release 中的 onnx 资源地址。
    ///   - filename: 本地文件名，建议用 modelKey(from:to:) 的返回值。
    ///   - progress: 0...1 的下载进度回调。
    @discardableResult
    func download(
        from url: URL,
        filename: String,
        progress: @escaping (Double) -> Void = { _ in }
    ) async throws -> URL {
        let destination = modelsDirectory.appendingPathComponent(filename)
        let temporary = modelsDirectory.appendingPathComponent("\(filename).download")

        let (bytes, response) = try await URLSession.shared.bytes(from: url)
        let total = response.expectedContentLength
        var buffer = Data()
        var received: Int64 = 0

        for try await byte in bytes {
            buffer.append(byte)
            received += 1
            if buffer.count >= 64 * 1024 {
                if FileManager.default.fileExists(atPath: temporary.path) {
                    try buffer.append(to: temporary)
                } else {
                    try buffer.write(to: temporary)
                }
                buffer.removeAll(keepingCapacity: true)
                if total > 0 {
                    progress(Double(received) / Double(total))
                }
            }
        }
        if !buffer.isEmpty {
            if FileManager.default.fileExists(atPath: temporary.path) {
                try buffer.append(to: temporary)
            } else {
                try buffer.write(to: temporary)
            }
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        progress(1)
        refresh()
        return destination
    }

    func removeModel(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        refresh()
    }
}

private extension Data {
    /// 把数据追加到已存在的文件末尾。
    func append(to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: self)
    }
}
