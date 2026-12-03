import Foundation

/// RTranslator 原版 NLLB 推理流程的 iOS 移植。
///
/// 完全对应 `Translator.java`（NLLB_CACHE 模式）：
/// 1. SentencePiece 分词 → NLLB id 映射 → 加源语言 token 与 EOS
/// 2. encoder(input_ids, attention_mask) → last_hidden_state
/// 3. cache_initializer(encoder_hidden_states) → 每层 encoder K/V
/// 4. decoder 自回归循环（12 层 × KV cache，每步 embed → decoder → lm_head → argmax）
/// 5. detokenize（跳过特殊 token 与语言 token，id-1 还原 sp piece）
///
/// 模型文件（由 ModelManager 管理）：
/// - NLLB_encoder.onnx
/// - NLLB_decoder.onnx
/// - NLLB_cache_initializer.onnx
/// - NLLB_embed_and_lm_head.onnx
/// - sentencepiece_bpe.model
final class NLLBTranslator {
    enum TranslationError: LocalizedError {
        case notReady(String)
        case invalidOutput(String)
        case generationFailed(String)

        var errorDescription: String? {
            switch self {
            case .notReady(let detail):
                return "NLLB 引擎未就绪：\(detail)"
            case .invalidOutput(let detail):
                return "模型输出异常：\(detail)"
            case .generationFailed(let detail):
                return "生成失败：\(detail)"
            }
        }
    }

    /// NLLB-200 的语言代码，顺序对应 RTranslator 的 Tokenizer.languagesNLLB，
    /// 语言 token id = 256000 + index + 1。
    static let nllbLanguageCodes: [String] = [
        "ace_Arab", "ace_Latn", "acm_Arab", "acq_Arab", "aeb_Arab",
        "afr_Latn", "ajp_Arab", "aka_Latn", "amh_Ethi", "apc_Arab",
        "arb_Arab", "ars_Arab", "ary_Arab", "arz_Arab", "asm_Beng",
        "ast_Latn", "awa_Deva", "ayr_Latn", "azb_Arab", "azj_Latn",
        "bak_Cyrl", "bam_Latn", "ban_Latn", "bel_Cyrl", "bem_Latn",
        "ben_Beng", "bho_Deva", "bjn_Arab", "bjn_Latn", "bod_Tibt",
        "bos_Latn", "bug_Latn", "bul_Cyrl", "cat_Latn", "ceb_Latn",
        "ces_Latn", "cjk_Latn", "ckb_Arab", "crh_Latn", "cym_Latn",
        "dan_Latn", "deu_Latn", "dik_Latn", "dyu_Latn", "dzo_Tibt",
        "ell_Grek", "eng_Latn", "epo_Latn", "est_Latn", "eus_Latn",
        "ewe_Latn", "fao_Latn", "pes_Arab", "fij_Latn", "fin_Latn",
        "fon_Latn", "fra_Latn", "fur_Latn", "fuv_Latn", "gla_Latn",
        "gle_Latn", "glg_Latn", "grn_Latn", "guj_Gujr", "hat_Latn",
        "hau_Latn", "heb_Hebr", "hin_Deva", "hne_Deva", "hrv_Latn",
        "hun_Latn", "hye_Armn", "ibo_Latn", "ilo_Latn", "ind_Latn",
        "isl_Latn", "ita_Latn", "jav_Latn", "jpn_Jpan", "kab_Latn",
        "kac_Latn", "kam_Latn", "kan_Knda", "kas_Arab", "kas_Deva",
        "kat_Geor", "knc_Arab", "knc_Latn", "kaz_Cyrl", "kbp_Latn",
        "kea_Latn", "khm_Khmr", "kik_Latn", "kin_Latn", "kir_Cyrl",
        "kmb_Latn", "kon_Latn", "kor_Hang", "kmr_Latn", "lao_Laoo",
        "lvs_Latn", "lij_Latn", "lim_Latn", "lin_Latn", "lit_Latn",
        "lmo_Latn", "ltg_Latn", "ltz_Latn", "lua_Latn", "lug_Latn",
        "luo_Latn", "lus_Latn", "mag_Deva", "mai_Deva", "mal_Mlym",
        "mar_Deva", "min_Latn", "mkd_Cyrl", "plt_Latn", "mlt_Latn",
        "mni_Beng", "khk_Cyrl", "mos_Latn", "mri_Latn", "zsm_Latn",
        "mya_Mymr", "nld_Latn", "nno_Latn", "nob_Latn", "npi_Deva",
        "nso_Latn", "nus_Latn", "nya_Latn", "oci_Latn", "gaz_Latn",
        "ory_Orya", "pag_Latn", "pan_Guru", "pap_Latn", "pol_Latn",
        "por_Latn", "prs_Arab", "pbt_Arab", "quy_Latn", "ron_Latn",
        "run_Latn", "rus_Cyrl", "sag_Latn", "san_Deva", "sat_Beng",
        "scn_Latn", "shn_Mymr", "sin_Sinh", "slk_Latn", "slv_Latn",
        "smo_Latn", "sna_Latn", "snd_Arab", "som_Latn", "sot_Latn",
        "spa_Latn", "als_Latn", "srd_Latn", "srp_Cyrl", "ssw_Latn",
        "sun_Latn", "swe_Latn", "swh_Latn", "szl_Latn", "tam_Taml",
        "tat_Cyrl", "tel_Telu", "tgk_Cyrl", "tgl_Latn", "tha_Thai",
        "tir_Ethi", "taq_Latn", "taq_Tfng", "tpi_Latn", "tsn_Latn",
        "tso_Latn", "tuk_Latn", "tum_Latn", "tur_Latn", "twi_Latn",
        "tzm_Tfng", "uig_Arab", "ukr_Cyrl", "umb_Latn", "urd_Arab",
        "uzn_Latn", "vec_Latn", "vie_Latn", "war_Latn", "wol_Latn",
        "xho_Latn", "ydd_Hebr", "yor_Latn", "yue_Hant", "zho_Hans",
        "zho_Hant", "zul_Latn",
    ]

