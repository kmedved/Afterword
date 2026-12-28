// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import Foundation
import VaultCore

/// A search: plain words plus optional filters, all of which must match.
///
///     luigi  rating>=4  price<20  #restaurants  is:pinned  visited>2026-11  tier:contender
///
/// - Plain words match note text and field *values*, never field names.
/// - `name:value` (contains), `name=value`, and `<`, `<=`, `>`, `>=` compare a
///   field by name. Names ignore case, spaces and punctuation, so
///   `releasedate>2026` matches a field called "Release Date". Numbers and
///   ratings compare as numbers; dates as `YYYY-MM-DD` text, so `2026-11` works.
/// - `#name` keeps notes in a topic whose name (or a parent topic's name)
///   starts with `name`.
/// - `is:pinned` keeps pinned notes.
///
/// A token that looks like a filter but names no field or topic in the vault
/// is treated as a plain word, so "http://…" or "#1" still search text.
struct SearchQuery: Equatable {
    enum Comparison: String, CaseIterable {
        case lessOrEqual = "<="
        case greaterOrEqual = ">="
        case contains = ":"
        case equal = "="
        case less = "<"
        case greater = ">"
    }

    struct FieldCondition: Equatable {
        let field: String
        let comparison: Comparison
        let value: String
    }

    var words: [String] = []
    var fields: [FieldCondition] = []
    var topics: [String] = []
    var pinnedOnly = false

    var isEmpty: Bool { words.isEmpty && fields.isEmpty && topics.isEmpty && !pinnedOnly }

    /// - Parameters:
    ///   - knownFields: normalized names of every field in the vault.
    ///   - knownTopics: normalized names of every topic in the vault.
    init(_ text: String, knownFields: Set<String> = [], knownTopics: [String] = []) {
        for token in Self.tokenize(text) {
            let lowered = token.lowercased()
            if lowered == "is:pinned" {
                pinnedOnly = true
            } else if token.hasPrefix("#"), token.count > 1 {
                let name = Self.normalize(String(token.dropFirst()))
                if !name.isEmpty, knownTopics.contains(where: { $0.hasPrefix(name) }) {
                    topics.append(name)
                } else {
                    words.append(token)
                }
            } else if let condition = Self.condition(token), knownFields.contains(condition.field) {
                fields.append(condition)
            } else {
                words.append(token)
            }
        }
    }

