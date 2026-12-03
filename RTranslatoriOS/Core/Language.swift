import Foundation

/// 语言枚举，代码与 RTranslator 使用的语言代码保持一致。
enum Language: String, CaseIterable, Codable, Identifiable {
    case chineseSimplified = "zh"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
    case french = "fr"
    case german = "de"
    case spanish = "es"
    case russian = "ru"
    case italian = "it"
    case portuguese = "pt"
    case arabic = "ar"
    case thai = "th"
    case vietnamese = "vi"
    case indonesian = "id"
    case hindi = "hi"
    case turkish = "tr"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .chineseSimplified: return "简体中文"
        case .english: return "英语"
        case .japanese: return "日语"
        case .korean: return "韩语"
        case .french: return "法语"
        case .german: return "德语"
        case .spanish: return "西班牙语"
        case .russian: return "俄语"
        case .italian: return "意大利语"
        case .portuguese: return "葡萄牙语"
        case .arabic: return "阿拉伯语"
        case .thai: return "泰语"
        case .vietnamese: return "越南语"
        case .indonesian: return "印度尼西亚语"
        case .hindi: return "印地语"
        case .turkish: return "土耳其语"
        }
    }

    /// 供 SFSpeechRecognizer / AVSpeechSynthesizer 使用。
    var localeIdentifier: String {
        switch self {
        case .chineseSimplified: return "zh-CN"
        case .english: return "en-US"
        case .japanese: return "ja-JP"
        case .korean: return "ko-KR"
        case .french: return "fr-FR"
        case .german: return "de-DE"
        case .spanish: return "es-ES"
        case .russian: return "ru-RU"
        case .italian: return "it-IT"
        case .portuguese: return "pt-PT"
        case .arabic: return "ar-SA"
        case .thai: return "th-TH"
        case .vietnamese: return "vi-VN"
        case .indonesian: return "id-ID"
        case .hindi: return "hi-IN"
        case .turkish: return "tr-TR"
        }
    }

    var speechLocale: Locale { Locale(identifier: localeIdentifier) }

    /// 该语言书写时是否以空格分词。
    /// 拼接分段译文时，中文/日文/泰文之间不该插入空格。
    var isSpaceDelimited: Bool {
        switch self {
        case .chineseSimplified, .japanese, .thai: return false
        default: return true
        }
    }
}
