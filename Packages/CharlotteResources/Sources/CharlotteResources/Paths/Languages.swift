import Foundation

/// Audio stream languages ordered by Genshin Impact USM `@SFA` channel index (`0`..`3`).
public enum AudioLanguage: String, Sendable, CaseIterable, Codable, Hashable {
    case zh = "zh"
    case en = "en"
    case ja = "ja"
    case ko = "ko"

    public var channelIndex: Int {
        switch self {
        case .zh: 0
        case .en: 1
        case .ja: 2
        case .ko: 3
        }
    }

    public init?(channelIndex: Int) {
        switch channelIndex {
        case 0: self = .zh
        case 1: self = .en
        case 2: self = .ja
        case 3: self = .ko
        default: return nil
        }
    }
}

/// All 15 official Genshin Impact cutscene subtitle languages supported by Dimbreath & Charlotte.
public enum SubtitleLanguage: String, Sendable, CaseIterable, Codable, Hashable {
    case chs = "CHS"
    case cht = "CHT"
    case de = "DE"
    case en = "EN"
    case es = "ES"
    case fr = "FR"
    case id = "ID"
    case it = "IT"
    case jp = "JP"
    case kr = "KR"
    case pt = "PT"
    case ru = "RU"
    case th = "TH"
    case tr = "TR"
    case vi = "VI"

    /// BCP-47 language tag used for Matroska track metadata.
    public var bcp47Tag: String {
        switch self {
        case .chs: "zh-Hans"
        case .cht: "zh-Hant"
        case .de: "de"
        case .en: "en"
        case .es: "es"
        case .fr: "fr"
        case .id: "id"
        case .it: "it"
        case .jp: "ja"
        case .kr: "ko"
        case .pt: "pt"
        case .ru: "ru"
        case .th: "th"
        case .tr: "tr"
        case .vi: "vi"
        }
    }

    /// Native display name matching upstream `utils/languages.py`.
    public var nativeDisplayName: String {
        switch self {
        case .chs: "简体中文"
        case .cht: "繁體中文"
        case .de: "Deutsch"
        case .en: "English"
        case .es: "Español"
        case .fr: "Français"
        case .id: "Bahasa Indonesia"
        case .it: "Italiano"
        case .jp: "日本語"
        case .kr: "한국어"
        case .pt: "Português"
        case .ru: "Русский"
        case .th: "ภาษาไทย"
        case .tr: "Türkçe"
        case .vi: "Tiếng Việt"
        }
    }

    /// Expected game font kind: `SDK_JP_Web` (`ja-jp.ttf`) for `JP`, `SDK_SC_Web` (`zh-cn.ttf`) for all other 14 languages.
    public var fontKind: GameFontKind {
        self == .jp ? .jp : .sc
    }
}
