import Foundation

/// Reading, writing and showing field values.
public enum NoteFieldFormat {
    private static let posix = Locale(identifier: "en_US_POSIX")
    /// `YYYY-MM-DD` in this device's time zone.
    private static let day = Date.VerbatimFormatStyle(
        format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits)", locale: posix, timeZone: .current,
        calendar: Calendar(identifier: .gregorian)
    )

    public static func dateString(_ date: Date) -> String { date.formatted(day) }

    public static func date(from string: String) -> Date? { try? Date(string, strategy: day.parseStrategy) }

    public static func decimal(_ text: String) -> Decimal? { Decimal(string: text, locale: posix) }

    public static func display(_ data: NoteFieldData) -> String {
        switch data {
        case .date(let text): date(from: text)?.formatted(date: .abbreviated, time: .omitted) ?? text
        case .number(let text): decimal(text)?.formatted(.number) ?? text
        default: data.displayText
        }
    }

    /// Cleans up a typed value: numbers take "," as the decimal mark and lose stray characters, and empty text is no
    /// value at all.
    public static func normalized(_ data: NoteFieldData?) -> NoteFieldData? {
        guard let data else { return nil }
        switch data {
        case .number(let raw):
            // "1,200.50" (thousands) and "4,5" (a decimal comma) both work.
            let plain = raw.contains(".") ? raw.replacingOccurrences(of: ",", with: "") : raw.replacingOccurrences(of: ",", with: ".")
            let cleaned = plain.filter { "0123456789.-".contains($0) }
            guard cleaned.range(of: "^-?[0-9]*\\.?[0-9]*$", options: .regularExpression) != nil,
                  cleaned.contains(where: \.isNumber), let number = decimal(cleaned) else { return nil }
            return .number("\(number)")
        case .text(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : .text(trimmed)
        case .rating(let stars): return (1...5).contains(stars) ? data : nil
        case .date, .bool, .select: return data
        }
    }
}

/// A search over notes: plain words plus optional filters, all of which must match.
///
///     luigi  rating>=4  price<20  #restaurants  is:pinned  visited>2026-11  tier:contender
///
/// - Plain words match a note's text, its field *values* and its attachments' names, never a field's name.
/// - `name:value` (contains), `name=value` and `<`, `<=`, `>`, `>=` compare one field. Names ignore case, spaces and
///   punctuation, so `releasedate>2026` matches a field called "Release Date". Dates compare as `YYYY-MM-DD` text, so
///   `2026-11` works.
/// - `#name` keeps notes in a topic whose name, or the name of a topic above it, starts with `name`.
/// - `is:pinned` keeps pinned notes.
///
/// What looks like a filter but names no field or topic here is a plain word, so "http://…" and "#1" still search text.
public struct NoteSearchQuery: Equatable, Sendable {
    public enum Comparison: String, CaseIterable, Sendable {
        case lessOrEqual = "<=", greaterOrEqual = ">=", contains = ":", equal = "=", less = "<", greater = ">"
    }

    public struct FieldCondition: Equatable, Sendable {
        public let field: String
        public let comparison: Comparison
        public let value: String
    }

    public private(set) var words: [String] = []
    public private(set) var fields: [FieldCondition] = []
    public private(set) var topics: [String] = []
    public private(set) var pinnedOnly = false

    public var isEmpty: Bool { words.isEmpty && fields.isEmpty && topics.isEmpty && !pinnedOnly }

    /// `knownFields` and `knownTopics` are the normalized names of every field and topic there is.
    public init(_ text: String, knownFields: Set<String> = [], knownTopics: [String] = []) {
        for token in Self.tokenize(text) {
            if token.lowercased() == "is:pinned" {
                pinnedOnly = true
            } else if token.hasPrefix("#"), token.count > 1 {
                let name = Self.normalize(String(token.dropFirst()))
                if !name.isEmpty, knownTopics.contains(where: { $0.hasPrefix(name) }) { topics.append(name) } else { words.append(token) }
            } else if let condition = Self.condition(token), knownFields.contains(condition.field) {
                fields.append(condition)
            } else {
                words.append(token)
            }
        }
    }

