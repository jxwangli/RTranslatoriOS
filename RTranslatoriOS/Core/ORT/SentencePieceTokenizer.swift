import Foundation

/// 纯 Swift 的 SentencePiece BPE 分词器。
///
/// RTranslator 的词表是 `sentencepiece_bpe.model`（NLLB-200 的 256k BPE 词表），
/// 本质是 protobuf 序列化的 ModelProto。这里实现最小的 protobuf wire reader，
/// 只读取 pieces / trainer_spec / normalizer_spec，然后用标准 BPE 算法编码，
/// 这样 iOS 侧无需交叉编译 sentencepiece C++ 库。
final class SentencePieceTokenizer {
    enum TokenizerError: LocalizedError {
        case unreadableModel(String)
        case emptyVocabulary

        var errorDescription: String? {
            switch self {
            case .unreadableModel(let path):
                return "无法解析 SentencePiece 词表：\(path)"
            case .emptyVocabulary:
                return "SentencePiece 词表为空。"
            }
        }
    }

    private struct Piece {
        let text: String
        let score: Float
        let isControl: Bool
    }

    /// piece 字符串 -> sp id
    private var pieceToID: [String: Int] = [:]
    /// sp id -> piece 字符串
    private var idToPiece: [Int: String] = [:]
    private var pieceScores: [String: Float] = [:]
    private var controlPieces: Set<String> = []

    private var addDummyPrefix = true
    private var escapeWhitespaces = true
    private var removeExtraWhitespaces = true

    private static let whitespaceMarker = "\u{2581}" // ▁

    init(modelURL: URL) throws {
        let data: Data
        do {
            data = try Data(contentsOf: modelURL)
        } catch {
            throw TokenizerError.unreadableModel(modelURL.path)
        }
        try parse(Array(data))
        if pieceToID.isEmpty { throw TokenizerError.emptyVocabulary }
    }

    /// 返回 SentencePiece 原生的 id 序列（尚未做 NLLB 的 +1 / 特殊映射）。
    func encode(_ text: String) -> [Int] {
        let normalized = normalize(text)
        var pieces = initialPieces(from: normalized)
        mergePieces(&pieces)
        return pieces.compactMap { pieceToID[$0] ?? pieceToID["<unk>"] }
    }

    /// 把 SentencePiece id 序列还原为文本。
    func decode(_ ids: [Int]) -> String {
        var pieces: [String] = []
        for id in ids {
            if let piece = idToPiece[id], !controlPieces.contains(piece) {
                pieces.append(piece)
            }
        }
        var output = pieces.joined()
        if output.hasPrefix(Self.whitespaceMarker) {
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

    // MARK: - Normalization

    private func normalize(_ text: String) -> String {
        var value = text.precomposedStringWithCompatibilityMapping
        if removeExtraWhitespaces {
            let words = value.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            value = words.joined(separator: " ")
        }
        if escapeWhitespaces {
            value = value.replacingOccurrences(of: " ", with: Self.whitespaceMarker)
        }
        if addDummyPrefix && !value.hasPrefix(Self.whitespaceMarker) {
            value = Self.whitespaceMarker + value
        }
        return value
    }

    /// 初始切分：优先用 vocab 中最长的 piece 匹配，剩余字符单独成片。
    private func initialPieces(from text: String) -> [String] {
        let characters = Array(text)
        var result: [String] = []
        var index = 0
        let maxPieceLength = 24 // 上层循环会限制，避免长串匹配退化

        while index < characters.count {
            var matched: String?
            let limit = min(maxPieceLength, characters.count - index)
            if limit > 1 {
                var candidate = ""
                for offset in 0..<limit {
                    candidate.append(characters[index + offset])
                    if pieceToID[candidate] != nil {
                        matched = candidate
                    }
                }
            }
            if let match = matched {
                result.append(match)
                index += Array(match).count
            } else {
                result.append(String(characters[index]))
                index += 1
            }
        }
        return result
    }

    /// 标准 BPE：反复合并相邻 pair 中得分最高且词表存在的组合。
    private func mergePieces(_ pieces: inout [String]) {
        while pieces.count > 1 {
            var bestScore: Float = -Float.greatestFiniteMagnitude
            var bestIndex = -1
            var bestMerge: String?

            for index in 0..<(pieces.count - 1) {
                let merged = pieces[index] + pieces[index + 1]
                guard let score = pieceScores[merged], !controlPieces.contains(merged) else { continue }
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

    // MARK: - Minimal protobuf wire reader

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
            let length = Int(length64)
            guard length >= 0, offset + length <= bytes.count else { return nil }
            let slice = Array(bytes[offset..<(offset + length)])
            offset += length
            return slice
        }

        mutating func readFixed32() -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            let value = UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
            offset += 4
            return value
        }

        mutating func skip(wire: Int) {
            switch wire {
            case 0:
                _ = readVarint()
            case 1:
                offset += 8
            case 2:
                _ = readBytes()
            case 5:
                offset += 4
            default:
                break
            }
        }
    }

    private func parse(_ bytes: [UInt8]) throws {
        var reader = WireReader(bytes: bytes)
        while let (field, wire) = reader.nextTag() {
            switch (field, wire) {
            case (1, 2):
                guard let sub = reader.readBytes() else { continue }
                parseTrainerSpec(sub)
            case (2, 2):
                guard let sub = reader.readBytes() else { continue }
                parseNormalizerSpec(sub)
            case (4, 2):
                guard let sub = reader.readBytes() else { continue }
                parsePiece(sub)
            default:
                reader.skip(wire: wire)
            }
        }
    }

    private func parseTrainerSpec(_ bytes: [UInt8]) {
        var reader = WireReader(bytes: bytes)
        while let (field, wire) = reader.nextTag() {
            switch (field, wire) {
            case (17, 0):
                addDummyPrefix = (reader.readVarint() ?? 1) != 0
            case (18, 0):
                removeExtraWhitespaces = (reader.readVarint() ?? 1) != 0
            case (19, 0):
                escapeWhitespaces = (reader.readVarint() ?? 1) != 0
            default:
                reader.skip(wire: wire)
            }
        }
    }

    private func parseNormalizerSpec(_ bytes: [UInt8]) {
        var reader = WireReader(bytes: bytes)
        while let (field, wire) = reader.nextTag() {
            switch (field, wire) {
            case (4, 0):
                addDummyPrefix = (reader.readVarint() ?? 1) != 0
            case (5, 0):
                removeExtraWhitespaces = (reader.readVarint() ?? 1) != 0
            case (6, 0):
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
        var isControl = false

        while let (field, wire) = reader.nextTag() {
            switch (field, wire) {
            case (1, 2):
                guard let raw = reader.readBytes() else { continue }
                text = String(bytes: raw, encoding: .utf8)
            case (2, 5):
                guard let bits = reader.readFixed32() else { continue }
                score = Float(bitPattern: bits)
            case (3, 0):
                // SentenceType: 1=NORMAL, 2=UNKNOWN, 3=CONTROL, 4=USER_DEFINED
                isControl = (reader.readVarint() ?? 1) == 3
            default:
                reader.skip(wire: wire)
            }
        }

        guard let piece = text else { return }
        let id = pieceToID.count
        pieceToID[piece] = id
        idToPiece[id] = piece
        pieceScores[piece] = score
        if isControl { controlPieces.insert(piece) }
    }
}
