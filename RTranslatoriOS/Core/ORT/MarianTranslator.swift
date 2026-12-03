import Foundation

/// opus-mt / Marian NMT 的 ONNX 推理实现。
///
/// 这条路线对应 RTranslator v3.00 所用的 Bergamot + SentencePiece 技术栈，
/// 但绕开了 Bergamot 的 C++ 编译链：直接消费 Hugging Face 上以 optimum
/// 导出的 ONNX 模型（Marian 是标准 encoder-decoder transformer）。
///
/// 目录约定 `Documents/RTranslatorModels/Marian/<源>-<目标>/`，需包含：
/// - `encoder_model.onnx`
/// - `decoder_model.onnx`           首步解码（需要 encoder_hidden_states）
/// - `decoder_with_past_model.onnx` 后续步解码（复用 KV cache）
/// - `config.json`                  层数 / 头数 / d_model / 特殊 token
/// - `source.spm`、`target.spm`     SentencePiece unigram 词表
///
/// 没有直接语言对时自动经英语中转（与 Bergamot 的 pivot 策略一致）。
///
/// 内部用 `NSLock` 串行化 session 构建与推理调用，因此标记为 @unchecked Sendable。
final class MarianTranslator: @unchecked Sendable {
    enum TranslationError: LocalizedError {
        case notReady(String)
        case modelMissing(String)
        case invalidOutput(String)

        var errorDescription: String? {
            switch self {
            case .notReady(let detail):
                return "Marian 引擎未就绪：\(detail)"
            case .modelMissing(let detail):
                return "缺少 Marian 模型：\(detail)"
            case .invalidOutput(let detail):
                return "模型输出异常：\(detail)"
            }
        }
    }

    // MARK: - 配置

    struct MarianConfig {
        var encoderLayers = 6
        var decoderLayers = 6
        var encoderHeads = 8
        var decoderHeads = 8
        var dModel = 512
        var decoderStartTokenID = 65_000
        var eosTokenID = 0
        var maxLength = 256

        var headDim: Int { max(dModel / max(decoderHeads, 1), 1) }
    }

    /// 一个已加载的语言对（三个 session + 两份词表）。
    private struct LoadedPair {
        let config: MarianConfig
        let sourceTokenizer: SentencePieceTokenizer
        let targetTokenizer: SentencePieceTokenizer
        let encoder: ORTSession
        let decoder: ORTSession
        let decoderWithPast: ORTSession
    }

    private static let encoderFile = "encoder_model.onnx"
    private static let decoderFile = "decoder_model.onnx"
    private static let decoderWithPastFile = "decoder_with_past_model.onnx"

    // MARK: - 状态

    private let rootDirectory: URL
    private let lock = NSLock()
    private var environment: ORTEnvironment?
    private var pairCache: [String: LoadedPair] = [:]

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    static let shared: MarianTranslator = {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let root = documents
            .appendingPathComponent("RTranslatorModels", isDirectory: true)
            .appendingPathComponent("Marian", isDirectory: true)
        return MarianTranslator(rootDirectory: root)
    }()

    // MARK: - 安装检测

    static func pairIdentifier(from source: Language, to target: Language) -> String {
        "\(source.rawValue)-\(target.rawValue)"
    }

    func directory(for source: Language, to target: Language) -> URL {
        rootDirectory.appendingPathComponent(
            Self.pairIdentifier(from: source, to: target),
            isDirectory: true
        )
    }

    /// 单个语言对目录是否含齐三个 ONNX 文件。
    func isPairInstalled(from source: Language, to target: Language) -> Bool {
        let base = directory(for: source, to: target)
        return [Self.encoderFile, Self.decoderFile, Self.decoderWithPastFile].allSatisfy {
            FileManager.default.fileExists(atPath: base.appendingPathComponent($0).path)
        }
    }

    /// 给定语言对是否可通过直接模型或英语中转完成翻译。
    func canTranslate(from source: Language, to target: Language) -> Bool {
        route(from: source, to: target) != nil
    }

    /// 返回实际使用的语言链，例如 en→ja 直连时是 [en, ja]，
    /// zh→ja 缺直连模型时是 [zh, en, ja]。
    func route(from source: Language, to target: Language) -> [Language]? {
        if source == target { return [source] }
        if isPairInstalled(from: source, to: target) { return [source, target] }
        if source != .english, target != .english,
           isPairInstalled(from: source, to: .english),
           isPairInstalled(from: .english, to: target) {
            return [source, .english, target]
        }
        return nil
    }

