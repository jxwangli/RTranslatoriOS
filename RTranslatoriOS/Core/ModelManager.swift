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

    // MARK: - Marian / opus-mt 语言对模型
    //
    // 每个语言对放在 Documents/RTranslatorModels/Marian/<源>-<目标>/ 下，
    // 由 optimum 以 `text2text-generation-with-past` 任务导出，共 6 个文件。

    static let marianFileNames: [String] = [
        "encoder_model.onnx",
        "decoder_model.onnx",
        "decoder_with_past_model.onnx",
        "config.json",
        "source.spm",
        "target.spm"
    ]

    var marianRootDirectory: URL {
        modelsDirectory.appendingPathComponent("Marian", isDirectory: true)
    }

    /// 随 App 包内置的语言对目录（Resources/Models/Marian 被整体拷进 bundle）。
    var bundledMarianRootDirectory: URL? {
        guard let resource = Bundle.main.resourceURL else { return nil }
        let url = resource.appendingPathComponent("Marian", isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return url
    }

    private static let marianRequiredFiles = [
        "encoder_model.onnx",
        "decoder_model.onnx",
        "decoder_with_past_model.onnx"
    ]

    private func completePairs(in root: URL?) -> [String] {
        guard let root,
              let entries = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
              ) else { return [] }

        return entries.compactMap { entry -> String? in
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                return nil
            }
            let complete = Self.marianRequiredFiles.allSatisfy {
                FileManager.default.fileExists(atPath: entry.appendingPathComponent($0).path)
            }
            return complete ? entry.lastPathComponent : nil
        }
    }

    /// 内置在安装包里的语言对，例如 ["en-zh", "zh-en"]。
    var bundledMarianPairs: [String] {
        completePairs(in: bundledMarianRootDirectory).sorted()
    }

    /// 已在 Documents 里另外装的语言对。
    var downloadedMarianPairs: [String] {
        completePairs(in: marianRootDirectory).sorted()
    }

    /// 可用的语言对 = 内置 + 用户下载。
    var installedMarianPairs: [String] {
        Array(Set(bundledMarianPairs + downloadedMarianPairs)).sorted()
    }

    func isMarianPairInstalled(from source: Language, to target: Language) -> Bool {
        let identifier = "\(source.rawValue)-\(target.rawValue)"
        return installedMarianPairs.contains(identifier)
    }

    /// 是否随包内置（内置的不可删除）。
    func isMarianPairBundled(identifier: String) -> Bool {
        bundledMarianPairs.contains(identifier)
    }

    func missingMarianFiles(from source: Language, to target: Language) -> [String] {
        if isMarianPairInstalled(from: source, to: target) { return [] }
        let directory = marianRootDirectory
            .appendingPathComponent("\(source.rawValue)-\(target.rawValue)", isDirectory: true)
        return Self.marianFileNames.filter {
            !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    /// 从一个基地址逐个下载某语言对的全部文件。
    /// - Parameter baseURL: 形如 `https://host/path/opus-mt-en-zh/`，末尾需带 `/`。
    func downloadMarianPair(
        from source: Language,
        to target: Language,
        baseURL: URL,
        progress: @escaping (Double, String) -> Void = { _, _ in }
    ) async throws {
        let identifier = "\(source.rawValue)-\(target.rawValue)"
        let directory = marianRootDirectory.appendingPathComponent(identifier, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for (index, name) in Self.marianFileNames.enumerated() {
            let remote = baseURL.appendingPathComponent(name)
            let destination = directory.appendingPathComponent(name)
            progress(Double(index) / Double(Self.marianFileNames.count), name)

            let (temporary, response) = try await URLSession.shared.download(from: remote)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        progress(1, "完成")
        refresh()
    }

    func removeMarianPair(identifier: String) {
        let directory = marianRootDirectory.appendingPathComponent(identifier, isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        refresh()
    }

    func removeMarianPair(from source: Language, to target: Language) {
        removeMarianPair(identifier: "\(source.rawValue)-\(target.rawValue)")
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
