import Foundation

/// `vocab.json` —— Marian / opus-mt 的 ONNX 模型真正使用的 id 空间。
///
/// opus-mt 的模型目录里有**两套**词表，很容易被当成一套：
///
/// | 文件 | 内容 |
/// | --- | --- |
/// | `source.spm` / `target.spm` | 源端、目标端各一个 SentencePiece 模型（如各 32 000 个 piece）|
/// | `vocab.json` | 两端合并后的联合词表（如 65 001 条，另含 `>>cmn_Hans<<` 等语种标记）|
///
/// optimum 导出的 `encoder_model.onnx` / `decoder_model.onnx` 里，embedding 与
/// lm_head 的行号对应的是**联合词表**；而 SentencePiece 输出的 id 是**各自模型
/// 内部的顺序**。两者顺序并不一致：
///
/// - `</s>` 在 spm 里是 2，在联合词表里是 0
/// - `source.spm` 第 3 项是 `▁the`，联合词表里 `▁the` 也是 3（纯属巧合）
/// - spm 第 4 项是 `,`，联合词表第 4 项是 `▁of`
///
/// 直接把 spm id 喂进模型，等于让每个词都指向另一个 token，表现为「整句翻错、
/// 中文变乱码、同一个词复读到撞上句长上限」。所以编码与解码两端都要按 piece
/// 字符串做一次换算。
final class MarianVocabulary {
    enum VocabularyError: LocalizedError {
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let name):
                return "无法解析联合词表 \(name)（应为 piece → id 的 JSON 对象）。"
            }
        }
    }

    private let pieceToID: [String: Int]
    private let idToPiece: [Int: String]

    /// 联合词表大小，应与模型 `config.json` 的 `vocab_size` 一致。
    let size: Int

    /// 未知词 id（联合词表里通常是 1）。
    let unkID: Int

    /// 解码时直接丢弃的特殊 piece。
    private static let skippedPieces: Set<String> = ["</s>", "<s>", "<pad>", "<unk>"]
    private static let whitespaceMarker = "\u{2581}"

    init(url: URL) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw VocabularyError.unreadable(url.lastPathComponent)
        }

        let object = try? JSONSerialization.jsonObject(with: data)
        guard let raw = object as? [String: Any], !raw.isEmpty else {
            throw VocabularyError.unreadable(url.lastPathComponent)
        }

        var forward: [String: Int] = [:]
        var reverse: [Int: String] = [:]
        forward.reserveCapacity(raw.count)
        reverse.reserveCapacity(raw.count)
        for (piece, value) in raw {
            guard let id = (value as? NSNumber)?.intValue else { continue }
            forward[piece] = id
            reverse[id] = piece
        }
        guard !forward.isEmpty else {
            throw VocabularyError.unreadable(url.lastPathComponent)
        }

        pieceToID = forward
        idToPiece = reverse
        size = forward.count
        unkID = forward["<unk>"] ?? 1
    }

    func id(forPiece piece: String) -> Int? {
        pieceToID[piece]
    }

    func piece(forID id: Int) -> String? {
        idToPiece[id]
    }

    /// 把整份 spm 词表预先换算成「spm id → 联合词表 id」查找表。
    ///
    /// 只在加载语言对时算一次（约 3.2 万项），之后每句编码只是数组下标访问，
    /// 不必逐词查字典。
    func buildIDMap(for tokenizer: SentencePieceTokenizer) -> [Int] {
        var map = [Int](repeating: unkID, count: tokenizer.vocabularySize)
        for id in 0..<tokenizer.vocabularySize {
            guard let piece = tokenizer.pieceText(id) else { continue }
            map[id] = pieceToID[piece] ?? unkID
        }
        return map
    }

    /// 把联合词表 id 还原成文本。
    ///
    /// 不能复用目标端 `target.spm` 的 `decode`：那份词表认的是 spm id，
    /// 而解码器吐出的是联合词表 id，混用会拼出完全不相干的字。
    func decode(_ ids: [Int]) -> String {
        var output = ""
        var pendingBytes: [UInt8] = []

        func flushBytes() {
            guard !pendingBytes.isEmpty else { return }
            output += String(decoding: pendingBytes, as: UTF8.self)
            pendingBytes.removeAll(keepingCapacity: true)
        }

        for id in ids {
            guard let piece = idToPiece[id] else { continue }
            if Self.skippedPieces.contains(piece) { continue }
            if let byte = Self.byteValue(of: piece) {
                pendingBytes.append(byte)
                continue
            }
            flushBytes()
            output += piece
        }
        flushBytes()

        if output.hasPrefix(Self.whitespaceMarker) {
            output.removeFirst()
        }
        return output.replacingOccurrences(of: Self.whitespaceMarker, with: " ")
    }

    /// `<0xNN>` 形式的 byte-fallback piece。
    private static func byteValue(of piece: String) -> UInt8? {
        guard piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">") else { return nil }
        return UInt8(piece.dropFirst(3).dropLast(), radix: 16)
    }
}