    /// Lowercase letters and digits only: "Release Date" → "releasedate".
    static func normalize(_ name: String) -> String {
        String(name.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber })
    }

    private static func condition(_ token: String) -> FieldCondition? {
        // The earliest operator wins; "<=" and ">=" before "<" and ">".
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
        let value = String(token[best.range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard !name.isEmpty, !value.isEmpty else { return nil }
        return FieldCondition(field: name, comparison: best.comparison, value: value)
    }

    /// Splits on whitespace, keeping "quoted phrases" (also after an operator,
    /// as in `tier:"two words"`) together.
    static func tokenize(_ text: String) -> [String] {
        var tokens = [String]()
        var current = ""
        var quoted = false
        for character in text {
            if character == "\"" {
                quoted.toggle()
            } else if character.isWhitespace && !quoted {
                if !current.isEmpty { tokens.append(current) }
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    // MARK: - Matching

    /// - Parameter topicNames: normalized names of the note's topics and of
    ///   every topic above them.
    func matches(_ note: NoteContent, topicNames: [String]) -> Bool {
        if pinnedOnly && !note.pinned { return false }
        for topic in topics where !topicNames.contains(where: { $0.hasPrefix(topic) }) { return false }
        for condition in fields {
            let values = note.properties.filter { Self.normalize($0.name) == condition.field }
            guard values.contains(where: { Self.compare($0.data, condition) }) else { return false }
        }
        guard !words.isEmpty else { return true }
        let haystack = ([note.text] + note.properties.flatMap(Self.searchableValues) + note.attachments.map(\.name)).joined(separator: "\n")
        return words.allSatisfy { haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// The text a plain word can match in a field value.
    private static func searchableValues(_ value: PropertyValue) -> [String] {
        switch value.data {
        case .rating, .bool:
            return []
        case .date(let text):
            return [text, PropertyFormat.display(value.data)]
        default:
            return [value.data.displayText]
        }
    }

    private static func compare(_ data: PropertyData, _ condition: FieldCondition) -> Bool {
        let value = condition.value
        switch data {
        case .rating, .number, .bool:
            let lhs: Decimal
            switch data {
            case .rating(let stars): lhs = Decimal(stars)
            case .number(let text): lhs = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) ?? 0
            case .bool(let yes): lhs = yes ? 1 : 0
            default: return false
            }
            let rhs: Decimal
            switch value.lowercased() {
            case "yes", "true", "y": rhs = 1
            case "no", "false", "n": rhs = 0
            default:
                guard case .number(let normalized)? = PropertyFormat.normalized(.number(value)),
                      let number = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")) else { return false }
                rhs = number
            }
            switch condition.comparison {
            case .contains, .equal: return lhs == rhs
            case .less: return lhs < rhs
            case .lessOrEqual: return lhs <= rhs
            case .greater: return lhs > rhs
            case .greaterOrEqual: return lhs >= rhs
            }
        case .date(let text), .text(let text), .select(let text):
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            if case .date = data, condition.comparison != .contains, condition.comparison != .equal {
                // Dates compare as YYYY-MM-DD text, so a partial "2026-11" works.
                switch condition.comparison {
                case .less: return text < value
                case .lessOrEqual: return text <= value || text.hasPrefix(value)
                case .greater: return text > value && !text.hasPrefix(value)
                case .greaterOrEqual: return text >= value
                default: return false
                }
            }
            switch condition.comparison {
            case .contains: return text.range(of: value, options: options) != nil
            case .equal: return text.compare(value, options: options) == .orderedSame
            case .less: return text.compare(value, options: options) == .orderedAscending
            case .lessOrEqual: return text.compare(value, options: options) != .orderedDescending
            case .greater: return text.compare(value, options: options) == .orderedDescending
            case .greaterOrEqual: return text.compare(value, options: options) != .orderedAscending
            }
        }
    }
}

/// Finding and marking search words in note text, for result rows.
enum SearchHighlight {
    /// Ranges of every word in `text`.
    static func ranges(of words: [String], in text: String) -> [Range<String.Index>] {
        var result = [Range<String.Index>]()
        for word in words where !word.isEmpty {
            var start = text.startIndex
            while start < text.endIndex,
                  let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: start ..< text.endIndex) {
                result.append(range)
                start = range.upperBound
            }
        }
        return result
    }

    /// The words marked in bold and the accent color.
    static func attributed(_ text: String, words: [String]) -> AttributedString {
        var attributed = AttributedString(text)
        for range in ranges(of: words, in: text) {
            guard let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[lower ..< upper].foregroundColor = libraryTint
            attributed[lower ..< upper].inlinePresentationIntent = .stronglyEmphasized
        }
        return attributed
    }

    /// The body line around the first match ("…before match after"), or nil
    /// when no word appears after the title.
    static func snippet(_ note: NoteContent, words: [String], radius: Int = 24) -> String? {
        let text = note.text
        // Skip the title line.
        guard let titleEnd = text.firstIndex(of: "\n") else { return nil }
        let body = String(text[text.index(after: titleEnd)...])
        guard let first = ranges(of: words, in: body).min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let start = body.index(first.lowerBound, offsetBy: -radius, limitedBy: body.startIndex) ?? body.startIndex
        let end = body.index(first.upperBound, offsetBy: radius * 3, limitedBy: body.endIndex) ?? body.endIndex
        var snippet = String(body[start ..< end]).replacingOccurrences(of: "\n", with: " ")
        if start > body.startIndex { snippet = "…" + snippet.drop(while: { !$0.isWhitespace }).trimmingCharacters(in: .whitespaces) }
        return snippet.trimmingCharacters(in: .whitespaces)
    }
}
