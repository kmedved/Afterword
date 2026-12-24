import Foundation

// Keyboard translation (DEC-17, DEC-19, DEC-20): the keyboard's 中 key turns English typed or
// spoken in a chat field into Mandarin. These are its settings, shared by the containing app
// (which edits them in Settings › Keyboard › Translation) and the keyboard (which reads them),
// inside `KeyboardPreferences.translation`.

/// Which Chinese characters the translation is written in.
public enum ChineseScript: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 简体, mainland China's characters (the default).
    case simplified
    /// 繁體, Taiwan's and Hong Kong's characters.
    case traditional

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .simplified: "Simplified (简体)"
        case .traditional: "Traditional (繁體)"
        }
    }

    /// The BCP 47 tag for this script's Mandarin.
    public var languageTag: String {
        switch self {
        case .simplified: "zh-Hans"
        case .traditional: "zh-Hant"
        }
    }
}

/// How the translation sounds.
public enum TranslationTone: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Casual, warm texting between family and friends (the default).
    case casual
    /// Polite and respectful, for an elder or someone less close, still natural texting.
    case respectful

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .casual: "Casual family"
        case .respectful: "Respectful"
        }
    }
}

/// One name or family term the translation keeps consistent: "Lily" kept as written (an empty
/// `chinese`), or "Grandma" always as 奶奶.
public struct TranslationGlossaryEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var english: String
    /// How to write it in Chinese; empty keeps `english` exactly as written.
    public var chinese: String

    public init(id: UUID = UUID(), english: String, chinese: String = "") {
        self.id = id
        self.english = english
        self.chinese = chinese
    }

    /// Both sides trimmed to one line and a usable length.
    public var cleaned: TranslationGlossaryEntry? {
        func clean(_ value: String) -> String {
            String(value.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines).prefix(TranslationGlossaryEntry.maxLength))
        }
        let english = clean(english)
        guard !english.isEmpty else { return nil }
        return TranslationGlossaryEntry(id: id, english: english, chinese: clean(chinese))
    }

    public static let maxLength = 40
    /// The glossary is small on purpose: names and family terms, not a phrasebook.
    public static let maxEntries = 30
}

/// Settings › Keyboard › Translation. Decoding is tolerant: a missing or unknown value keeps its
/// default, so an older preferences file (no `translation` at all) reads as "off".
public struct KeyboardTranslationSettings: Codable, Equatable, Sendable {
    /// Shows the 中 key. Off by default, so nobody's keyboard changes until they turn it on.
    public var enabled = false
    public var script: ChineseScript = .simplified
    public var tone: TranslationTone = .casual
    /// One of `CloudTextModel.forTranslation`.
    public var model: CloudTextModel = .sonnet55
    /// With no key, no connection, or a failed cloud reply, Apple Foundation Models translates on
    /// the iPhone instead (DEC-19), and the strip says "On-device".
    public var onDeviceFallback = true
    public var glossary: [TranslationGlossaryEntry] = []
    /// Shows the translation's Pinyin in the strip after it goes in.
    public var showPinyin = false
    /// Translates the Chinese back to English in a second call and shows it in the strip.
    public var showReadBack = false

    public static let `default` = KeyboardTranslationSettings()

    /// The glossary's usable entries, deduplicated by English (any capitalization), capped.
    public var cleanedGlossary: [TranslationGlossaryEntry] {
        var seen = Set<String>()
        var result: [TranslationGlossaryEntry] = []
        for entry in glossary {
            guard let cleaned = entry.cleaned, seen.insert(cleaned.english.lowercased()).inserted else { continue }
            result.append(cleaned)
            if result.count == TranslationGlossaryEntry.maxEntries { break }
        }
        return result
    }
}

extension KeyboardTranslationSettings {
    public init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        saved.read(.enabled, into: &enabled)
        saved.read(.script, into: &script)
        saved.read(.tone, into: &tone)
        var savedModel: String?
        saved.read(.model, into: &savedModel)
        model = CloudTextModel(saved: savedModel, among: CloudTextModel.forTranslation) ?? model
        saved.read(.onDeviceFallback, into: &onDeviceFallback)
        saved.read(.glossary, into: &glossary)
        saved.read(.showPinyin, into: &showPinyin)
        saved.read(.showReadBack, into: &showReadBack)
    }
}
