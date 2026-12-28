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

    public var terms: [String] = []
    public var replacements: [DictationReplacement] = []

    public init(terms: [String] = [], replacements: [DictationReplacement] = []) {
        self.terms = terms
        self.replacements = replacements
    }

    /// Tolerant: terms and replacements decode independently, and one unreadable replacement is
    /// dropped instead of losing the whole dictionary.
    public init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        saved.read(.terms, into: &terms)
        var rules: [LossyReplacement] = []
        saved.read(.replacements, into: &rules)
        replacements = rules.compactMap(\.value)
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

    /// `text` with every usable user replacement applied. Longer phrases win over shorter ones that
    /// overlap them ("new york city" before "new york"), and each rule's output is never
    /// rewritten by a later rule.
    public func applyingReplacements(to text: String) -> String {
        guard !replacements.isEmpty, !text.isEmpty else { return text }
        return Self.replacers.value(for: replacements) {
            PhraseReplacer(usableReplacements.sorted { Self.wordCount($0.from) > Self.wordCount($1.from) }.map {
                .init(phrase: $0.from, replacement: $0.to.trimmingCharacters(in: .whitespacesAndNewlines))
            }, crossesLines: true)
        }.replacing(in: text)
    }

    /// Personal-build automatic mishearing repairs (`provenMishearings`), skipped in Verbatim mode and never applied
    /// inside code/path/CLI/email literals (`--model=shockwalk`, `shockwalk-parser.py`, `shockwalk-alerts@example.com`)
    /// or over an explicit replacement of the user's own.
    func applyingBuiltInMishearings(to text: String) -> String {
        #if AFTERWORD_DISTRIBUTION
        return text
        #else
        guard !Self.provenMishearings.isEmpty, !text.isEmpty else { return text }
        let own = Set(usableReplacements.map { $0.from.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let active = Self.provenMishearings.filter { !own.contains($0.from) }
        guard !active.isEmpty else { return text }
        var output = text
        for rule in active {
            let pattern = rule.from.split(whereSeparator: \.isWhitespace)
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"\s+"#)
            guard let regex = try? NSRegularExpression(
                pattern: #"(?<![\w=@/\\.:`'’-])"# + pattern + #"(?![\w=@/\\.:`'’-])"#,
                options: .caseInsensitive
            ) else { continue }
            let matches = regex.matches(in: output, range: NSRange(output.startIndex..., in: output))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: output) else { continue }
                // Never rewrite inside backticked inline code spans (`...`).
                let backticksBefore = output[..<range.lowerBound].reduce(0) { $0 + ($1 == "`" ? 1 : 0) }
                if backticksBefore % 2 == 1 { continue }
                output.replaceSubrange(range, with: rule.to)
            }
        }
        return output
        #endif
    }

    #if !AFTERWORD_DISTRIBUTION
    /// What Cohere's two models both write for three of the owner's terms (CBT-157's blind listens). None is a word, or
    /// a phrase they use; whatever could be one ("collabs", "co-ads", "shock lock") is left to the cleanup model.
    private static let provenMishearings = [
        DictationReplacement(from: "collats", to: "Collatz"),
        DictationReplacement(from: "colats", to: "Collatz"),
        DictationReplacement(from: "shockwalk", to: "shot clock"),
        DictationReplacement(from: "pvp stats", to: "pbpstats"),
        DictationReplacement(from: "ppp stats", to: "pbpstats"),
    ]
    #endif

    private static let replacers = LastBuilt<[DictationReplacement], PhraseReplacer>()

    /// Combined terms for CTC vocabulary boosting (`VocabularyBoostingSession`): user's personal
    /// dictionary hints (up to `maxHints`) plus pinned project multi-part symbols (under their own
    /// separate `ProjectVocabularyScanner.maxSymbols` budget), deduplicated case-insensitively.
    public func boostingTerms(projectSymbols: [String] = []) -> [String] {
        var seen = Set<String>()
        var combined: [String] = []
        for candidate in recognitionHints {
            if seen.insert(candidate.lowercased()).inserted {
                combined.append(candidate)
            }
        }
        var addedProject = 0
        for symbol in projectSymbols {
            let trimmed = symbol.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            combined.append(trimmed)
            addedProject += 1
            if addedProject >= ProjectVocabularyScanner.maxSymbols { break }
        }
        return combined
    }

    /// `text` with each custom term's exact spelling restored where it appears as whole words in
    /// another case ("iphone" -> "iPhone").
    ///
    /// By default (`preserveLowercase == false`), all-lowercase terms are left alone so a sentence
    /// start keeps its capital (`"Kubectl apply."`). When `preserveLowercase == true` (prompt and
    /// terminal profiles), all-lowercase custom terms are restored too (`"kubectl apply"`).
    /// `extraTerms` (e.g. pinned project multi-part identifiers) restore their mixed-case spelling
    /// as well without consuming `DictationVocabulary.maxHints`. When `joinSpokenIdentifiers == true`
    /// (prompt/terminal code mode), spaced spoken forms of multi-part identifiers (`"dictation
    /// pipeline"` -> `"DictationPipeline"`, `"cloud sync engine"` -> `"CloudSyncEngine"`) are also
    /// joined and cased, longest phrases first.
    ///
    /// Two kinds of `extraTerms` read as ordinary English once their words are apart, so their
    /// spoken form is never joined: methods and properties (`"the model is available"` is no
    /// `"isAvailable"`, `"a round trip test"` no `"roundTrip"`) and all-capitals names
    /// (`"RESULT_REVIEW"`). One that spells a word `isCommonWord` knows leaves that word alone too
    /// (`"the setup"` is no `"setUp"`). The user's own terms always apply.
    public func restoringTermSpellings(
        in text: String,
        preserveLowercase: Bool = false,
        extraTerms: [String] = [],
        joinSpokenIdentifiers: Bool = false,
        isCommonWord: ((String) -> Bool)? = nil
    ) -> String {
        let key = SpellingKey(terms: terms, extraTerms: extraTerms, lowercase: preserveLowercase, joins: joinSpokenIdentifiers)
        return Self.spellings.value(for: key) { PhraseReplacer(spellingRules(key), crossesLines: false) }.replacing(in: text, isCommonWord: isCommonWord)
    }

    /// `restoringTermSpellings`, then sound-alike spellings (`SoundAlikeSpelling`): the formatter's last step, and
    /// again on a model's cleanup, so it can't undo a dictionary spelling.
    func restoringSpellings(
        in text: String,
        options: DictationFormatter.Options,
        projectSymbols: [String],
        isCommonWord: (@Sendable (String) -> Bool)?
    ) -> String {
        let spelled = restoringTermSpellings(
            in: text,
            preserveLowercase: options.preserveLowercaseTerms,
            extraTerms: projectSymbols,
            joinSpokenIdentifiers: options.codeSymbols,
            isCommonWord: isCommonWord
        )
        return SoundAlikeSpelling.apply(
            cleanedTerms + projectSymbols,
            to: spelled,
            language: options.language,
            allowDistinctiveLowercaseTerms: options.preserveLowercaseTerms,
            isCommonWord: isCommonWord
        )
    }

    private struct SpellingKey: Equatable, Sendable {
        let terms: [String]
        let extraTerms: [String]
        let lowercase: Bool
        let joins: Bool
    }

    private static let spellings = LastBuilt<SpellingKey, PhraseReplacer>()

    /// Spoken forms of multi-part identifiers, longest first, then each term's own spelling, longest last: where
    /// two overlap ("T3", "T3 Code") the later one decides.
    private func spellingRules(_ key: SpellingKey) -> [PhraseReplacer.Rule] {
        var seen = Set<String>()
        var spoken: [(words: [String], term: String)] = []
        var exact: [PhraseReplacer.Rule] = []
        for (term, isExtra) in cleanedTerms.map({ ($0, false) }) + key.extraTerms.map({ ($0.trimmingCharacters(in: .whitespacesAndNewlines), true) }) {
            let lower = term.lowercased()
            guard !term.isEmpty, term != lower || (key.lowercase && !isExtra), seen.insert(lower).inserted else { continue }
            let readsAsEnglish = isExtra && (term.first(where: \.isLetter)?.isLowercase == true || term == term.uppercased())
            exact.append(.init(phrase: term, replacement: term, unlessCommonWord: readsAsEnglish))
            if key.joins, !readsAsEnglish, let words = ProjectVocabularyScanner.spokenWords(of: term) { spoken.append((words, term)) }
        }
        func length(_ words: [String]) -> Int { words.reduce(words.count - 1) { $0 + $1.count } }
        return spoken.sorted { ($0.words.count, length($0.words)) > ($1.words.count, length($1.words)) }
            .map { .init(phrase: $0.words.joined(separator: " "), replacement: $0.term) }
            + exact.sorted { $0.phrase.utf8.count < $1.phrase.utf8.count }
    }

    // MARK: Matching

    static func wordCount(_ phrase: String) -> Int {
        phrase.split(whereSeparator: \.isWhitespace).count
    }
}