    /// Lowercase letters and digits only: "Release Date" is "releasedate".
    public static func normalize(_ name: String) -> String {
        String(name.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber })
    }

    private static func condition(_ token: String) -> FieldCondition? {
        // The earliest operator wins, and "<=" before "<".
        var best: (range: Range<String.Index>, comparison: Comparison)?
        for comparison in Comparison.allCases {
            guard let range = token.range(of: comparison.rawValue) else { continue }
            if best == nil || range.lowerBound < best!.range.lowerBound
                || (range.lowerBound == best!.range.lowerBound && range.upperBound > best!.range.upperBound) {
                best = (range, comparison)
            }
        }
        guard let best else { return nil }
        let name = normalize(String(token[..<best.range.lowerBound]))
        let value = String(token[best.range.upperBound...])
        return name.isEmpty || value.isEmpty ? nil : FieldCondition(field: name, comparison: best.comparison, value: value)
    }

    /// Splits on spaces, keeping "quoted phrases" together, also after an operator (`tier:"two words"`).
    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var isQuoted = false
        for character in text + " " {
            if character == "\"" {
                isQuoted.toggle()
            } else if character.isWhitespace && !isQuoted {
                if !current.isEmpty { tokens.append(current) }
                current = ""
            } else {
                current.append(character)
            }
        }
        // An unclosed quote.
        let rest = current.trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? tokens : tokens + [rest]
    }

    // MARK: Matching

    /// `topicNames` are the normalized names of the note's topics and of every topic above them.
    public func matches(_ note: StoredNote, topicNames: [String]) -> Bool {
        if pinnedOnly, !note.isPinned { return false }
        guard topics.allSatisfy({ topic in topicNames.contains { $0.hasPrefix(topic) } }) else { return false }
        for condition in fields {
            guard note.fields.contains(where: { Self.normalize($0.name) == condition.field && Self.compare($0.data, condition) }) else {
                return false
            }
        }
        guard !words.isEmpty else { return true }
        let haystack = ([note.text] + note.fields.flatMap(Self.searchableText) + note.attachments.map(\.filename)).joined(separator: "\n")
        return words.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    private static func searchableText(_ value: NoteFieldValue) -> [String] {
        switch value.data {
        case .rating, .bool: []
        case .date(let text): [text, NoteFieldFormat.display(value.data)]
        case .number, .text, .select: [value.data.displayText]
        }
    }

    private static func compare(_ data: NoteFieldData, _ condition: FieldCondition) -> Bool {
        let number: Decimal? = switch data {
        case .rating(let stars): Decimal(stars)
        case .number(let text): NoteFieldFormat.decimal(text) ?? 0
        case .bool(let yes): yes ? 1 : 0
        case .date, .text, .select: nil
        }
        if let number {
            let wanted: Decimal? = switch condition.value.lowercased() {
            case "yes", "true", "y": 1
            case "no", "false", "n": 0
            default:
                if case .number(let text)? = NoteFieldFormat.normalized(.number(condition.value)) { NoteFieldFormat.decimal(text) } else { nil }
            }
            guard let wanted else { return false }
            return switch condition.comparison {
            case .contains, .equal: number == wanted
            case .less: number < wanted
            case .lessOrEqual: number <= wanted
            case .greater: number > wanted
            case .greaterOrEqual: number >= wanted
            }
        }
        let text = data.displayText, value = condition.value
        if case .date = data {
            // A partial date stands for all of it: "<=2026-11" includes November.
            switch condition.comparison {
            case .less: return text < value
            case .lessOrEqual: return text <= value || text.hasPrefix(value)
            case .greater: return text > value && !text.hasPrefix(value)
            case .greaterOrEqual: return text >= value
            case .contains, .equal: break
            }
        }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let order = text.compare(value, options: options)
        return switch condition.comparison {
        case .contains: text.range(of: value, options: options) != nil
        case .equal: order == .orderedSame
        case .less: order == .orderedAscending
        case .lessOrEqual: order != .orderedDescending
        case .greater: order == .orderedDescending
        case .greaterOrEqual: order != .orderedAscending
        }
    }

    // MARK: Showing matches

    /// Every place one of `words` is in `text`.
    public static func ranges(of words: [String], in text: String) -> [Range<String.Index>] {
        words.flatMap { word -> [Range<String.Index>] in
            var found: [Range<String.Index>] = []
            var start = text.startIndex
            while !word.isEmpty, start < text.endIndex,
                  let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: start..<text.endIndex) {
                found.append(range)
                start = range.upperBound
            }
            return found
        }
    }

    /// The text around the first word found under the title ("…before match after"), or nil when there is none.
    public func snippet(of text: String, radius: Int = 24) -> String? {
        let body = NoteText.split(text).body
        guard let first = Self.ranges(of: words, in: body).min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let start = body.index(first.lowerBound, offsetBy: -radius, limitedBy: body.startIndex) ?? body.startIndex
        let end = body.index(first.upperBound, offsetBy: radius * 3, limitedBy: body.endIndex) ?? body.endIndex
        var snippet = body[start..<end].replacingOccurrences(of: "\n", with: " ")
        if start > body.startIndex { snippet = "…" + snippet.drop { !$0.isWhitespace }.trimmingCharacters(in: .whitespaces) }
        return snippet.trimmingCharacters(in: .whitespaces)
    }
}
