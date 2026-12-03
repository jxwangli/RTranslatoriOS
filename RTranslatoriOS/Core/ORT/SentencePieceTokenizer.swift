import Foundation

/// 纯 Swift 的 SentencePiece 分词器，同时支持 BPE 与 unigram 两种模型。
///
/// 直接解析 `sentencepiece_model.proto` 序列化的 `.model` 文件，因此 iOS 侧
/// 无需交叉编译 sentencepiece C++ 库。字段编号严格对应官方 proto：
///
/// ```
/// ModelProto:        pieces = 1, trainer_spec = 2, normalizer_spec = 3
/// SentencePiece:     piece = 1, score = 2, type = 3
/// TrainerSpec:       model_type = 3, unk/bos/eos/pad_id = 40/41/42/43
/// NormalizerSpec:    add_dummy_prefix = 3, remove_extra_whitespaces = 4,
///                    escape_whitespaces = 5
/// ```
///
/// 两种算法对应两类模型：
/// - **BPE**：RTranslator v2 的 `sentencepiece_bpe.model`（NLLB-200，256k 词表）
/// - **unigram**：opus-mt / Marian 的 `source.spm`、`target.spm`
final class SentencePieceTokenizer {
    enum ModelType: Int {
        case unigram = 1
        case bpe = 2
        case word = 3
        case char = 4
    }

    enum TokenizerError: LocalizedError {
        case unreadableModel(String)
        case emptyVocabulary

        var errorDescription: String? {
            switch self {
            case .unreadableModel(let path):
                return "无法解析 SentencePiece 词表：\(path)"
            case .emptyVocabulary:
                return "SentencePiece 词表为空或格式无法识别。"
            }
        }
    }

    /// SentencePiece 的 piece 类型。
    private enum PieceType: Int {
        case normal = 1
        case unknown = 2
        case control = 3
        case userDefined = 4
        case unused = 5
        case byte = 6
    }

    private static let whitespaceMarker = "\u{2581}" // ▁

    // MARK: - 词表

    private var pieceToID: [String: Int] = [:]
    private var idToPiece: [Int: String] = [:]
    private var pieceScores: [String: Float] = [:]
    private var pieceTypes: [Int: PieceType] = [:]

    /// 初始化后计算一次，避免每轮编码重复扫描词表。
    private var maxPieceLength = 16
    private var unigramFloorScore: Float = -20

    // MARK: - 模型元信息

    private(set) var modelType: ModelType = .unigram
    private(set) var unkID = 0
    private(set) var bosID = 1
    private(set) var eosID = 2
    private(set) var padID = -1
    private(set) var unkPiece = "<unk>"
    private(set) var bosPiece = "<s>"
    private(set) var eosPiece = "</s>"
    private(set) var padPiece = "<pad>"

    private var addDummyPrefix = true
    private var escapeWhitespaces = true
    private var removeExtraWhitespaces = true
    private var treatWhitespaceAsSuffix = false

    var vocabularySize: Int { pieceToID.count }

    // MARK: - 生命周期

    init(modelURL: URL) throws {
        DebugTrace.note("SPM open \(modelURL.lastPathComponent)")
        let data: Data
        do {
            data = try Data(contentsOf: modelURL)
        } catch {
            throw TokenizerError.unreadableModel(modelURL.path)
        }
        DebugTrace.note("SPM read \(modelURL.lastPathComponent) \(data.count) bytes")
        parse(Array(data))
        DebugTrace.note("SPM parsed pieces=\(pieceToID.count) type=\(modelType.rawValue)")
        guard !pieceToID.isEmpty else { throw TokenizerError.emptyVocabulary }
        finalizeVocabulary()
        DebugTrace.note("SPM ready \(modelURL.lastPathComponent) size=\(pieceToID.count) unk=\(unkID) bos=\(bosID) eos=\(eosID)")
    }

    private func finalizeVocabulary() {
        // 词表里最长的 piece 决定匹配窗口上界（单位：Character）。
        var longest = 1
        for piece in pieceToID.keys {
            let length = piece.count
            if length > longest { longest = length }
        }
        maxPieceLength = min(max(longest, 1), 64)

        // unigram 的未知词惩罚：最低分再减 10，与 sentencepiece 保持一致。
        if let lowest = pieceScores.values.min() {
            unigramFloorScore = lowest - 10
        }

        // 用 trainer_spec 里给出的特殊 id 校准（缺省值即 proto default）。
        unkID = resolveID(unkPiece, fallback: unkID)
        bosID = resolveID(bosPiece, fallback: bosID)
        eosID = resolveID(eosPiece, fallback: eosID)
        padID = resolveID(padPiece, fallback: padID)
    }

