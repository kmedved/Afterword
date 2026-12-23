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
    public var enabled: Bool
    public var script: ChineseScript
    public var tone: TranslationTone
    /// One of `CloudTextModel.forTranslation`.
    public var model: CloudTextModel
    /// With no key, no connection, or a failed cloud reply, Apple Foundation Models translates on
    /// the iPhone instead (DEC-19), and the strip says "On-device".
    public var onDeviceFallback: Bool
    public var glossary: [TranslationGlossaryEntry]
    /// Shows the translation's Pinyin in the strip after it goes in.
    public var showPinyin: Bool
    /// Translates the Chinese back to English in a second call and shows it in the strip.
    public var showReadBack: Bool

    public init(
        enabled: Bool = false,
        script: ChineseScript = .simplified,
        tone: TranslationTone = .casual,
        model: CloudTextModel = .sonnet55,
        onDeviceFallback: Bool = true,
        glossary: [TranslationGlossaryEntry] = [],
        showPinyin: Bool = false,
        showReadBack: Bool = false
    ) {
        self.enabled = enabled
        self.script = script
        self.tone = tone
        self.model = model
        self.onDeviceFallback = onDeviceFallback
        self.glossary = glossary
        self.showPinyin = showPinyin
        self.showReadBack = showReadBack
    }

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

    private enum CodingKeys: String, CodingKey {
        case enabled, script, tone, model, onDeviceFallback, glossary, showPinyin, showReadBack
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = KeyboardTranslationSettings()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        func raw<T: RawRepresentable>(_ key: CodingKeys, _ fallback: T) -> T where T.RawValue == String {
            ((try? container.decodeIfPresent(String.self, forKey: key)) ?? nil).flatMap(T.init(rawValue:)) ?? fallback
        }
        enabled = value(.enabled, defaults.enabled)
        script = raw(.script, defaults.script)
        tone = raw(.tone, defaults.tone)
        model = CloudTextModel(saved: value(.model, nil), among: CloudTextModel.forTranslation) ?? defaults.model
        onDeviceFallback = value(.onDeviceFallback, defaults.onDeviceFallback)
        glossary = value(.glossary, defaults.glossary)
        showPinyin = value(.showPinyin, defaults.showPinyin)
        showReadBack = value(.showReadBack, defaults.showReadBack)
    }
}
