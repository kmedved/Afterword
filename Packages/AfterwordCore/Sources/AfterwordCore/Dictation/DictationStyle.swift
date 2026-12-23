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
    /// The language of `identifier` (BCP 47), "en" for nil.
    static func code(_ identifier: String?) -> String {
        identifier.map { Locale(identifier: $0).language.languageCode?.identifier ?? $0 } ?? "en"
    }

    static func isEnglish(_ identifier: String?) -> Bool { code(identifier) == "en" }

    /// The transcript's whitespace-separated words.
    static func words(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

/// The English number words, for every rule that reads them.
enum EnglishNumbers {
    static let digits: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
    ]
    static let teens: [String: Int] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
}

/// Alternating words (letters, digits, apostrophes) and the separators between them.
struct SpokenToken {
    let text: String
    let isWord: Bool
    /// A word lowercased, with accents folded and curly apostrophes straight: "Viñeta" reads "vineta".
    let folded: String

    static func tokens(in text: String) -> [SpokenToken] {
        var tokens: [SpokenToken] = []
        var start = text.startIndex
        func isWord(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "'" || character == "’"
        }
        while start < text.endIndex {
            let word = isWord(text[start])
            let end = text[start...].firstIndex { isWord($0) != word } ?? text.endIndex
            let run = String(text[start..<end])
            tokens.append(SpokenToken(text: run, isWord: word, folded: word ? fold(run) : run))
            start = end
        }
        return tokens
    }

    static func fold(_ text: String) -> String {
        // Nearly every word is ASCII, where lowercasing is all there is to fold.
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return text.lowercased() }
        return text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "’", with: "'")
    }
}

extension String {
    /// The text with each range replaced; `edits` are in order and don't overlap.
    func replacing(_ edits: [(range: Range<Index>, text: String)]) -> String {
        guard !edits.isEmpty else { return self }
        var result = ""
        var cursor = startIndex
        for edit in edits {
            result += self[cursor..<edit.range.lowerBound] + edit.text
            cursor = edit.range.upperBound
        }
        return result + self[cursor...]
    }
}