    private func resolveID(_ piece: String, fallback: Int) -> Int {
        pieceToID[piece] ?? fallback
    }

    // MARK: - 编码

    /// 编码为 SentencePiece 原生 id（未做任何模型侧偏移）。
    func encode(_ text: String) -> [Int] {
        let normalized = normalize(text)
        switch modelType {
        case .bpe:
            var pieces = initialPieces(from: normalized)
            mergeBPE(&pieces)
            return pieces.map { pieceToID[$0] ?? unkID }
        case .unigram:
            return encodeUnigram(normalized)
        case .char:
            return Array(normalized).map { pieceToID[String($0)] ?? unkID }
        case .word:
            return normalized
                .split(separator: Self.whitespaceMarker, omittingEmptySubsequences: true)
                .map { pieceToID[Self.whitespaceMarker + String($0)] ?? pieceToID[String($0)] ?? unkID }
        }
    }

    /// 解码回文本，处理 ▁ 还原与 byte_fallback 的 `<0xNN>` 片段。
    func decode(_ ids: [Int]) -> String {
        var fragments: [String] = []
        var pendingBytes: [UInt8] = []

        func flushBytes() {
            guard !pendingBytes.isEmpty else { return }
            fragments.append(String(decoding: pendingBytes, as: UTF8.self))
            pendingBytes.removeAll(keepingCapacity: true)
        }

        for id in ids {
            guard let piece = idToPiece[id] else { continue }
            let type = pieceTypes[id] ?? .normal
            switch type {
            case .control, .unused, .unknown:
                continue
            case .byte:
                if let byte = Self.byteValue(of: piece) {
                    pendingBytes.append(byte)
                } else {
                    flushBytes()
                    fragments.append(piece)
                }
            case .normal, .userDefined:
                flushBytes()
                fragments.append(piece)
            }
        }
        flushBytes()

        var output = fragments.joined()
        if treatWhitespaceAsSuffix {
            if output.hasSuffix(Self.whitespaceMarker) { output.removeLast() }
        } else if output.hasPrefix(Self.whitespaceMarker) {
            output.removeFirst()
        }
        return output.replacingOccurrences(of: Self.whitespaceMarker, with: " ")
    }

    func pieceID(_ piece: String) -> Int? {
        pieceToID[piece]
    }

    func pieceText(_ id: Int) -> String? {
        idToPiece[id]
    }

    /// 该 id 是否为需要过滤的特殊符号（控制符 / 未使用 / 未知）。
    func isSpecial(id: Int) -> Bool {
        switch pieceTypes[id] ?? .normal {
        case .control, .unused, .unknown: return true
        default: return false
        }
    }

    private static func byteValue(of piece: String) -> UInt8? {
        guard piece.count == 6,
              piece.hasPrefix("<0x"),
              piece.hasSuffix(">") else { return nil }
        let hex = piece.dropFirst(3).dropLast()
        return UInt8(hex, radix: 16)
    }

    // MARK: - 归一化

    private func normalize(_ text: String) -> String {
        var value = text.precomposedStringWithCompatibilityMapping
        if removeExtraWhitespaces {
            let words = value.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            value = words.joined(separator: " ")
        }
        if escapeWhitespaces {
            value = value.replacingOccurrences(of: " ", with: Self.whitespaceMarker)
        }
        guard addDummyPrefix else { return value }
        if treatWhitespaceAsSuffix {
            if !value.hasSuffix(Self.whitespaceMarker) { value += Self.whitespaceMarker }
        } else if !value.hasPrefix(Self.whitespaceMarker) {
            value = Self.whitespaceMarker + value
        }
        return value
    }

    // MARK: - BPE

    /// 初始切分：优先匹配词表中最长的 piece，其余字符单独成片。
    private func initialPieces(from text: String) -> [String] {
        let characters = Array(text)
        var result: [String] = []
        var index = 0

        while index < characters.count {
            var matched: String?
            let limit = min(maxPieceLength, characters.count - index)
            if limit > 1 {
                var candidate = ""
                for offset in 0..<limit {
                    candidate.append(characters[index + offset])
                    if pieceToID[candidate] != nil { matched = candidate }
                }
            }
            if let match = matched {
                result.append(match)
                index += match.count
            } else {
                result.append(String(characters[index]))
                index += 1
            }
        }
        return result
    }