    private static let dictionaryLength = 256_000
    private static let nLayers = 12
    private static let numHeads = 16
    private static let headDim = 64

    private var environment: ORTEnvironment?
    private var encoderSession: ORTSession?
    private var decoderSession: ORTSession?
    private var cacheInitSession: ORTSession?
    private var embedAndLmHeadSession: ORTSession?
    private var tokenizer: SentencePieceTokenizer?

    private let modelDirectory: URL
    private init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    static let shared: NLLBTranslator = {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return NLLBTranslator(
            modelDirectory: documents.appendingPathComponent("RTranslatorModels", isDirectory: true)
        )
    }()

    /// 载入四个 ONNX session 与词表。线程安全：重复调用只会初始化一次。
    func prepare() throws {
        guard environment == nil else { return }

        let encoder = modelDirectory.appendingPathComponent("NLLB_encoder.onnx")
        let decoder = modelDirectory.appendingPathComponent("NLLB_decoder.onnx")
        let cacheInit = modelDirectory.appendingPathComponent("NLLB_cache_initializer.onnx")
        let embedHead = modelDirectory.appendingPathComponent("NLLB_embed_and_lm_head.onnx")
        let vocab = modelDirectory.appendingPathComponent("sentencepiece_bpe.model")

        let required = [encoder, decoder, cacheInit, embedHead, vocab]
        let missing = required.filter { !FileManager.default.fileExists(atPath: $0.path) }
        if !missing.isEmpty {
            throw TranslationError.notReady("缺少模型文件：\(missing.map(\.lastPathComponent).joined(separator: ", "))")
        }

        let env = try ORTEnvironment()
        environment = env
        do {
            encoderSession = try env.makeSession(modelPath: encoder.path)
            decoderSession = try env.makeSession(modelPath: decoder.path)
            cacheInitSession = try env.makeSession(modelPath: cacheInit.path)
            embedAndLmHeadSession = try env.makeSession(modelPath: embedHead.path)
            tokenizer = try SentencePieceTokenizer(modelURL: vocab)
        } catch {
            reset()
            throw error
        }
    }

    private func reset() {
        encoderSession = nil
        decoderSession = nil
        cacheInitSession = nil
        embedAndLmHeadSession = nil
        tokenizer = nil
        environment = nil
    }

    func isReady() -> Bool {
        environment != nil && tokenizer != nil
    }