    /// 描述缺失的文件，用于设置页提示。
    func missingFiles(from source: Language, to target: Language) -> [String] {
        let base = directory(for: source, to: target)
        var missing: [String] = []
        for name in [Self.encoderFile, Self.decoderFile, Self.decoderWithPastFile, "config.json", "source.spm", "target.spm"] {
            if !FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path) {
                missing.append(name)
            }
        }
        return missing
    }

    // MARK: - 翻译

    /// 同步执行翻译（内部串行，调用方应放在后台线程）。
    func translate(_ text: String, from source: Language, to target: Language) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        lock.lock()
        defer { lock.unlock() }

        try ensureEnvironment()

        guard let route = route(from: source, to: target) else {
            throw TranslationError.modelMissing(
                "未安装 \(source.rawValue)→\(target.rawValue) 的模型，也未凑齐经英语中转的两个模型"
            )
        }

        var current = trimmed
        for index in 0..<(route.count - 1) {
            let pair = try loadPair(from: route[index], to: route[index + 1])
            current = try runPair(pair, text: current)
            if current.isEmpty { break }
        }
        return current
    }

    private func ensureEnvironment() throws {
        guard environment == nil else { return }
        environment = try ORTEnvironment()
    }

    private func loadPair(from source: Language, to target: Language) throws -> LoadedPair {
        let key = Self.pairIdentifier(from: source, to: target)
        if let cached = pairCache[key] { return cached }

        guard let env = environment else {
            throw TranslationError.notReady("ONNX Runtime 环境未创建")
        }

        let base = directory(for: source, to: target)
        let encoderURL = base.appendingPathComponent(Self.encoderFile)
        let decoderURL = base.appendingPathComponent(Self.decoderFile)
        let withPastURL = base.appendingPathComponent(Self.decoderWithPastFile)

        for url in [encoderURL, decoderURL, withPastURL] {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw TranslationError.modelMissing(url.lastPathComponent)
            }
        }

        let config = Self.readConfig(at: base)
        let sourceSPM = base.appendingPathComponent("source.spm")
        let targetSPM = base.appendingPathComponent("target.spm")
        guard FileManager.default.fileExists(atPath: sourceSPM.path),
              FileManager.default.fileExists(atPath: targetSPM.path) else {
            throw TranslationError.modelMissing("source.spm / target.spm")
        }

        let pair = LoadedPair(
            config: config,
            sourceTokenizer: try SentencePieceTokenizer(modelURL: sourceSPM),
            targetTokenizer: try SentencePieceTokenizer(modelURL: targetSPM),
            encoder: try env.makeSession(modelPath: encoderURL.path),
            decoder: try env.makeSession(modelPath: decoderURL.path),
            decoderWithPast: try env.makeSession(modelPath: withPastURL.path)
        )
        pairCache[key] = pair
        return pair
    }

    private func runPair(_ pair: LoadedPair, text: String) throws -> String {
        guard let env = environment else {
            throw TranslationError.notReady("ONNX Runtime 环境未创建")
        }

        let sourceIDs = pair.sourceTokenizer.encode(text)
        guard !sourceIDs.isEmpty else { return "" }

        // ---- 1. Encoder ----
        let sourceLength = sourceIDs.count
        let sourceShape: [Int64] = [1, Int64(sourceLength)]
        let inputIDs = try env.createInt64Tensor(sourceIDs.map(Int64.init), shape: sourceShape)
        let attentionMask = try env.createInt64Tensor(
            [Int64](repeating: 1, count: sourceLength),
            shape: sourceShape
        )

        let encoderOutputs = try pair.encoder.run(
            inputs: [
                (name: "input_ids", value: inputIDs),
                (name: "attention_mask", value: attentionMask)
            ],
            outputNames: ["last_hidden_state"]
        )
        guard let encoderHidden = encoderOutputs["last_hidden_state"] else {
            throw TranslationError.invalidOutput("encoder 未返回 last_hidden_state")
        }

        // ---- 2. 自回归解码 ----
        let config = pair.config
        let layers = max(config.decoderLayers, 1)
        let heads = Int64(max(config.decoderHeads, 1))
        let headDim = Int64(config.headDim)
        let emptyPastShape: [Int64] = [1, heads, 0, headDim]

        var generated: [Int] = []
        var currentToken = config.decoderStartTokenID
        var past: [String: ORTValue] = [:]
        var isFirstStep = true
        var lastToken = -1
        var repeatCount = 0
        let maxSteps = max(4, min(config.maxLength, 512))

        for _ in 0..<maxSteps {
            let tokenTensor = try env.createInt64Tensor([Int64(currentToken)], shape: [1, 1])

            var inputs: [(name: String, value: ORTValue)] = [
                (name: "input_ids", value: tokenTensor),
                (name: "encoder_attention_mask", value: attentionMask)
            ]

            if isFirstStep {
                inputs.append((name: "encoder_hidden_states", value: encoderHidden))
                // 首步四类 KV 都是空序列；同一个 ORTValue 可复用作多个输入。
                let emptyDecoderKey = try env.createZeroFloatTensor(shape: emptyPastShape)
                let emptyDecoderValue = try env.createZeroFloatTensor(shape: emptyPastShape)
                let emptyEncoderKey = try env.createZeroFloatTensor(shape: emptyPastShape)
                let emptyEncoderValue = try env.createZeroFloatTensor(shape: emptyPastShape)
                for layer in 0..<layers {
                    inputs.append((name: "past_key_values.\(layer).decoder.key", value: emptyDecoderKey))
                    inputs.append((name: "past_key_values.\(layer).decoder.value", value: emptyDecoderValue))
                    inputs.append((name: "past_key_values.\(layer).encoder.key", value: emptyEncoderKey))
                    inputs.append((name: "past_key_values.\(layer).encoder.value", value: emptyEncoderValue))
                }
            } else {
                for layer in 0..<layers {
                    let decoderKey = "present.\(layer).decoder.key"
                    let decoderValue = "present.\(layer).decoder.value"
                    let encoderKey = "present.\(layer).encoder.key"
                    let encoderValue = "present.\(layer).encoder.value"
                    guard let dk = past[decoderKey], let dv = past[decoderValue],
                          let ek = past[encoderKey], let ev = past[encoderValue] else {
                        throw TranslationError.invalidOutput("第 \(layer) 层 KV cache 缺失")
                    }
                    inputs.append((name: "past_key_values.\(layer).decoder.key", value: dk))
                    inputs.append((name: "past_key_values.\(layer).decoder.value", value: dv))
                    inputs.append((name: "past_key_values.\(layer).encoder.key", value: ek))
                    inputs.append((name: "past_key_values.\(layer).encoder.value", value: ev))
                }
            }

            let outputNames = (0..<layers).flatMap { layer in
                [
                    "present.\(layer).decoder.key",
                    "present.\(layer).decoder.value",
                    "present.\(layer).encoder.key",
                    "present.\(layer).encoder.value"
                ]
            } + ["logits"]

            let session = isFirstStep ? pair.decoder : pair.decoderWithPast
            let outputs = try session.run(inputs: inputs, outputNames: outputNames)
            guard let logits = outputs["logits"] else {
                throw TranslationError.invalidOutput("decoder 未返回 logits")
            }

            // 单步解码时 logits 形状是 [1, 1, vocab]，元素数即词表大小。
            let values = try logits.floatValues()
            guard !values.isEmpty else {
                throw TranslationError.invalidOutput("logits 为空")
            }
            var nextToken = 0
            var bestValue = values[0]
            for index in 1..<values.count where values[index] > bestValue {
                bestValue = values[index]
                nextToken = index
            }

            if nextToken == config.eosTokenID { break }
            generated.append(nextToken)

            // 退化保护：同 token 连续过多说明模型跑偏，提前收敛。
            if nextToken == lastToken {
                repeatCount += 1
                if repeatCount >= 6 { break }
            } else {
                repeatCount = 0
                lastToken = nextToken
            }

            // 只保留 present.*，避免把 logits 的缓冲也一直挂住。
            var nextPast: [String: ORTValue] = [:]
            for layer in 0..<layers {
                for suffix in ["decoder.key", "decoder.value", "encoder.key", "encoder.value"] {
                    let name = "present.\(layer).\(suffix)"
                    nextPast[name] = outputs[name]
                }
            }
            past = nextPast
            isFirstStep = false
            currentToken = nextToken
        }

        return pair.targetTokenizer.decode(generated)
    }

    // MARK: - config.json

    private static func readConfig(at directory: URL) -> MarianConfig {
        var config = MarianConfig()
        var merged: [String: Any] = [:]

        for name in ["config.json", "generation_config.json"] {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            for (key, value) in json where merged[key] == nil {
                merged[key] = value
            }
        }

        func intValue(_ keys: String...) -> Int? {
            for key in keys {
                if let number = merged[key] as? NSNumber { return number.intValue }
                if let text = merged[key] as? String, let number = Int(text) { return number }
            }
            return nil
        }

        if let value = intValue("encoder_layers") { config.encoderLayers = value }
        if let value = intValue("decoder_layers") { config.decoderLayers = value }
        if let value = intValue("encoder_attention_heads") { config.encoderHeads = value }
        if let value = intValue("decoder_attention_heads") { config.decoderHeads = value }
        if let value = intValue("d_model", "hidden_size") { config.dModel = value }
        if let value = intValue("decoder_start_token_id", "bos_token_id") {
            config.decoderStartTokenID = value
        }
        if let value = intValue("eos_token_id") { config.eosTokenID = value }
        if let value = intValue("max_length") { config.maxLength = value }

        if config.dModel % max(config.decoderHeads, 1) != 0 {
            config.decoderHeads = 8
        }
        return config
    }
}