    /// 标准 BPE：反复合并得分最高的相邻 pair，直到无可合并项。
    private func mergeBPE(_ pieces: inout [String]) {
        while pieces.count > 1 {
            var bestScore: Float = -Float.greatestFiniteMagnitude
            var bestIndex = -1
            var bestMerge: String?

            for index in 0..<(pieces.count - 1) {
                let merged = pieces[index] + pieces[index + 1]
                guard let score = pieceScores[merged],
                      !isSpecial(id: pieceToID[merged] ?? -1) else { continue }
                if score > bestScore {
                    bestScore = score
                    bestIndex = index
                    bestMerge = merged
                }
            }

            guard let merge = bestMerge, bestIndex >= 0 else { break }
            pieces[bestIndex] = merge
            pieces.remove(at: bestIndex + 1)
        }
    }

    // MARK: - Unigram (Viterbi)

    /// 在词表上做最大后验切分：最大化 sum(log p(piece))。
    ///
    /// 动态规划状态 `best[i]` 表示前 i 个字符的最优得分，转移时枚举以 i 结尾的
    /// 所有词表内 piece；没有匹配时退回单字符 `<unk>` 路径并施加惩罚分，
    /// 保证任何输入都能形成完整路径。
    private func encodeUnigram(_ text: String) -> [Int] {
        let characters = Array(text)
        let count = characters.count
        guard count > 0 else { return [] }

        let negativeInfinity = -Float.greatestFiniteMagnitude
        var best = [Float](repeating: negativeInfinity, count: count + 1)
        var backPointer = [Int](repeating: -1, count: count + 1)
        var backID = [Int](repeating: -1, count: count + 1)
        best[0] = 0

        for start in 0..<count where best[start] > negativeInfinity {
            let limit = min(maxPieceLength, count - start)
            var candidate = ""
            for length in 1...limit {
                candidate.append(characters[start + length - 1])
                let end = start + length
                guard let id = pieceToID[candidate], !isSpecial(id: id) else { continue }
                let score = best[start] + (pieceScores[candidate] ?? 0)
                if score > best[end] {
                    best[end] = score
                    backPointer[end] = start
                    backID[end] = id
                }
            }

            // 单字符兜底（仅在无词表 piece 能覆盖时采用，得分自然最低）
            let unknownScore = best[start] + unigramFloorScore
            if unknownScore > best[start + 1] {
                best[start + 1] = unknownScore
                backPointer[start + 1] = start
                backID[start + 1] = unkID
            }
        }

        guard best[count] > negativeInfinity else {
            return characters.map { _ in unkID }
        }

        var ids: [Int] = []
        var cursor = count
        while cursor > 0 {
            let previous = backPointer[cursor]
            guard previous >= 0 else { break }
            ids.append(backID[cursor])
            cursor = previous
        }
        return ids.reversed()
    }

    // MARK: - 最小 protobuf wire reader

    private struct WireReader {
        let bytes: [UInt8]
        var offset: Int = 0

        mutating func nextTag() -> (field: Int, wire: Int)? {
            guard let tag = readVarint(), tag > 0 else { return nil }
            return (Int(tag >> 3), Int(tag & 0x07))
        }

        mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while offset < bytes.count, shift < 64 {
                let byte = bytes[offset]
                offset += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }

        mutating func readBytes() -> [UInt8]? {
            guard let length64 = readVarint() else { return nil }
            // 数据一旦错位，这里可能读出一个天文数字。Swift 的 `Int(...)` 转换和
            // `offset + length` 都是溢出即崩，所以先按剩余字节数做上界检查。
            guard offset <= bytes.count,
                  length64 <= UInt64(bytes.count - offset) else {
                // 明显不合理：放弃后续解析，交给调用方判定词表为空
                offset = bytes.count
                return nil
            }
            let length = Int(length64)
            let slice = Array(bytes[offset..<(offset + length)])
            offset += length
            return slice
        }

        mutating func readFixed32() -> UInt32? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            let value = UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
            offset += 4
            return value
        }