    /// 执行完整翻译。可在任意线程调用，ORT 调用都是同步的。
    func translate(_ text: String, from source: Language, to target: Language) throws -> String {
        try prepare()
        guard let env = environment,
              let tokenizer,
              let encoderSession,
              let decoderSession,
              let cacheInitSession,
              let embedAndLmHeadSession else {
            throw TranslationError.notReady("推理组件未初始化")
        }

        let sourceCode = Self.nllbCode(for: source)
        let targetCode = Self.nllbCode(for: target)
        guard let sourceLanguageID = Self.languageID(for: sourceCode),
              let targetLanguageID = Self.languageID(for: targetCode) else {
            throw TranslationError.notReady("语言不在 NLLB 支持列表内")
        }

        // ---- 1. 分词与 NLLB id 映射 ----
        let inputIDs = tokenize(text, sourceLanguageID: sourceLanguageID, tokenizer: tokenizer)
        let attentionMask = [Int64](repeating: 1, count: inputIDs.count)
        let idsShape: [Int64] = [1, Int64(inputIDs.count)]

        let inputIDsTensor = try env.createInt64Tensor(inputIDs.map(Int64.init), shape: idsShape)
        let attentionMaskTensor = try env.createInt64Tensor(attentionMask, shape: idsShape)

        // ---- 2. Encoder ----
        let encoderOutputs = try encoderSession.run(
            inputs: [
                (name: "input_ids", value: inputIDsTensor),
                (name: "attention_mask", value: attentionMaskTensor)
            ],
            outputNames: ["last_hidden_state"]
        )
        guard let encoderHidden = encoderOutputs["last_hidden_state"] else {
            throw TranslationError.invalidOutput("encoder 未返回 last_hidden_state")
        }

        // ---- 3. Cache initializer ----
        let encoderCache = try cacheInitSession.run(
            inputs: [(name: "encoder_hidden_states", value: encoderHidden)],
            outputNames: (0..<Self.nLayers).flatMap { [
                "present.\($0).encoder.key",
                "present.\($0).encoder.value"
            ] }
        )

        // ---- 4. Decoder 自回归循环 ----
        var generated: [Int] = []
        var currentToken: Int64 = 2 // NLLB 的 BOS 起始 token
        var decoderKeyCache: [String: ORTValue] = [:]
        var maxSteps = max(8, min(256, inputIDs.count * 5))
        let eos = tokenizer.pieceID("</s>") ?? 2

        for step in 0..<maxSteps {
            let tokenShape: [Int64] = [1, 1]
            let currentTokenTensor = try env.createInt64Tensor([currentToken], shape: tokenShape)
            let emptyPreLogits = try env.createZeroFloatTensor(shape: [1, 1, 1024])
            let useEmbed = try env.createBoolTensor(false)

            let embedOutputs = try embedAndLmHeadSession.run(
                inputs: [
                    (name: "input_ids", value: currentTokenTensor),
                    (name: "pre_logits", value: emptyPreLogits),
                    (name: "use_lm_head", value: useEmbed)
                ],
                outputNames: ["embed_matrix"]
            )
            guard let embedMatrix = embedOutputs["embed_matrix"] else {
                throw TranslationError.invalidOutput("embed 未返回 embed_matrix")
            }

            var decoderInputs: [(name: String, value: ORTValue)] = [
                (name: "input_ids", value: currentTokenTensor),
                (name: "encoder_attention_mask", value: attentionMaskTensor),
                (name: "embed_matrix", value: embedMatrix)
            ]

            for layer in 0..<Self.nLayers {
                let keyName = "past_key_values.\(layer).decoder.key"
                let valueName = "past_key_values.\(layer).decoder.value"
                let presentKeyName = "present.\(layer).decoder.key"
                let presentValueName = "present.\(layer).decoder.value"

                if step == 0 {
                    let empty = try env.createZeroFloatTensor(shape: [1, Int64(Self.numHeads), 0, Int64(Self.headDim)])
                    decoderInputs.append((name: keyName, value: empty))
                    decoderInputs.append((name: valueName, value: empty))
                } else {
                    guard let pastKey = decoderKeyCache[presentKeyName],
                          let pastValue = decoderKeyCache[presentValueName] else {
                        throw TranslationError.invalidOutput("缺少第 \(step) 步 decoder KV cache")
                    }
                    decoderInputs.append((name: keyName, value: pastKey))
                    decoderInputs.append((name: valueName, value: pastValue))
                }

                guard let encoderKey = encoderCache["present.\(layer).encoder.key"],
                      let encoderValue = encoderCache["present.\(layer).encoder.value"] else {
                    throw TranslationError.invalidOutput("缺少 encoder KV cache")
                }
                decoderInputs.append((name: "past_key_values.\(layer).encoder.key", value: encoderKey))
                decoderInputs.append((name: "past_key_values.\(layer).encoder.value", value: encoderValue))
            }

            let decoderOutputs = try decoderSession.run(
                inputs: decoderInputs,
                outputNames: (0..<Self.nLayers).flatMap { [
                    "present.\($0).decoder.key",
                    "present.\($0).decoder.value"
                ] } + ["pre_logits"]
            )
            guard let preLogits = decoderOutputs["pre_logits"] else {
                throw TranslationError.invalidOutput("decoder 未返回 pre_logits")
            }

            for layer in 0..<Self.nLayers {
                decoderKeyCache["present.\(layer).decoder.key"] = decoderOutputs["present.\(layer).decoder.key"]
                decoderKeyCache["present.\(layer).decoder.value"] = decoderOutputs["present.\(layer).decoder.value"]
            }

            // ---- lm_head ----
            let emptyInputIDs = try env.createZeroInt64Tensor(shape: [1, 2])
            let useLmHead = try env.createBoolTensor(true)
            let lmOutputs = try embedAndLmHeadSession.run(
                inputs: [
                    (name: "input_ids", value: emptyInputIDs),
                    (name: "pre_logits", value: preLogits),
                    (name: "use_lm_head", value: useLmHead)
                ],
                outputNames: ["logits"]
            )
            guard let logits = lmOutputs["logits"] else {
                throw TranslationError.invalidOutput("lm_head 未返回 logits")
            }
            let values = try logits.floatValues()
            guard let nextToken = values.indices.max(by: { values[$0] < values[$1] }) else {
                throw TranslationError.invalidOutput("logits 为空")
            }

            generated.append(nextToken)
            if nextToken == eos { break }

            // 第一步之后用目标语言 token，随后用上一步生成的 token
            currentToken = step == 0 ? Int64(targetLanguageID) : Int64(nextToken)
        }

        // ---- 5. Detokenize ----
        return detokenize(generated, tokenizer: tokenizer)
    }

