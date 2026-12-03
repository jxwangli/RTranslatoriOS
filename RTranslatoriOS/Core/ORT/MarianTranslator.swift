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
/// - `source.spm`、`target.spm`     SentencePiece unigram 分词模型
/// - `vocab.json`                   两端合并后的联合词表（模型真正的 id 空间）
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
        /// 生成时禁止出现的 token（`bad_words_ids` / `pad_token_id`），-1 表示不限制。
        var padTokenID = -1
        /// 重复惩罚。Marian 用贪心解码时，极短输入（如 "Hello"）容易一路复读
        /// 同一个词直到撞上句长上限，1.1 左右足以打断这种退化，又不损伤长句。
        var repetitionPenalty: Float = 1.1

        var headDim: Int { max(dModel / max(decoderHeads, 1), 1) }
    }

    /// 一个已加载的语言对（三个 session + 分词器 + 联合词表）。
    private struct LoadedPair {
        let config: MarianConfig
        let sourceTokenizer: SentencePieceTokenizer
        let targetTokenizer: SentencePieceTokenizer
        /// 联合词表；缺 `vocab.json` 时为 nil，此时退回 spm 原生 id。
        let vocabulary: MarianVocabulary?
        /// spm id → 联合词表 id，按 source.spm 词表预先算好。
        let sourceIDMap: [Int]?
        let encoder: ORTSession
        let decoder: ORTSession
        let decoderWithPast: ORTSession
    }

    // 模型文件名主干。iOS 上用的 onnxruntime 是 minimal 构建，
    // **编译期去掉了 ONNX protobuf 解析器**，只认预转换的 `.ort` 格式；
    // 完整版 runtime 则两者都认。所以这里两种后缀都找，`.ort` 优先。
    private static let encoderStem = "encoder_model"
    private static let decoderStem = "decoder_model"
    private static let decoderWithPastStem = "decoder_with_past_model"
    private static let modelExtensions = ["ort", "onnx"]

    /// 按 `.ort` → `.onnx` 顺序定位一个模型文件。
    private static func resolveModel(_ base: URL, stem: String) -> URL? {
        for ext in modelExtensions {
            let url = base.appendingPathComponent("\(stem).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// 三个模型文件是否齐全（后缀不限）。
    private static func hasCompleteModel(_ base: URL) -> Bool {
        [encoderStem, decoderStem, decoderWithPastStem].allSatisfy {
            resolveModel(base, stem: $0) != nil
        }
    }

    // MARK: - 诊断

    /// 只在 `--selftest` 下打开：把加载与推理的关键节点打进 stderr 与系统日志。
    ///
    /// ONNX Runtime 是 C 代码，崩在里面的栈未必有符号；按阶段打点能直接定位
    /// 是环境、会话、还是某一步推理出问题。
    private func trace(_ message: @autoclosure () -> String) {
        DebugTrace.note("MARIAN \(message())")
    }

    // MARK: - 状态

    /// 模型搜索根目录，按顺序优先。第一个是 Documents（用户下载/导入的），
    /// 第二个是 App 包内置目录（随 ipa 一起安装，零操作可用）。
    private let roots: [URL]
    private let lock = NSLock()
    private var environment: ORTEnvironment?
    private var pairCache: [String: LoadedPair] = [:]

    init(rootDirectory: URL) {
        self.roots = [rootDirectory]
    }

    init(searchRoots: [URL]) {
        self.roots = searchRoots
    }

    static let shared: MarianTranslator = {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var roots: [URL] = [
            documents
                .appendingPathComponent("RTranslatorModels", isDirectory: true)
                .appendingPathComponent("Marian", isDirectory: true)
        ]
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Marian", isDirectory: true) {
            roots.append(bundled)
        }
        return MarianTranslator(searchRoots: roots)
    }()

    /// 用户可写入的目录（下载/导入目标）。
    var writableRoot: URL {
        roots[0]
    }

    /// App 包内置模型目录，没有则为 nil。
    var bundledRoot: URL? {
        roots.count > 1 ? roots[1] : nil
    }

    // MARK: - 安装检测

    static func pairIdentifier(from source: Language, to target: Language) -> String {
        "\(source.rawValue)-\(target.rawValue)"
    }

    /// 用户目录里的语言对路径（可能还不存在）。
    func directory(for source: Language, to target: Language) -> URL {
        writableRoot.appendingPathComponent(
            Self.pairIdentifier(from: source, to: target),
            isDirectory: true
        )
    }

    /// 实际可用的语言对目录：先找用户目录，再找内置目录。
    func installedDirectory(for source: Language, to target: Language) -> URL? {
        let name = Self.pairIdentifier(from: source, to: target)
        for root in roots {
            let candidate = root.appendingPathComponent(name, isDirectory: true)
            if Self.hasCompleteModel(candidate) { return candidate }
        }
        return nil
    }

    /// 该语言对是否随包内置（用户不可删除）。
    func isBundledPair(from source: Language, to target: Language) -> Bool {
        guard let bundled = bundledRoot else { return false }
        let candidate = bundled.appendingPathComponent(
            Self.pairIdentifier(from: source, to: target),
            isDirectory: true
        )
        return Self.hasCompleteModel(candidate)
    }

    /// 单个语言对是否含齐三个 ONNX 文件（用户目录或内置均可）。
    func isPairInstalled(from source: Language, to target: Language) -> Bool {
        installedDirectory(for: source, to: target) != nil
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

    /// 描述缺失的文件，用于设置页提示。已内置则视为不缺。
    func missingFiles(from source: Language, to target: Language) -> [String] {
        if isPairInstalled(from: source, to: target) { return [] }
        let base = directory(for: source, to: target)
        var missing: [String] = []
        for name in ["encoder_model.ort|onnx", "decoder_model.ort|onnx", "decoder_with_past_model.ort|onnx",
                     "config.json", "source.spm", "target.spm", "vocab.json"] {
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
        trace("translate \(source.rawValue)->\(target.rawValue) chars=\(trimmed.count) route=\(route.map(\.rawValue).joined(separator: ">"))")

        var outputs: [String] = []
        for segment in Self.splitIntoSentences(trimmed) {
            var piece = segment
            for index in 0..<(route.count - 1) {
                let pair = try loadPair(from: route[index], to: route[index + 1])
                piece = try runPair(pair, text: piece)
                if piece.isEmpty { break }
            }
            if !piece.isEmpty { outputs.append(piece) }
        }
        return outputs.joined(separator: target.isSpaceDelimited ? " " : "")
    }

    /// 把长文本拆成句子，逐句翻译。
    ///
    /// Marian 是单句模型：两句连着喂进去，输出常常只剩最后一句
    /// （实测 168 字符的两句英文，只译出后一句）。但把短句切碎也会丢上下文，
    /// 所以只有长文本才切 —— 80 字符以下整段翻译。
    ///
    /// 切分交给 Foundation 的 `.bySentences`，它能正确处理 `Mr.`、`8:45 P.M.`
    /// 这类缩写与小数点，比按标点硬切可靠。
    static func splitIntoSentences(_ text: String) -> [String] {
        guard text.count >= 80 else { return [text] }

        var segments: [String] = []
        text.enumerateSubstrings(
            in: text.startIndex..<text.endIndex,
            options: [.bySentences, .substringNotRequired]
        ) { _, range, _, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { segments.append(sentence) }
        }

        return segments.isEmpty ? [text] : segments
    }

    private func ensureEnvironment() throws {
        guard environment == nil else { return }
        trace("creating ORT environment")
        environment = try ORTEnvironment()
        trace("ORT environment ok")
    }

    private func loadPair(from source: Language, to target: Language) throws -> LoadedPair {
        let key = Self.pairIdentifier(from: source, to: target)
        if let cached = pairCache[key] { return cached }

        guard let env = environment else {
            throw TranslationError.notReady("ONNX Runtime 环境未创建")
        }

        guard let base = installedDirectory(for: source, to: target) else {
            throw TranslationError.modelMissing(
                "\(source.rawValue)→\(target.rawValue) 既未内置也未安装"
            )
        }
        guard let encoderURL = Self.resolveModel(base, stem: Self.encoderStem) else {
            throw TranslationError.modelMissing("encoder_model.ort / .onnx")
        }
        guard let decoderURL = Self.resolveModel(base, stem: Self.decoderStem) else {
            throw TranslationError.modelMissing("decoder_model.ort / .onnx")
        }
        guard let withPastURL = Self.resolveModel(base, stem: Self.decoderWithPastStem) else {
            throw TranslationError.modelMissing("decoder_with_past_model.ort / .onnx")
        }
        trace("models encoder=\(encoderURL.lastPathComponent) decoder=\(decoderURL.lastPathComponent) past=\(withPastURL.lastPathComponent)")

        trace("loadPair \(source.rawValue)->\(target.rawValue) base=\(base.lastPathComponent)")
        let config = Self.readConfig(at: base)
        trace("config layers=\(config.decoderLayers) start=\(config.decoderStartTokenID) eos=\(config.eosTokenID) pad=\(config.padTokenID)")
        let sourceSPM = base.appendingPathComponent("source.spm")
        let targetSPM = base.appendingPathComponent("target.spm")
        guard FileManager.default.fileExists(atPath: sourceSPM.path),
              FileManager.default.fileExists(atPath: targetSPM.path) else {
            throw TranslationError.modelMissing("source.spm / target.spm")
        }
        trace("spm files present")

        let sourceTokenizer = try SentencePieceTokenizer(modelURL: sourceSPM)
        trace("loaded source.spm pieces=\(sourceTokenizer.vocabularySize)")
        let targetTokenizer = try SentencePieceTokenizer(modelURL: targetSPM)
        trace("loaded target.spm pieces=\(targetTokenizer.vocabularySize)")

        // `vocab.json` 是模型真正的 id 空间（两端合并的联合词表）。缺它就只能
        // 退回 spm 原生 id —— 对 opus-mt 这类模型会翻错，所以文件存在但解析失败
        // 直接报错，而不是静默降级。
        let vocabularyURL = base.appendingPathComponent("vocab.json")
        var vocabulary: MarianVocabulary?
        if FileManager.default.fileExists(atPath: vocabularyURL.path) {
            vocabulary = try MarianVocabulary(url: vocabularyURL)
            trace("loaded vocab.json size=\(vocabulary?.size ?? -1) unk=\(vocabulary?.unkID ?? -1)")
        } else {
            trace("WARNING vocab.json 缺失，退回 spm 原生 id")
        }

        trace("creating ORT sessions")
        let encoder = try env.makeSession(modelPath: encoderURL.path)
        trace("session encoder ok")
        let decoder = try env.makeSession(modelPath: decoderURL.path)
        trace("session decoder ok")
        let decoderWithPast = try env.makeSession(modelPath: withPastURL.path)
        trace("session decoder_with_past ok")

        let pair = LoadedPair(
            config: config,
            sourceTokenizer: sourceTokenizer,
            targetTokenizer: targetTokenizer,
            vocabulary: vocabulary,
            sourceIDMap: vocabulary?.buildIDMap(for: sourceTokenizer),
            encoder: encoder,
            decoder: decoder,
            decoderWithPast: decoderWithPast
        )
        pairCache[key] = pair
        trace("pair ready \(key)")
        return pair
    }

    private func runPair(_ pair: LoadedPair, text: String) throws -> String {
        guard let env = environment else {
            throw TranslationError.notReady("ONNX Runtime 环境未创建")
        }

        // ---- 0. 分词 ----
        // Marian 的源端必须以 `</s>` 收尾：少了它，解码器拿不到「输入结束」这个
        // 信号，输出会退化成繁体、复读或直接乱码（本地用真实模型对比过）。
        var spmIDs = pair.sourceTokenizer.encode(text)
        guard !spmIDs.isEmpty else { return "" }
        let eosID = pair.sourceTokenizer.eosID
        if spmIDs.last != eosID { spmIDs.append(eosID) }

        // spm id ≠ 模型 id：`source.spm` 的词表顺序与联合词表 `vocab.json` 不同，
        // 必须逐项换算，否则模型读到的是别的 token。
        let sourceIDs: [Int]
        if let map = pair.sourceIDMap, let vocabulary = pair.vocabulary {
            sourceIDs = spmIDs.map { id in
                guard id >= 0, id < map.count else { return vocabulary.unkID }
                return map[id]
            }
        } else {
            sourceIDs = spmIDs
        }

        // ---- 1. Encoder ----
        let sourceLength = sourceIDs.count
        trace("encode \"\(text.prefix(24))\" spm=\(spmIDs.count) model=\(sourceLength) head=\(sourceIDs.prefix(6))")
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
        trace("encoder done")

        // ---- 2. 自回归解码 ----
        // optimum 导出的 `decoder_model.onnx` 是「首步」图：只有 input_ids /
        // encoder_attention_mask / encoder_hidden_states 三个输入，不接受 KV cache。
        // 从第二步开始换成 `decoder_with_past_model.onnx`，由它接收 past_key_values.*。
        let config = pair.config
        let layers = max(config.decoderLayers, 1)

        var generated: [Int] = []
        var currentToken = config.decoderStartTokenID
        /// 解码器自身的 KV，每步都会变长。
        var decoderPast: [String: ORTValue] = [:]
        /// 编码器侧的 KV，首步算出来后恒定不变，后续每步都要重新喂进去。
        var encoderPast: [String: ORTValue] = [:]
        var isFirstStep = true
        var lastToken = -1
        var repeatCount = 0
        /// 已经吐出的 token，用于重复惩罚。
        var usedTokens = Set<Int>()
        // 输出长度按输入长度放大，避免长句被截断，也避免短句白跑几百步。
        let maxSteps = max(16, min(config.maxLength, sourceLength * 3 + 12))

        for _ in 0..<maxSteps {
            let tokenTensor = try env.createInt64Tensor([Int64(currentToken)], shape: [1, 1])

            var inputs: [(name: String, value: ORTValue)] = [
                (name: "input_ids", value: tokenTensor),
                (name: "encoder_attention_mask", value: attentionMask)
            ]

            if isFirstStep {
                inputs.append((name: "encoder_hidden_states", value: encoderHidden))
            } else {
                for layer in 0..<layers {
                    let decoderKey = "present.\(layer).decoder.key"
                    let decoderValue = "present.\(layer).decoder.value"
                    let encoderKey = "present.\(layer).encoder.key"
                    let encoderValue = "present.\(layer).encoder.value"
                    guard let dk = decoderPast[decoderKey], let dv = decoderPast[decoderValue],
                          let ek = encoderPast[encoderKey], let ev = encoderPast[encoderValue] else {
                        throw TranslationError.invalidOutput("第 \(layer) 层 KV cache 缺失")
                    }
                    inputs.append((name: "past_key_values.\(layer).decoder.key", value: dk))
                    inputs.append((name: "past_key_values.\(layer).decoder.value", value: dv))
                    inputs.append((name: "past_key_values.\(layer).encoder.key", value: ek))
                    inputs.append((name: "past_key_values.\(layer).encoder.value", value: ev))
                }
            }

            // 关键差异：`decoder_with_past_model.onnx` 只回传解码器侧的 KV，
            // 编码器侧 KV 不再输出（它不会变）。所以首步要把 encoder KV 存下来复用，
            // 后续步的输出名也只请求 decoder KV。
            let presentSuffixes = isFirstStep
                ? ["decoder.key", "decoder.value", "encoder.key", "encoder.value"]
                : ["decoder.key", "decoder.value"]
            let outputNames = (0..<layers).flatMap { layer in
                presentSuffixes.map { "present.\(layer).\($0)" }
            } + ["logits"]

            let session = isFirstStep ? pair.decoder : pair.decoderWithPast
            let outputs = try session.run(inputs: inputs, outputNames: outputNames)
            if isFirstStep { trace("decode step0 ok out=\(outputs.count)") }
            guard let logits = outputs["logits"] else {
                throw TranslationError.invalidOutput("decoder 未返回 logits")
            }

            // 单步解码时 logits 形状是 [1, 1, vocab]，元素数即词表大小。
            let values = try logits.floatValues()
            guard !values.isEmpty else {
                throw TranslationError.invalidOutput("logits 为空")
            }

            // 贪心解码 + 重复惩罚：Marian 在极短输入上会一路复读同一个词
            // （"Hello" → "你好 你好 你好…" 直到撞上步数上限），对已出现的
            // token 降权即可打断。顺带屏蔽 pad —— 它等于 decoder_start，
            // 被当成正文吐出来会污染结果。
            let penalty = config.repetitionPenalty
            var nextToken = 0
            var bestValue = -Float.greatestFiniteMagnitude
            for index in 0..<values.count where index != config.padTokenID {
                var score = values[index]
                if penalty > 1, usedTokens.contains(index) {
                    score = score > 0 ? score / penalty : score * penalty
                }
                if score > bestValue {
                    bestValue = score
                    nextToken = index
                }
            }

            if nextToken == config.eosTokenID { break }
            generated.append(nextToken)
            usedTokens.insert(nextToken)

            // 退化保护：同 token 连续过多说明模型跑偏，提前收敛。
            if nextToken == lastToken {
                repeatCount += 1
                if repeatCount >= 6 { break }
            } else {
                repeatCount = 0
                lastToken = nextToken
            }

            // 只保留 present.*，避免把 logits 的缓冲也一直挂住。
            var nextDecoderPast: [String: ORTValue] = [:]
            for layer in 0..<layers {
                for suffix in ["decoder.key", "decoder.value"] {
                    let name = "present.\(layer).\(suffix)"
                    nextDecoderPast[name] = outputs[name]
                }
            }
            if isFirstStep {
                for layer in 0..<layers {
                    for suffix in ["encoder.key", "encoder.value"] {
                        let name = "present.\(layer).\(suffix)"
                        encoderPast[name] = outputs[name]
                    }
                }
            }
            decoderPast = nextDecoderPast
            isFirstStep = false
            currentToken = nextToken
        }

        // 解码器吐出的是**联合词表** id，必须用同一套词表还原文本；
        // 拿 `target.spm` 去解会拼出完全不相干的字。
        trace("decode finished tokens=\(generated.count)")
        if let vocabulary = pair.vocabulary {
            return vocabulary.decode(generated)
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
        // pad 与 decoder_start 通常是同一个 id，生成阶段必须屏蔽。
        if let value = intValue("pad_token_id") { config.padTokenID = value }
        // config.json 的 bad_words_ids 与 pad 重复，读不出 pad 时用它兜底。
        if config.padTokenID < 0,
           let groups = merged["bad_words_ids"] as? [[NSNumber]],
           let first = groups.first?.first {
            config.padTokenID = first.intValue
        }

        if config.dModel % max(config.decoderHeads, 1) != 0 {
            config.decoderHeads = 8
        }
        return config
    }
}