        /// 跳过不需要的字段。offset 一律夹在 [0, bytes.count] 内，
        /// 避免越界后 `bytes.count - offset` 下溢。
        mutating func skip(wire: Int) {
            switch wire {
            case 0: _ = readVarint()
            case 1: offset = min(offset + 8, bytes.count)
            case 2: _ = readBytes()
            case 5: offset = min(offset + 4, bytes.count)
            default: break
            }
            if offset < 0 { offset = bytes.count }
        }
    }

    // MARK: - 解析

    private func parse(_ bytes: [UInt8]) {
        var reader = WireReader(bytes: bytes)
        // 每个字段至少占 2 个字节，迭代次数不可能超过字节数太多；
        // 加个上限，避免异常数据把解析器拖进死循环。
        let iterationLimit = max(bytes.count, 1) + 1_024
        var iterations = 0

        while let (field, wire) = reader.nextTag() {
            iterations += 1
            if iterations > iterationLimit { break }
            switch (field, wire) {
            case (1, 2):
                // repeated SentencePiece pieces = 1
                guard let sub = reader.readBytes() else { continue }
                parsePiece(sub)
            case (2, 2):
                // TrainerSpec trainer_spec = 2
                guard let sub = reader.readBytes() else { continue }
                parseTrainerSpec(sub)
            case (3, 2):
                // NormalizerSpec normalizer_spec = 3
                guard let sub = reader.readBytes() else { continue }
                parseNormalizerSpec(sub)
            default:
                reader.skip(wire: wire)
            }
        }
    }

    private func parseTrainerSpec(_ bytes: [UInt8]) {
        var reader = WireReader(bytes: bytes)
        while let (field, wire) = reader.nextTag() {
            switch (field, wire) {
            case (3, 0):
                if let value = Self.safeInt(reader.readVarint()),
                   let type = ModelType(rawValue: value) {
                    modelType = type
                }
            case (24, 0):
                treatWhitespaceAsSuffix = (reader.readVarint() ?? 0) != 0
            case (40, 0):
                if let value = Self.safeInt(reader.readVarint()) { unkID = value }
            case (41, 0):
                if let value = Self.safeInt(reader.readVarint()) { bosID = value }
            case (42, 0):
                if let value = Self.safeInt(reader.readVarint()) { eosID = value }
            case (43, 0):
                if let value = Self.safeInt(reader.readVarint()) { padID = value }
            case (45, 2):
                if let raw = reader.readBytes(), let text = String(bytes: raw, encoding: .utf8) {
                    unkPiece = text
                }
            case (46, 2):
                if let raw = reader.readBytes(), let text = String(bytes: raw, encoding: .utf8) {
                    bosPiece = text
                }
            case (47, 2):
                if let raw = reader.readBytes(), let text = String(bytes: raw, encoding: .utf8) {
                    eosPiece = text
                }
            case (48, 2):
                if let raw = reader.readBytes(), let text = String(bytes: raw, encoding: .utf8) {
                    padPiece = text
                }
            default:
                reader.skip(wire: wire)
            }
        }
    }

    /// varint 转 `Int`。超出 `Int` 范围时返回 nil —— `Int(UInt64)` 溢出会直接
    /// 触发运行时陷阱把进程干掉，解析外来二进制时不能省这一步。
    private static func safeInt(_ raw: UInt64?) -> Int? {
        guard let raw, raw <= UInt64(Int.max) else { return nil }
        return Int(raw)
    }

    private func parseNormalizerSpec(_ bytes: [UInt8]) {
        var reader = WireReader(bytes: bytes)
        while let (field, wire) = reader.nextTag() {
            switch (field, wire) {
            case (3, 0):
                addDummyPrefix = (reader.readVarint() ?? 1) != 0
            case (4, 0):
                removeExtraWhitespaces = (reader.readVarint() ?? 1) != 0
            case (5, 0):
                escapeWhitespaces = (reader.readVarint() ?? 1) != 0
            default:
                reader.skip(wire: wire)
            }
        }
    }

    private func parsePiece(_ bytes: [UInt8]) {
        var reader = WireReader(bytes: bytes)
        var text: String?
        var score: Float = 0
        var type: PieceType = .normal

        while let (field, wire) = reader.nextTag() {
            switch (field, wire) {
            case (1, 2):
                guard let raw = reader.readBytes() else { continue }
                text = String(bytes: raw, encoding: .utf8)
            case (2, 5):
                guard let bits = reader.readFixed32() else { continue }
                score = Float(bitPattern: bits)
            case (3, 0):
                if let value = Self.safeInt(reader.readVarint()),
                   let kind = PieceType(rawValue: value) {
                    type = kind
                }
            default:
                reader.skip(wire: wire)
            }
        }

        guard let piece = text, !piece.isEmpty else { return }
        let id = pieceToID.count
        pieceToID[piece] = id
        idToPiece[id] = piece
        pieceScores[piece] = score
        pieceTypes[id] = type
    }
}