    // MARK: - Tokenizer helpers

    private func tokenize(_ text: String, sourceLanguageID: Int, tokenizer: SentencePieceTokenizer) -> [Int] {
        let spIDs = tokenizer.encode(text)
        var ids = spIDs.map { spID -> Int in
            var mapped = spID + 1
            switch mapped {
            case 1: mapped = 3
            case 2: mapped = 0
            case 3: mapped = 2
            default: break
            }
            return mapped
        }
        // NLLB: 源语言 token 在开头，EOS 在结尾
        let eos = tokenizer.pieceID("</s>") ?? 2
        return [sourceLanguageID] + ids + [eos]
    }

    private func detokenize(_ ids: [Int], tokenizer: SentencePieceTokenizer) -> String {
        var pieces: [String] = []
        for id in ids where id > 3 && id < Self.dictionaryLength {
            if let piece = tokenizer.pieceText(id - 1) {
                pieces.append(piece)
            }
        }
        var output = pieces.joined()
        if output.hasPrefix("\u{2581}") { output.removeFirst() }
        return output.replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func nllbCode(for language: Language) -> String {
        switch language {
        case .chineseSimplified: return "zho_Hans"
        case .english: return "eng_Latn"
        case .japanese: return "jpn_Jpan"
        case .korean: return "kor_Hang"
        case .french: return "fra_Latn"
        case .german: return "deu_Latn"
        case .spanish: return "spa_Latn"
        case .russian: return "rus_Cyrl"
        case .italian: return "ita_Latn"
        case .portuguese: return "por_Latn"
        case .arabic: return "arb_Arab"
        case .thai: return "tha_Thai"
        case .vietnamese: return "vie_Latn"
        case .indonesian: return "ind_Latn"
        case .hindi: return "hin_Deva"
        case .turkish: return "tur_Latn"
        }
    }

    static func languageID(for code: String) -> Int? {
        guard let index = nllbLanguageCodes.firstIndex(of: code) else { return nil }
        return dictionaryLength + index + 1
    }
}
