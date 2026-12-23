import Foundation

/// Deterministic, offline transcript cleanup for dictation (adapted from MIT-licensed
/// anomalyco/hex `TranscriptFormatter` and its spoken-formatting rules; see
/// THIRD_PARTY_NOTICES.md).
///
/// Pipeline, in order:
/// 1. Word replacements from the personal dictionary (`DictationVocabulary`), every style.
/// 2. Spoken symbols and counts ("john at gmail dot com", "test one, 2, 3"), and optionally
///    numbers said in words as digits — every style but Verbatim.
/// 3. The style's own rules: filler removal, spoken lists and punctuation, capitalization and
///    sentence endings (`DictationTextRules`).
/// 4. The dictionary's custom terms' spellings restored ("iphone" -> "iPhone"), since a style can
///    re-case a term at a sentence start.
///
/// Guardrails: text that already contains digits, URLs, e-mail addresses, code-like tokens
/// (`snake_case`, `camelCase`, paths) keeps them as written; only whole spoken words are rewritten.
public enum DictationFormatter {
    public struct Options: Codable, Equatable, Sendable {
        /// BCP 47 language of the transcript; nil is English.
        public var language: String?
        /// "new line", "bullet", "first … second …" become lines.
        public var formatsLists: Bool
        /// "comma", "question mark", "open quote" become marks.
        public var spokenPunctuation: Bool
        /// "twenty five" becomes "25" (English).
        public var numbersAsDigits: Bool
        /// Off, no line ends with a full stop (questions and exclamations keep theirs).
        public var endsWithPeriod: Bool
        /// Spoken code symbols and casing commands ("dash dash verbose" -> "--verbose",
        /// "main dot swift" -> "main.swift", "docs slash decisions dot md" -> "docs/decisions.md",
        /// "camel case foo bar" -> "fooBar"). On for prompt and terminal profiles.
        public var codeSymbols: Bool
        /// When true, all-lowercase personal dictionary terms ("kubectl", "swift") keep their
        /// lowercase spelling even at sentence starts.
        public var preserveLowercaseTerms: Bool

        public init(
            language: String? = nil,
            formatsLists: Bool = true,
            spokenPunctuation: Bool = true,
            numbersAsDigits: Bool = true,
            endsWithPeriod: Bool = true,
            codeSymbols: Bool = false,
            preserveLowercaseTerms: Bool = false
        ) {
            self.language = language
            self.formatsLists = formatsLists
            self.spokenPunctuation = spokenPunctuation
            self.numbersAsDigits = numbersAsDigits
            self.endsWithPeriod = endsWithPeriod
            self.codeSymbols = codeSymbols
            self.preserveLowercaseTerms = preserveLowercaseTerms
        }

        private enum CodingKeys: String, CodingKey {
            case language
            case formatsLists
            case spokenPunctuation
            case numbersAsDigits
            case endsWithPeriod
            case codeSymbols
            case preserveLowercaseTerms
        }

        /// Tolerant: older JSON without `codeSymbols` / `preserveLowercaseTerms` decodes cleanly.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            language = (try? container.decodeIfPresent(String.self, forKey: .language)) ?? nil
            formatsLists = ((try? container.decodeIfPresent(Bool.self, forKey: .formatsLists)) ?? nil) ?? true
            spokenPunctuation = ((try? container.decodeIfPresent(Bool.self, forKey: .spokenPunctuation)) ?? nil) ?? true
            numbersAsDigits = ((try? container.decodeIfPresent(Bool.self, forKey: .numbersAsDigits)) ?? nil) ?? true
            endsWithPeriod = ((try? container.decodeIfPresent(Bool.self, forKey: .endsWithPeriod)) ?? nil) ?? true
            codeSymbols = ((try? container.decodeIfPresent(Bool.self, forKey: .codeSymbols)) ?? nil) ?? false
            preserveLowercaseTerms = ((try? container.decodeIfPresent(Bool.self, forKey: .preserveLowercaseTerms)) ?? nil) ?? false
        }

