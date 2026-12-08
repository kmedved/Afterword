import Foundation

/// One word replacement: whenever `from` is heard as whole words (case-insensitive), `to` is
/// written instead.
public struct DictationReplacement: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var from: String
    public var to: String

    public init(id: UUID = UUID(), from: String, to: String) {
        self.id = id
        self.from = from
        self.to = to
    }

    /// Whether `from` is longer than the longest phrase replacements match
    /// (`DictationVocabulary.maxReplacementWords`), so the rule would never apply.
    public var isTooLong: Bool {
        DictationVocabulary.wordCount(from) > DictationVocabulary.maxReplacementWords
    }

    /// Whether the rule can apply: a non-blank `from` that differs from `to`.
    public var isUsable: Bool {
        let source = from.trimmingCharacters(in: .whitespacesAndNewlines)
        return !source.isEmpty && source != to.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The personal dictionary: custom terms (names, jargon) and word replacements.
///
/// Terms are passed to the speech engine as contextual hints (`recognitionHints`) and their
/// spelling is restored after formatting. Replacements are applied post-transcription to every
/// engine's output, matched case-insensitively on whole-word boundaries, so "ai" never rewrites
/// "said" and "pm" never rewrites "npm".
public struct DictationVocabulary: Codable, Equatable, Sendable {
    /// Hint lists longer than this are truncated (Apple Speech treats them as a bias, not a list).
    public static let maxHints = 100
    /// Longest `from` phrase considered, in words.
    public static let maxReplacementWords = 8

    public var terms: [String]
    public var replacements: [DictationReplacement]

    public init(terms: [String] = [], replacements: [DictationReplacement] = []) {
        self.terms = terms
        self.replacements = replacements
    }

    private enum CodingKeys: String, CodingKey {
        case terms
        case replacements
    }

    /// Tolerant: terms and replacements decode independently, and one unreadable replacement is
    /// dropped instead of losing the whole dictionary.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        terms = ((try? container.decodeIfPresent([String].self, forKey: .terms)) ?? nil) ?? []
        let lossy = ((try? container.decodeIfPresent([LossyReplacement].self, forKey: .replacements)) ?? nil) ?? []
        replacements = lossy.compactMap(\.value)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(terms, forKey: .terms)
        try container.encode(replacements, forKey: .replacements)
    }

    private struct LossyReplacement: Decodable {
        let value: DictationReplacement?

        init(from decoder: Decoder) throws {
            value = try? DictationReplacement(from: decoder)
        }
    }

    public var isEmpty: Bool { cleanedTerms.isEmpty && usableReplacements.isEmpty }

    /// Terms trimmed, blank ones dropped, duplicates (case-insensitive) removed in order.
    public var cleanedTerms: [String] {
        var seen = Set<String>()
        return terms.compactMap { term in
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { return nil }
            return trimmed
        }
    }

    public var usableReplacements: [DictationReplacement] {
        replacements.filter { $0.isUsable && Self.wordCount($0.from) <= Self.maxReplacementWords }
    }

    /// Contextual strings for the speech engine: custom terms, then replacements' targets.
    public var recognitionHints: [String] {
        var seen = Set<String>()
        var hints: [String] = []
        for candidate in cleanedTerms + usableReplacements.map({ $0.to.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            guard !candidate.isEmpty, seen.insert(candidate.lowercased()).inserted else { continue }
            hints.append(candidate)
            if hints.count == Self.maxHints { break }
        }
        return hints
    }

    /// `text` with every usable replacement applied. Longer phrases win over shorter ones that
    /// overlap them ("new york city" before "new york"), and each rule's output is never
    /// rewritten by a later rule.
    public func applyingReplacements(to text: String) -> String {
        let rules = usableReplacements.sorted { Self.wordCount($0.from) > Self.wordCount($1.from) }
        guard !rules.isEmpty, !text.isEmpty else { return text }
        var segments: [(text: String, locked: Bool)] = [(text, false)]
        for rule in rules {
            guard let regex = Self.wordRegex(for: rule.from) else { continue }
            let replacement = rule.to.trimmingCharacters(in: .whitespacesAndNewlines)
            var next: [(text: String, locked: Bool)] = []
            for segment in segments {
                guard !segment.locked else { next.append(segment); continue }
                let ns = segment.text as NSString
                var cursor = 0
                for match in regex.matches(in: segment.text, range: NSRange(location: 0, length: ns.length)) {
                    if match.range.location > cursor {
                        next.append((ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), false))
                    }
                    next.append((replacement, true))
                    cursor = match.range.location + match.range.length
                }
                if cursor < ns.length {
                    next.append((ns.substring(from: cursor), false))
                }
            }
            segments = next
        }
        // A phrase replaced with nothing leaves its two spaces as one; every other space,
        // tab and indent stays as written.
        var output = ""
        var joinsGap = false
        for segment in segments {
            if segment.locked, segment.text.isEmpty {
                joinsGap = true
                continue
            }
            var piece = Substring(segment.text)
            if joinsGap, output.last == " " || output.isEmpty, piece.first == " " {
                piece = piece.dropFirst()
            }
            joinsGap = false
            output += piece
        }
        return output
    }

    /// `text` with each custom term's exact spelling restored where it appears as whole words in
    /// another case ("iphone" -> "iPhone"). All-lowercase terms are left alone so a sentence start
    /// keeps its capital.
    public func restoringTermSpellings(in text: String) -> String {
        var output = text
        for term in cleanedTerms where term != term.lowercased() {
            guard let regex = Self.wordRegex(for: term) else { continue }
            let range = NSRange(location: 0, length: (output as NSString).length)
            output = regex.stringByReplacingMatches(
                in: output,
                range: range,
                withTemplate: NSRegularExpression.escapedTemplate(for: term)
            )
        }
        return output
    }

    // MARK: Matching

    static func wordCount(_ phrase: String) -> Int {
        phrase.split(whereSeparator: \.isWhitespace).count
    }

    /// A case-insensitive regex for `phrase` as whole words: its words in order, separated by any
    /// whitespace, never inside a longer word or number.
    static func wordRegex(for phrase: String) -> NSRegularExpression? {
        let words = phrase.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !words.isEmpty else { return nil }
        let body = words.joined(separator: "\\s+")
        // Never part of an address or tag: "ops+alerts@example.com" keeps "ops" and "alerts".
        let pattern = "(?<![\\p{L}\\p{N}_'’@./+-])" + body + "(?![\\p{L}\\p{N}_]|['’][\\p{L}]|[@/+][\\p{L}\\p{N}]|\\.[\\p{L}\\p{N}])"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

}
