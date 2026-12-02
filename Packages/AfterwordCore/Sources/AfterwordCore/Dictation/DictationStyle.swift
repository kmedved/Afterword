import Foundation

/// How a dictation's transcript is cleaned up before it is inserted.
///
/// Every style runs fully on-device with deterministic rules (`DictationFormatter`).
public enum DictationStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    case polished
    case clean
    case casual
    case notes
    case verbatim

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .polished: "Polished"
        case .clean: "Clean"
        case .casual: "Casual"
        case .notes: "Notes"
        case .verbatim: "Verbatim"
        }
    }

    public var shortDescription: String {
        switch self {
        case .polished: "Full sentences, fillers trimmed, informal words written out"
        case .clean: "Fillers trimmed, sentences capitalized, your words kept"
        case .casual: "Texting: lowercase start, no final period"
        case .notes: "Short lines, a list for several items"
        case .verbatim: "Exactly what the speech model heard"
        }
    }

    /// SF Symbol for compact pickers.
    public var symbolName: String {
        switch self {
        case .polished: "sparkles"
        case .clean: "wand.and.stars"
        case .casual: "bubble.left"
        case .notes: "list.bullet"
        case .verbatim: "quote.opening"
        }
    }

    /// The next style in picker order, wrapping around.
    public var next: DictationStyle {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return .polished }
        return all[(index + 1) % all.count]
    }
}

/// Small language helpers shared by the formatting rules.
enum DictationLanguageCode {
    /// Whether `identifier` (BCP 47) is English; nil counts as English.
    static func isEnglish(_ identifier: String?) -> Bool {
        guard let identifier else { return true }
        return Locale(identifier: identifier).language.languageCode?.identifier == "en"
    }

    /// The transcript's whitespace-separated words.
    static func words(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}