        public static let standard = Options()
    }

    /// `raw` cleaned up in `style`, with `vocabulary`'s replacements and spellings applied.
    /// `projectSymbols` are multi-part identifiers from pinned project folders (separate budget
    /// from `DictationVocabulary.maxHints`). `isCommonWord` (optional) says whether a lowercase
    /// word is an ordinary dictionary word; sound-alike spelling (`SoundAlikeSpelling`) then never
    /// respells a common sentence opener as a name or a common word as a lowercase technical term.
    public static func format(
        _ raw: String,
        style: DictationStyle,
        vocabulary: DictationVocabulary = DictationVocabulary(),
        options: Options = .standard,
        projectSymbols: [String] = [],
        isCommonWord: (@Sendable (String) -> Bool)? = nil
    ) -> String {
        guard style != .verbatim else {
            // Verbatim keeps the model's tabs and indentation (`DictationTextRules.verbatim`).
            let kept = DictationTextRules.verbatim(raw)
            guard !kept.isEmpty else { return "" }
            return DictationTextRules.verbatim(vocabulary.applyingReplacements(to: kept))
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let replaced = vocabulary.applyingReplacements(to: trimmed)
        let symbols = SpokenCleanupRules.spokenSymbols(in: replaced, language: options.language)
        let counted = SpokenCleanupRules.spokenCounts(in: symbols, language: options.language)
        let numbered = options.numbersAsDigits
            ? SpokenNumbers.digits(in: counted, language: options.language, protectedTerms: vocabulary.recognitionHints)
            : counted
        let codeFormatted = options.codeSymbols
            ? SpokenCodeSymbols.format(numbered, language: options.language)
            : numbered
        let cleaned = SpokenCleanupRules.clean(codeFormatted, language: options.language)
        let styled = DictationTextRules.format(
            cleaned,
            style: style,
            language: options.language,
            lists: options.formatsLists,
            punctuation: options.spokenPunctuation,
            endsWithPeriod: options.endsWithPeriod,
            straightQuotes: options.codeSymbols
        )
        let spelled = vocabulary.restoringTermSpellings(
            in: styled,
            preserveLowercase: options.preserveLowercaseTerms,
            extraTerms: projectSymbols,
            joinSpokenIdentifiers: options.codeSymbols,
            isCommonWord: isCommonWord
        )
        return SoundAlikeSpelling.apply(
            vocabulary.cleanedTerms + projectSymbols,
            to: spelled,
            language: options.language,
            allowDistinctiveLowercaseTerms: options.preserveLowercaseTerms,
            isCommonWord: isCommonWord
        )
    }

    /// Re-enforces deterministic style invariants after an LLM cleanup pass (outside Edit Mode and
    /// `.verbatim`): strips spurious trailing periods when `!options.endsWithPeriod` or on short
    /// single-line `.casual` texts, and preserves a `.casual` lowercase sentence start when the
    /// deterministic formatter produced one.
    public static func enforcePostCleanupStyle(
        _ text: String,
        original: String,
        style: DictationStyle,
        options: Options
    ) -> String {
        guard style != .verbatim else { return text }
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return "" }

        if !options.endsWithPeriod {
            result = result
                .components(separatedBy: "\n")
                .map(DictationTextRules.droppingFinalFullStop)
                .joined(separator: "\n")
        } else if style == .casual, !result.contains("\n") {
            let sentenceEnds = result.filter { ".!?".contains($0) }.count
            if sentenceEnds <= 3 {
                result = DictationTextRules.droppingFinalFullStop(result)
            }
        }

        if style == .casual,
           let origFirst = original.first(where: \.isLetter), origFirst.isLowercase,
           let idx = result.firstIndex(where: \.isLetter), result[idx].isUppercase {
            // Preserve lowercase casual opener unless the word is an acronym or inner-caps proper noun.
            let nextIdx = result.index(after: idx)
            let wordRest = result[nextIdx...].prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" })
            let isBarePronounI = wordRest.isEmpty && result[idx] == "I"
            let hasUpperTail = wordRest.contains(where: \.isUppercase)
            if !hasUpperTail, isBarePronounI || !wordRest.isEmpty {
                let origWord = original.prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" }).lowercased()
                let candWord = (String(result[idx]) + String(wordRest)).lowercased()
                if origWord == candWord {
                    result.replaceSubrange(idx...idx, with: String(result[idx]).lowercased())
                }
            }
        }
        return result
    }

    /// `formatted` joined cleanly to the text around the cursor: one space between it and a
    /// word before it, a space before a following word, and (mid-sentence) a lowercase first
    /// word when `isWord` says the lowercase form is a dictionary word (while protecting code
    /// tokens and `protectedTerms`).
    public static func insertionText(
        for formatted: String,
        before: String?,
        after: String?,
        isWord: ((String) -> Bool)? = nil,
        protectedTerms: [String] = []
    ) -> String {
        DictationTextRules.insertionText(
            for: formatted,
            beforeContext: before,
            afterContext: after,
            isWord: isWord,
            protectedTerms: protectedTerms
        )
    }

    /// Whether text before the cursor leaves the next words at a sentence start.
    public static func startsSentence(after before: String?) -> Bool {
        DictationTextRules.startsSentence(after: before)
    }
}
