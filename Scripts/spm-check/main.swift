import Foundation

// 独立的 SentencePiece 校验程序：把 App 里的分词器原样编译到 macOS 上跑，
// 用于在 CI 里复现「加载 spm 就崩」的问题（模拟器不产生崩溃报告）。
//
// 用法: spm-check <source.spm> [文本...]

let arguments = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("--") }
guard let path = arguments.first else {
    print("usage: spm-check <model> [text...]")
    exit(2)
}

func run() throws {
    let url = URL(fileURLWithPath: path)
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
    let size = (attributes?[.size] as? NSNumber)?.intValue ?? -1
    print("open \(path) size=\(size)")

    let data = try Data(contentsOf: url)
    print("read \(data.count) bytes")

    let tokenizer = try SentencePieceTokenizer(modelURL: url)
    print("parsed pieces=\(tokenizer.vocabularySize) type=\(tokenizer.modelType.rawValue)")
    print("special unk=\(tokenizer.unkID) bos=\(tokenizer.bosID) eos=\(tokenizer.eosID) pad=\(tokenizer.padID)")

    let samples = arguments.count > 1
        ? Array(arguments.dropFirst())
        : ["Hello.", "I love you.", "Where is the train station?"]

    for text in samples {
        let ids = tokenizer.encode(text)
        let pieces = ids.compactMap { tokenizer.pieceText($0) }
        print("encode \(text) -> \(ids.prefix(12)) \(pieces.prefix(8))")
        print("   decode -> \(tokenizer.decode(ids))")
    }
}

do {
    try run()
    print("OK")
} catch {
    print("ERROR \(error.localizedDescription)")
    exit(1)
}
