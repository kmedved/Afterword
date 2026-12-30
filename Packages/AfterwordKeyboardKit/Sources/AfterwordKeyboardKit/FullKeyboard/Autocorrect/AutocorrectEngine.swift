import UIKit

/// One slot in the 3-column suggestion strip above the keys.
struct KeyboardSuggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Left slot (`"typed"`): keeps the exact characters and teaches Afterword not to rewrite them.
        case keepLiteral
        /// Center slot: best replacement or completion (`autoReplace` highlights when Space will apply it).
        case primary(autoReplace: Bool)
        /// Right slot: runner-up completion or spelling guess.
        case secondary
        /// A word that can follow the one just finished. Only an explicit pick inserts it.
        case nextWord
        /// An emoji for the word just finished (Settings › Keyboard › Emoji), offered after a space,
        /// when the strip has no words to show.
        case emoji
        /// Another reading of the word just swiped (Settings › Keyboard › Swipe typing): tapping it
        /// puts it in that word's place.
        case swiped
        /// What you typed before autocorrect changed it, offered once the cursor is back at the
        /// end of the corrected words (delete takes only their space): tapping it puts it back.
        case revert
    }

    let displayText: String
    let replacement: String
    let kind: Kind

    var willAutoReplace: Bool {
        if case .primary(let auto) = kind { return auto }
        return false
    }
}

/// Cautious on-device suggestions and replace-on-space engine combining `UILexicon`,
/// deterministic contractions/transpositions, QWERTY-ranked `UITextChecker`, and `LearnedWordsStore`.
@MainActor
final class AutocorrectEngine {
    let checker: TextChecking
    let learnedWords: LearnedWordsStore
    /// Settings › Keyboard › Autocorrect. Off, only your text replacements still show in the
    /// strip and apply on space or a closing mark, as Apple's keyboard does with Auto-Correction
    /// off; a field that turns autocorrection off gets none, as there.
    var isEnabled = true
    private var lexiconShortcuts: [String: String] = [:] {
        didSet { shortcutWords = Set(lexiconShortcuts.values.map { $0.lowercased() }) }
    }
    /// What your text replacements put in, lowercased.
    private var shortcutWords: Set<String> = []
    /// Your `UILexicon` terms, then your vocabulary's words (`AutocorrectEngine+Vocabulary`).
    private(set) var lexiconTerms: [String] = [] {
        didSet { lexiconLower = lexiconTerms.map { $0.lowercased() }; lexiconWords = Set(lexiconLower) }
    }
    /// `lexiconTerms` lowercased, in order, and as a set: every keystroke looks words up in them.
    private var lexiconLower: [String] = []
    private(set) var lexiconWords: Set<String> = []
    private var systemLexiconTerms: [String] = []
    private(set) var vocabulary: [String] = []
    private(set) var vocabularyIndex = VocabularyIndex([])
    private(set) var suppressedInSession: Set<String> = []
    /// Learn how I type: typos you fixed the same way twice, and words you explicitly turned down.
    private(set) var learning = TypingLearning()
    private(set) var lastCorrection: AppliedCorrection?
    /// Set when the user manually backspaces the delimiter after `lastCorrection` or erases
    /// partway or all the way through `lastCorrection.corrected` (DEC-140): if they retype the
    /// original text, Space respects it; if they erased letters of `corrected` and type a variant,
    /// Space will not immediately re-apply `corrected`.
    private(set) var dismantledCorrection: AppliedCorrection?
    private var dismantledTypedAny = false
    private var dismantledErasedLetters = false
    private var dismantledLowestCount = 0
    /// One-shot replacement suppressed for the current `finishWord` after erasing letters of it.
    private var blockedDismantledReplacement: String?
    /// Whether the fix space would apply is autocorrect's own (`ownReplacement`), not a text
    /// replacement or a vocabulary spelling.
    private(set) var lastFixIsOwn = false
    /// Populated only while `recordsNeuralDiagnostic` is true (opt-in typing logs).
    private(set) var lastFixNeuralDiagnostic: TypingDecoder.NeuralDiagnostic?
    /// Experiment (Spatial autocorrect): reads the word's taps with a language model in place
    /// of `UITextChecker`'s one-edit guesses. Nil without a model. With one, the spelling
    /// dictionary gets the keyboard's own words too (`SystemTextChecker.ownWords`).
    var decoder: TypingDecoder? {
        didSet {
            guard oldValue?.model !== decoder?.model else { return }
            userWordsBuilt = nil
            guard let system = checker as? SystemTextChecker, let model = TypingDecoderModel.bundled else { return }
            system.ownWords = BundledWordList.valid.map { BundledOwnWords(model: model, list: $0) }
        }
    }
    /// The typing model's word list and word pairs: words the same letters spell with and
    /// without an apostrophe are chosen by the words around them (`contextChoice`). Nil without one.
    var contextModel: TypingDecoderModel?
    /// The letter keys for `decoder`, from the current layout.
    var decoderKeys: TypingDecoder.Keys?
    /// The centres Spatial autocorrect reads with Adaptive touch off (the stock ones, or
    /// moved by Learn how I type), while `decoderKeys` has its personal ones: what space puts
    /// in is a reading these also clear by the margin, else their own decision. Personal
    /// centres rank readings; they never make a correction the keyboard wouldn't without them.
    var decoderBaselineKeys: TypingDecoder.Keys?
    /// Unshifted geometric keycap centres (neither Adaptive touch nor Learn how I type offsets),
    /// used to tell precise deliberate taps from slipped border taps.
    var decoderGeometricKeys: TypingDecoder.Keys?
    /// Where each letter of the word being typed was tapped, one point per letter; nil when
    /// the keys don't know (the cursor moved, the text came from elsewhere).
    var decoderTaps: [CGPoint]?
    var beforeInput: String?
    /// The dictionary's guesses `spellingFix` asked for in this pass, kept for the strip's own
    /// list right after it (`rankedGuesses`): one question a keystroke, as before.
    var spellingGuesses: (token: String, guesses: [String])?
    /// Bumped whenever a source of your own words changes, so the decoder's copy is rebuilt.
    private var userWordsRevision = 0
    private var userWordsBuilt: (revision: Int, model: ObjectIdentifier)?
    /// Bumped whenever your own words change (Swipe typing rebuilds its lists then).
    var ownWordsRevision: Int { userWordsRevision }
    /// Words never suggested or corrected to.
    let offensiveWords = OffensiveWords.bundled
    /// Settings › Keyboard › Auto-capitalization. Off, a fix from the dictionary or Spatial
    /// autocorrect's model adds no capital you didn't type, as Apple's keyboard with
    /// Auto-Capitalization off: "i" stays "i", "im" becomes "i'm", "mary" stays "mary" and
    /// "mondya" becomes "monday". Your own spellings keep theirs (`isOwnSpelling`). On by default.
    var addsCapitals = true
    var preparedSuggestions: SuggestionSearch.Result?
    /// Labs › Smart context autocorrect: the neural typing model the decoder may read
    /// (`AutocorrectEngine+NeuralLM`). Nil, as while the switch is off, types as without it.
    var typingLM: (any TypingLMScoring)? {
        didSet {
            guard typingLM !== oldValue else { return }
            decoderCache = nil
        }
    }
    /// Whether the field being typed in is one that model may read at all
    /// (`FullKeyboardEngine.syncTypingLM`): never a password, code or address field.
    var typingLMReadsField = false
    /// Set only while opt-in typing logs record; off leaves decoder decisions free of diagnostic work.
    var recordsNeuralDiagnostic = false {
        didSet {
            guard recordsNeuralDiagnostic != oldValue else { return }
            decoderCache = nil
            lastFixNeuralDiagnostic = nil
        }
    }

    private var decoderCache: (before: String, taps: [CGPoint], neural: String?, decision: TypingDecoder.Decision?)?

    init(
        checker: TextChecking? = nil,
        learnedWords: LearnedWordsStore? = nil
    ) {
        self.checker = checker ?? SystemTextChecker()
        self.learnedWords = learnedWords ?? LearnedWordsStore()
    }

    /// Whether `candidate` may be suggested or corrected to: not an offensive word, nor an
    /// offensive two-word expression with `previous`, unless it is your own from `UILexicon` (a
    /// Contacts name, a text replacement), as Apple's keyboard offers those.
    func mayOffer(_ candidate: String, after previous: String? = nil) -> Bool {
        guard offensiveWords.blocks(candidate, after: previous) else { return true }
        let lower = candidate.lowercased()
        return lexiconWords.contains(lower) || shortcutWords.contains(lower)
    }

    /// `mayOffer` for a candidate in place of `token`, after the word before it.
    private func mayOffer(_ candidate: String, replacing token: String) -> Bool {
        mayOffer(candidate, after: Self.previousWord(beforeInput ?? "", token: token))
    }

    func loadLexicon(_ lexicon: UILexicon) {
        loadLexiconEntries(lexicon.entries.map { ($0.userInput, $0.documentText) })
    }

    func loadLexiconEntries(_ entries: [(userInput: String, documentText: String)]) {
        var shortcuts: [String: String] = [:]
        var terms: [String] = []
        for (input, output) in entries {
            let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedInput.isEmpty, !trimmedOutput.isEmpty else { continue }
            if trimmedInput.lowercased() != trimmedOutput.lowercased() {
                shortcuts[trimmedInput.lowercased()] = trimmedOutput
            } else {
                terms.append(trimmedOutput)
            }
        }
        lexiconShortcuts = shortcuts
        systemLexiconTerms = terms
        lexiconTerms = terms + vocabularyIndex.words
        userWordsRevision += 1
    }

    /// Afterword's vocabulary list for typing (`AutocorrectEngine+Vocabulary`).
    func setVocabulary(_ terms: [String]) {
        guard terms != vocabulary else { return }
        vocabulary = terms
        vocabularyIndex = VocabularyIndex(terms)
        lexiconTerms = systemLexiconTerms + vocabularyIndex.words
        userWordsRevision += 1
        decoderCache = nil
    }

    /// Your text replacement for `token`, cased as Apple's keyboard writes it (black box, iOS
    /// 27.2): a shortcut typed with a leading capital, yours or auto-capitalisation's ("Brb"),
    /// capitalises the replacement's first letter ("Be right back"); one typed in lowercase or
    /// all caps ("BRB") gets the replacement as stored, and stored capitals always stay
    /// ("mip" and "MIP" both give "My iPhone").
    private func shortcut(for token: String) -> String? {
        guard let stored = lexiconShortcuts[token.lowercased()] else { return nil }
        let letters = token.filter(\.isLetter)
        let leadingCapital = token.first?.isUppercase == true && (letters.count < 2 || letters != letters.uppercased())
        guard leadingCapital, let first = stored.first, first.isLowercase else { return stored }
        return first.uppercased() + stored.dropFirst()
    }

    /// Your text replacement whose shortcut ends `before`, as Apple's keyboard finds one
    /// (black box, iOS 27.2): a shortcut may hold digits and punctuation ("ad2", "s.o"), and may
    /// follow an opening bracket or a comma ("(myem", "hi,myem"), but never the end of a longer
    /// word ("xmyem"). The longest one wins. `typed` is the shortcut as typed, `replacement`
    /// cased as `shortcut(for:)` writes it. Nothing turns one off: Apple's keyboard applies a
    /// text replacement every time, however often you kept the shortcut.
    func textReplacement(before: String?) -> (typed: String, replacement: String)? {
        guard !lexiconShortcuts.isEmpty, let before, before.last.map({ !$0.isWhitespace }) == true else { return nil }
        let chunk = before.suffix(64).reversed().prefix { !$0.isWhitespace }.reversed()
        let joins: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "\u{2019}" }
        var start = chunk.startIndex
        while start < chunk.endIndex {
            let atBoundary = start == chunk.startIndex || !joins(chunk[chunk.index(before: start)]) || !joins(chunk[start])
            let typed = String(chunk[start...])
            if atBoundary, let replacement = shortcut(for: typed) {
                return (typed, replacement)
            }
            start = chunk.index(after: start)
        }
        return nil
    }

    func forgetCorrection() {
        lastCorrection = nil
        clearDismantledCorrection()
    }

    func clearDismantledCorrection() {
        dismantledCorrection = nil
        dismantledTypedAny = false
        dismantledErasedLetters = false
        dismantledLowestCount = 0
        blockedDismantledReplacement = nil
    }

    func recordAppliedCorrection(original: String, corrected: String, anchor: String, changes: [AppliedCorrection.Change]) {
        lastCorrection = AppliedCorrection(original: original, corrected: corrected, changes: changes, anchor: anchor)
        clearDismantledCorrection()
    }

    /// Records when Backspace strips the delimiter after `lastCorrection` or erases partway or all
    /// the way through `lastCorrection.corrected` (DEC-140).
    func noteDeleteAcrossCorrection(beforeDelete: String?, afterDelete: String?) {
        guard let lastCorrection,
              let before = beforeDelete,
              let after = afterDelete,
              let remainingBefore = lastCorrection.suffixAfterPrefix(in: before),
              let remainingAfter = lastCorrection.suffixAfterPrefix(in: after),
              remainingAfter.count < remainingBefore.count,
              remainingBefore.count <= lastCorrection.corrected.count + 2,
              lastCorrection.corrected.hasPrefix(remainingAfter),
              lastCorrection.corrected.hasPrefix(remainingBefore.prefix(lastCorrection.corrected.count))
        else { return }
        let erasedIntoWord = remainingAfter.count < lastCorrection.corrected.count
        if dismantledCorrection == lastCorrection {
            dismantledErasedLetters = dismantledErasedLetters || erasedIntoWord
            dismantledLowestCount = min(dismantledLowestCount, remainingAfter.count)
        } else {
            dismantledCorrection = lastCorrection
            dismantledErasedLetters = erasedIntoWord
            dismantledLowestCount = remainingAfter.count
        }
        dismantledTypedAny = false
        blockedDismantledReplacement = nil
    }

    /// True when the cursor sits exactly one trailing space before `dismantled.prefixAnchor`
    /// (a one-space backspace overshoot right after erasing the corrected word), including
    /// when a long field's host window trims the front of the text.
    private func isOneSpaceBeforeAnchor(_ before: String, of dismantled: AppliedCorrection) -> Bool {
        dismantled.prefixAnchor.count >= 2
            && dismantled.prefixAnchor.last == " "
            && !before.isEmpty
            && dismantled.suffixAfterPrefix(in: before + " ")?.isEmpty == true
    }

    /// Drops `dismantledCorrection` when the host moves the cursor away from its prefix or
    /// clears text typed since the erase (such as after Send), while keeping delayed echoes
    /// and a one-space overshoot right before `prefixAnchor`.
    func hostDidChange(beforeInput: String?) {
        guard let dismantled = dismantledCorrection else { return }
        let before = beforeInput ?? ""
        guard let typed = dismantled.suffixAfterPrefix(in: before) else {
            if isOneSpaceBeforeAnchor(before, of: dismantled) {
                return
            }
            return clearDismantledCorrection()
        }
        if typed.isEmpty, dismantledTypedAny {
            forgetCorrection()
        }
    }

    /// Whether `beforeInput` has retyped `dismantledCorrection.original` in full at its anchor.
    func isDismantledRetype(beforeInput: String?) -> Bool {
        guard let dismantled = dismantledCorrection,
              let typed = dismantled.suffixAfterPrefix(in: beforeInput ?? "") else { return false }
        if typed.count > dismantledLowestCount || !dismantled.corrected.hasPrefix(typed) {
            dismantledTypedAny = true
        }
        return typed.caseInsensitiveCompare(dismantled.original) == .orderedSame
    }

    /// Whether `replacement` is the exact correction whose letters the user just erased at this anchor.
    private func isBlockedDismantledReplacement(_ replacement: String, beforeInput: String?) -> Bool {
        guard let dismantled = dismantledCorrection,
              dismantledErasedLetters,
              dismantled.suffixAfterPrefix(in: beforeInput ?? "") != nil else { return false }
        return replacement.caseInsensitiveCompare(dismantled.corrected) == .orderedSame
    }

    /// Reads and clears the one-shot replacement blocked by `consumeDismantledRetype` when the user
    /// erased letters of a correction and typed a variant instead of the exact original word.
    func takeBlockedDismantledReplacement() -> String? {
        defer { blockedDismantledReplacement = nil }
        return blockedDismantledReplacement
    }

    #if !AFTERWORD_DISTRIBUTION
    /// Afterword (Training Capture): the dismantled autocorrection last erased and typed as some
    /// other word than what was typed before it. Read once with `takeHandFix()`.
    private var handFix: (original: String, corrected: String, typed: String)?

    func takeHandFix() -> (original: String, corrected: String, typed: String)? {
        defer { handFix = nil }
        return handFix
    }
    #endif

    /// Consumes `dismantledCorrection` once `beforeInput` finishes retyping its original text
    /// at the same anchor, suppressing the unwanted correction and returning its undone changes.
    @discardableResult
    func consumeDismantledRetype(beforeInput: String?) -> [AppliedCorrection.Change]? {
        blockedDismantledReplacement = nil
        guard let dismantled = dismantledCorrection else { return nil }
        let before = beforeInput ?? ""
        guard let typed = dismantled.suffixAfterPrefix(in: before), !typed.isEmpty else {
            if isOneSpaceBeforeAnchor(before, of: dismantled) {
                return nil
            }
            clearDismantledCorrection()
            return nil
        }
        dismantledTypedAny = true
        if typed.caseInsensitiveCompare(dismantled.original) == .orderedSame {
            clearDismantledCorrection()
            lastCorrection = nil
            for change in dismantled.changes {
                suppressAndKeep(change.from)
            }
            return dismantled.changes
        }
        if dismantled.original.count > typed.count,
           dismantled.original.lowercased().hasPrefix(typed.lowercased() + " ") {
            return nil
        }
        let erasedLetters = dismantledErasedLetters
        #if !AFTERWORD_DISTRIBUTION
        if erasedLetters, typed.caseInsensitiveCompare(dismantled.corrected) != .orderedSame {
            handFix = (dismantled.original, dismantled.corrected, String(typed))
        }
        #endif
        clearDismantledCorrection()
        if erasedLetters {
            blockedDismantledReplacement = dismantled.corrected
        }
        return nil
    }

    /// The latest autocorrection when the cursor is right after it (`AppliedCorrection.isAtEnd`).
    func revertibleCorrection(before: String?) -> AppliedCorrection? {
        guard let lastCorrection, lastCorrection.isAtEnd(of: before) else { return nil }
        return lastCorrection
    }

    /// Hands over what the journal learned.
    func applyLearning(_ learning: TypingLearning) {
        guard self.learning != learning else { return }
        self.learning = learning
        userWordsRevision += 1
        decoderCache = nil
    }

    func suppressAndKeep(_ word: String) {
        let lower = word.lowercased()
        suppressedInSession.insert(lower)
        let isKnown = lower.count == 2 && isKnownTwoLetterForKeep(lower)
        // "its" kept over "it's" stays for this session; for good it only leans the choice
        // (`TypingLearning.apostropheLean`), since you mean "it's" in other sentences.
        // Afterword: a word from the Private section is kept only for this session.
        if TypingLearning.apostropheKey(lower) == nil, !KeyboardPrivateField.isOn, learnedWords.recordExplicitKeep(word, isKnown: isKnown) {
            userWordsRevision += 1
        }
    }

    private func isKnownTwoLetterForKeep(_ lower: String) -> Bool {
        knowsAsTyped(lower) || hasTwoLetterNameEvidence(lower)
    }

    /// Your learned words changed (`AutocorrectEngine+OwnWords`): the decoder's copy, Swipe
    /// typing's are rebuilt before they are next read.
    func learnedWordsChanged() {
        userWordsRevision += 1
        decoderCache = nil
    }

    // MARK: - Predictions between words

    /// The empty field, or after a sentence's end and a space, or a new line.
    static func isSentenceStart(_ beforeInput: String?) -> Bool {
        guard let beforeInput else { return true }
        guard let last = beforeInput.last else { return true }
        if last.isNewline { return true }
        guard last == " " else { return false }
        var trimmed = Substring(beforeInput)
        while trimmed.last == " " { trimmed = trimmed.dropLast() }
        guard let written = trimmed.last else { return true }
        return written.isNewline || written == "." || written == "!" || written == "?"
    }

    /// Common sentence starters, capitalised only if always.
    static let sentenceStarters = ["I", "the", "I'm"]

    /// Marks after which a sentence goes on.
    static let midSentenceMarks: Set<Character> = [",", ";", ":", ")", "\"", "'", "\u{201D}", "\u{2019}", "\u{2014}"]

    /// Common first words of a clause, after a comma.
    static let clauseStarters = ["I", "but", "and"]
    /// The commonest words, for next-word slots the model can't fill.
    static let commonWords = ["the", "to", "and", "a", "I", "of"]

    /// Up to three distinct, allowed words as tap-only predictions, capitalized when shift
    /// would be on (never with Auto-capitalization off).
    private func predictions(_ words: [String], previous: String?, capitalized: Bool) -> [KeyboardSuggestion] {
        var out: [KeyboardSuggestion] = []
        for word in words where out.count < 3 {
            guard previous.map({ word.lowercased() != $0 }) ?? true, mayOffer(word, after: previous) else { continue }
            let text = capitalized && addsCapitals ? word.prefix(1).uppercased() + word.dropFirst() : word
            guard !out.contains(where: { $0.replacement.caseInsensitiveCompare(text) == .orderedSame }) else { continue }
            out.append(KeyboardSuggestion(displayText: text, replacement: text, kind: .nextWord))
        }
        return out
    }

    // MARK: - Suggestions & Replace-on-Space

    /// `capitalizesNext`: shift would turn itself on for the next letter (the start of a
    /// sentence, or every word in a Words field), so predictions start with a capital.
    func suggestions(
        beforeInput: String?,
        field: KeyboardFieldKind,
        autocorrectionType: UITextAutocorrectionType?,
        predictionModel: TypingDecoderModel? = nil,
        capitalizesNext: Bool = false
    ) -> [KeyboardSuggestion] {
        lastFixIsOwn = false
        spellingGuesses = nil
        guard field.takesWords, autocorrectionType != .no else { return [] }
        // Your text replacement shows as Apple's keyboard shows it ("myem": "myem", then the
        // address Space puts in), whatever the word's history.
        let replaced = textReplacement(before: beforeInput)
        let replacementOnly = replaced.map { typed, replacement in
            [
                KeyboardSuggestion(displayText: "“\(typed)”", replacement: typed, kind: .keepLiteral),
                KeyboardSuggestion(displayText: replacement, replacement: replacement, kind: .primary(autoReplace: true)),
            ]
        }
        // An empty field, or a new sentence (". ", "! ", "? ", a new line): three common
        // first words, as Apple's keyboard offers.
        if Self.isSentenceStart(beforeInput) {
            return predictions(Self.sentenceStarters, previous: nil, capitalized: capitalizesNext)
        }
        if let beforeInput, beforeInput.last == " " {
            let before = beforeInput.dropLast()
            // After a comma or other mid-sentence mark and a space: the neural model's next
            // words where it has them, else words that start a clause, as Apple's bar offers
            // there (not after a handle, a path, a number or a second space).
            if let mark = before.last, Self.midSentenceMarks.contains(mark) {
                let neural = neuralNextWords(after: beforeInput, previous: nil, model: predictionModel)
                return predictions(neural + Self.clauseStarters, previous: nil, capitalized: capitalizesNext)
            }
            guard let finished = Self.currentToken(in: String(before)) else { return [] }
            let previous = finished.lowercased()
            // The model's next words first, then the typing model's bigrams, then the
            // commonest words: no slot stays empty, and without the neural model the list is
            // exactly the typing model's own.
            var words = neuralNextWords(after: beforeInput, previous: previous, model: predictionModel)
            if let model = predictionModel {
                words += model.nextWords(after: previous, allowing: { mayOffer($0, after: previous) })
            }
            return predictions(words + Self.commonWords, previous: previous, capitalized: capitalizesNext)
        }
        guard let token = Self.currentToken(in: beforeInput) else { return replacementOnly ?? [] }
        // A shortcut with digits or punctuation ("ad2", "s.o"): only it.
        if let replaced, replaced.typed.count != token.count { return replacementOnly ?? [] }
        self.beforeInput = beforeInput

        let lower = token.lowercased()
        // Chat shorthand ("brb") and an autocorrection you just erased and retyped stay as typed.
        let allowAuto = !suppressedInSession.contains(lower)
            && !learning.rejected.contains(lower)
            && !learnedWords.contains(lower)
            && !Self.shorthandAllowlist.contains(lower)
            && !isDismantledRetype(beforeInput: beforeInput)

        // Autocorrect off: your text replacements only.
        var autoFix = replaced?.replacement ?? (allowAuto && isEnabled ? cautiousReplacement(for: token) : nil)
        if let candidate = autoFix, replaced == nil, isBlockedDismantledReplacement(candidate, beforeInput: beforeInput) {
            autoFix = nil
        }
        var pool: [String] = autoFix.map { [$0] } ?? []

        pool += candidates(for: token, autoFix: autoFix, limit: 2 - pool.count, model: predictionModel, corrects: isEnabled)

        pool = withoutAddedCapitals(pool, typed: token)
        let literal = KeyboardSuggestion(displayText: "“\(token)”", replacement: token, kind: .keepLiteral)
        // Nothing better than what you typed: the strip shows it once, not again in the centre.
        guard let first = pool.first else { return [literal] }
        let primary = KeyboardSuggestion(
            displayText: first,
            replacement: first,
            kind: .primary(autoReplace: autoFix != nil)
        )
        let secondary: KeyboardSuggestion? = if pool.count >= 2 {
            KeyboardSuggestion(displayText: pool[1], replacement: pool[1], kind: .secondary)
        } else {
            nil
        }
        return [literal, primary] + (secondary.map { [$0] } ?? [])
    }

    /// The strip's candidates for `token` after `autoFix` (already in the
    /// strip), at most `limit`: a learned fix or contraction space won't apply, Spatial
    /// autocorrect's other readings of your taps, spelling guesses for a word the dictionary
    /// doesn't know, then completions.
    ///
    /// `corrects` false (Autocorrect off): completions only, as Apple's keyboard with
    /// Auto-Correction off offers "Imagine" for "im" but not "I'm", and nothing for "teh" or
    /// "dont" (black box, iOS 27.2).
    private func candidates(
        for token: String, autoFix: String?, limit: Int, model: TypingDecoderModel?, corrects: Bool = true
    ) -> [String] {
        let lower = token.lowercased()
        var pool: [String] = autoFix.map { [$0] } ?? []
        let start = pool.count
        let end = start + max(0, limit)
        func has(_ item: String) -> Bool {
            pool.contains { $0.caseInsensitiveCompare(item) == .orderedSame }
        }

        if corrects, autoFix == nil {
            if let learned = learning.typos[lower], mayOffer(learned, replacing: token) {
                // A learned fix space won't apply (the typo is a real word, or you kept it) is still offered.
                pool.append(cased(learned, typed: token))
            } else if let suggested = Self.suggestOnlyContractions[lower] {
                pool.append(Self.matchCase(of: token, onto: suggested))
            }
        }
        // Your vocabulary's word that starts with what you typed, before the dictionary's.
        if pool.count < end, let term = vocabularyCompletion(for: token), !has(term) { pool.append(term) }

        // A short prefix is usually an unfinished word. Reserve a slot for its most likely
        // completion in this phrase without changing what space does to the literal.
        var predictions: [String] = []
        // A prefix of more than six letters is only completed once the neural model has the
        // word's boundary: its odds rerank the typing model's, which alone stops at six.
        let neural = neuralSnapshot(before: beforeInput, token: token)
        if pool.count < end, token.count <= (neural == nil ? 6 : 12), let model {
            let previous = Self.previousWord(beforeInput ?? "", token: token)
            predictions = (preparedSuggestions?.completions ?? model.completions(
                of: lower, after: previous, allowing: { mayOffer($0, after: previous) }, neural: neural
            ))
                .map { Self.matchCase(of: token, onto: stripSpelling(of: $0)) }
            if autoFix == nil, token.count <= 3, let first = predictions.first(where: { !has($0) }) { pool.append(first) }
        }

        // Spatial autocorrect's other readings of your taps.
        if corrects, let decision = decoderDecision(for: token) {
            for reading in decision.readings where pool.count < end && mayOffer(reading.text, replacing: token) {
                let text = cased(stripSpelling(of: reading.text), typed: token)
                if !has(text) {
                    pool.append(text)
                }
            }
        }

        // Spelling guesses for a word the dictionary doesn't know.
        if corrects && pool.count < end && token.count >= 2 {
            if !knowsAsTyped(token) {
                for guess in rankedGuesses(for: token) {
                    let fixed = cased(guess, typed: token)
                    if fixed.caseInsensitiveCompare(token) != .orderedSame, mayOffer(guess, replacing: token), !has(fixed) {
                        pool.append(fixed)
                    }
                    if pool.count >= end { break }
                }
            }
        }

        // Spatial near-misses for unknown words (never auto-replaced on space, strip-only).
        if corrects, pool.count < end, let decision = decoderDecision(for: token) {
            for reading in decision.nearMisses where pool.count < end && mayOffer(reading.text, replacing: token) {
                let text = cased(stripSpelling(of: reading.text), typed: token)
                if !has(text) {
                    pool.append(text)
                }
            }
        }

        // Completions of what you're typing, the likeliest first.
        for item in predictions where pool.count < end && !has(item) { pool.append(item) }
        if pool.count < end {
            for item in rankedCompletions(for: token) where item != token && !has(item) {
                pool.append(item)
                if pool.count >= end { break }
            }
        }
        return Array(pool.dropFirst(start).prefix(max(0, limit)))
    }

    /// Words that start with `token`, the likeliest first, cased like `token`.
    ///
    /// `UITextChecker` already lists completions most probable first (its documented order,
    /// and on iOS 27 plainly by frequency: "b" gives but, be, because), so that order is
    /// kept. Your own words from `UILexicon` (Contacts names, text replacements) come
    /// after the dictionary's, and a capitalised name comes last of all unless you typed a
    /// capital, so "th" offers "the" and "they", not a contact called Thompson.
    private func rankedCompletions(for token: String) -> [String] {
        let lower = token.lowercased()
        let typedCapital = token.first?.isUppercase == true
        let isName: (String) -> Bool = { $0.first?.isUppercase == true }
        var seen: Set<String> = [lower]
        var common: [String] = []
        var yours: [String] = []
        var names: [String] = []
        for rawItem in checker.completions(for: lower) {
            let item = SmartPunctuation.plain(rawItem)
            guard item.count > token.count, item.count <= token.count + 8,
                  mayOffer(item, replacing: token), seen.insert(item.lowercased()).inserted else { continue }
            if isName(item) && !typedCapital { names.append(item) } else { common.append(item) }
        }
        if lower.contains("'") {
            for contraction in Self.englishContractions
            where contraction.count > token.count && contraction.lowercased().hasPrefix(lower)
                && mayOffer(contraction, replacing: token) && seen.insert(contraction.lowercased()).inserted {
                common.append(contraction)
            }
        }
        for (term, low) in zip(lexiconTerms, lexiconLower)
        where low.hasPrefix(lower) && term.count > token.count && seen.insert(low).inserted {
            if isName(term) && !typedCapital { names.append(term) } else { yours.append(term) }
        }
        return (common + yours + names).map { cased($0, typed: token) }
    }

    /// Returns `(tokenToDelete, replacement)` only when cautious autocorrect is confident, or
    /// for a text replacement (with Autocorrect off too).
    func replacementOnSpace(
        beforeInput: String?,
        field: KeyboardFieldKind,
        autocorrectionType: UITextAutocorrectionType?
    ) -> (original: String, replacement: String)? {
        lastFixIsOwn = false
        lastFixNeuralDiagnostic = nil
        guard field.takesWords, autocorrectionType != .no else { return nil }
        // Your own text replacement comes first, as on Apple's keyboard: before the chat
        // shorthand Afterword leaves alone ("brb"), with Autocorrect off or no dictionary, and
        // however often you kept the shortcut.
        if let replaced = textReplacement(before: beforeInput) ?? pronounCapital(before: beforeInput) { return (replaced.typed, replaced.replacement) }
        guard let token = Self.currentToken(in: beforeInput) else { return nil }
        self.beforeInput = beforeInput
        if consumeDismantledRetype(beforeInput: beforeInput) != nil {
            return nil
        }
        let lower = token.lowercased()
        guard !suppressedInSession.contains(lower),
              !learning.rejected.contains(lower),
              !learnedWords.contains(lower) else { return nil }
        guard isEnabled, !Self.shorthandAllowlist.contains(lower) else { return nil }
        guard let fix = cautiousReplacement(for: token) else { return nil }
        return (token, fix)
    }

    /// What space puts in place of `token`, if anything.
    func cautiousReplacement(for token: String) -> String? {
        lastFixNeuralDiagnostic = nil
        lastFixIsOwn = false
        if let shortcut = shortcut(for: token) { return shortcut }
        if let term = vocabularyTerm(for: token), !isOrdinaryPhraseWord(token) {
            return Self.vocabularySpelling(of: token, as: term)
        }
        lastFixIsOwn = true
        return ownReplacement(for: token)
    }

    /// Whether `token` is a word as typed: the dictionary's, one of your
    /// own (`UILexicon`, explicitly kept) or chat shorthand. A name it knows only capitalised
    /// doesn't count ("paris"), and a two-letter title-case token ("Js", "Jt") needs evidence
    /// beyond `UITextChecker`'s title-case answer (`hasTwoLetterNameEvidence`).
    func knowsAsTyped(_ token: String) -> Bool {
        let lower = token.lowercased()
        if Self.shorthandAllowlist.contains(lower) || learnedWords.contains(lower)
            || lexiconWords.contains(lower) {
            return true
        }
        guard checker.isWordValid(token) else { return false }
        if isTitleCaseTwoLetter(token), !checker.isWordValid(lower), !hasTwoLetterNameEvidence(lower) {
            return false
        }
        return true
    }

    /// About the 2,000 commonest words (-ln P at most 10 nats).
    static let commonWordCost = 10.0

    /// `cautiousReplacement` after your text replacements and vocabulary.
    func ownReplacement(for token: String) -> String? {
        let lower = token.lowercased()
        // 1. Explicit iOS Text Replacement (`omw` -> `On my way!`).
        if let shortcut = shortcut(for: token) {
            return shortcut
        }
        // A word that may not be offered, typed in full, is a word you meant: never corrected
        // into another (as on Android: an expression's second word after its first too).
        if offensiveWords.blocks(lower, after: Self.previousWord(beforeInput ?? "", token: token)) {
            return nil
        }
        // A typo you fixed the same way at least twice (Learn how I type), unless what you
        // typed is a real word: then it is only suggested.
        if let learned = learning.typos[lower], mayOffer(learned, replacing: token), !checker.isWordValid(token) {
            return cased(learned, typed: token)
        }
        // Leave ALL-CAPS acronyms (`API`, `PR`, `NYC`) alone unless matched in `UILexicon` above,
        // except unambiguous all-caps contractions/typos of 3+ letters (`DONT` -> `DON'T`, `TEH` -> `THE`).
        let isAllCaps = token.count >= 2 && token == token.uppercased() && token != token.lowercased()
        // Leave camelCase / PascalCase identifiers (`DictateKey`, `iOS`) alone.
        let hasInternalCaps = token.dropFirst().contains(where: \.isUppercase) && !isAllCaps
        if hasInternalCaps { return properNameSplit(token, before: beforeInput ?? token) }

        // A word the same letters spell with an apostrophe ("id", "I'd"), chosen by the word
        // before when it says so clearly ("yes id" -> "yes I'd", "the id" stays). The next
        // word may still revise it (`revision(of:before:next:)`).
        if !isAllCaps, !token.contains("'"), let choice = contextChoice(
            for: token, previous: Self.previousWord(beforeInput ?? "", token: token), next: nil,
            startsSentence: Self.startsSentence(before: beforeInput ?? "", token: token)
        ), mayOffer(choice, replacing: token) {
            return withoutAddedCapitals(choice, typed: token)
        }

        // 2. Deterministic contractions and common QWERTY transpositions.
        if let fixed = Self.unambiguousFixes[lower] {
            if isAllCaps && token.count < 3 { return nil }
            return withoutAddedCapitals(Self.matchCase(of: token, onto: fixed), typed: token)
        }

        if isAllCaps { return nil }

        if let possessive = properNamePossessive(token) { return possessive }
        // With no spatial evidence of a slip, an unknown title-case name is intentional.
        // Deterministic spelling fixes and explicit Shift/possessive evidence above still work.
        if token.first?.isUppercase == true, !knowsAsTyped(token),
           let keys = decoderBaselineKeys ?? decoderKeys,
           let taps = decoderTaps, TypingDecoder.areCentered(taps, on: token, keys: keys) {
            return addsCapitals ? nounCapitalised(for: token) : nil
        }

        // Spatial autocorrect, when on, decides alone: your taps, the word before, and a margin.
        if let decision = decoderDecision(for: token) {
            if let replacement = decision.replacement, mayOffer(replacement, replacing: token) {
                // A precise initial letter may be an identifier's prefix, not an accidental
                // insertion. Preserve it rather than deleting it to make a familiar word.
                if replacement == String(token.dropFirst()), !knowsAsTyped(token),
                   let keys = decoderBaselineKeys ?? decoderKeys, let taps = decoderTaps,
                   TypingDecoder.areCentered(taps, on: token, keys: keys) { return nil }
                var cased = self.cased(replacement, typed: token)
                // A missed space after English "i" ("iwant") gives "I want", as "i" alone does.
                if cased.contains(" ") {
                    cased = cased.split(separator: " ").map { $0 == "i" ? "I" : String($0) }.joined(separator: " ")
                }
                // The model is lowercase throughout: a corrected word the
                // dictionary knows only capitalised ("mray" -> "Mary"), or that the model spells its own way ("chatgtp" -> "ChatGPT") takes
                // it, as the no-replacement path does below. One word only: a split reading keeps
                // its second word as read.
                if addsCapitals, !cased.contains(" ") {
                    cased = nounCapitalised(for: cased) ?? cased
                }
                if recordsNeuralDiagnostic { lastFixNeuralDiagnostic = decision.neuralDiagnostic }
                return withoutAddedCapitals(cased, typed: token)
            }
            // Nothing on these keys reads as a word at all: a misspelling typed as it was
            // meant is the dictionary's to name (`spellingFix`: "independant" -> "independent").
            if decision.readings.isEmpty, let spelled = spellingFix(for: token) {
                return withoutAddedCapitals(spelled, typed: token)
            }
            // Afterword: guarded same-length UITextChecker fallback for unresolved 4–12 letter
            // words (`pelow` -> `below`, `grammer` -> `grammar`) when spatial readings are empty.
            if decision.readings.isEmpty,
               let fallback = afterwordShortWordSpellFallback(for: token) {
                return withoutAddedCapitals(fallback, typed: token)
            }
            // A word the model knows lowercase that the dictionary knows only capitalised
            // (a name, day or place), typed in lowercase, is capitalised as the dictionary path
            // does ("mary" -> "Mary"), unless Auto-capitalization is off.
            return addsCapitals ? nounCapitalised(for: token) : nil
        }

        // 3. A two-letter non-word one neighbouring key from a very common two-letter word
        // ("tk" -> "to"); `UITextChecker` guesses skip two letters.
        if token.count == 2, !token.contains("'"), let fix = commonTwoLetterFix(for: lower),
           !checker.isWordValid(token) {
            return Self.matchCase(of: token, onto: fix)
        }

        // 4. Single-edit `UITextChecker` typo on words of 3+ characters, never rewriting valid words
        // ("dom't" -> "don't").
        guard token.count >= 3, !token.hasSuffix("'") else { return nil }
        guard !checker.isWordValid(token),
              !checker.isWordValid(token.replacingOccurrences(of: "'", with: SmartPunctuation.apostrophe)) else { return nil }

        var bestGuess: String?
        var bestScore = Double.greatestFiniteMagnitude
        let strippedLower = lower.replacingOccurrences(of: "'", with: "")
        let guesses = checker.guesses(for: token)
        for (rank, checkerGuess) in guesses.prefix(8).enumerated() {
            guard let rawGuess = usableGuess(checkerGuess, typed: token, among: guesses),
                  !token.contains("'") || rawGuess.contains("'"),
                  mayOffer(rawGuess, replacing: token) else { continue }
            let normalizedGuess = rawGuess.replacingOccurrences(of: "'", with: "").lowercased()
            guard let editCost = Self.singleEditKeyboardCost(from: strippedLower, to: normalizedGuess) else { continue }
            let totalScore = editCost + Double(rank) * 0.08
            if totalScore < bestScore {
                bestScore = totalScore
                bestGuess = rawGuess
            }
        }
        guard let bestGuess, bestScore <= 1.35 else { return nil }
        return withoutAddedCapitals(cased(bestGuess, typed: token), typed: token)
    }

    /// `candidate` cased as `token` was typed (`matchCase`), less a capital it only has
    /// from where it was learned (`withoutStrayCapital`).
    func cased(_ candidate: String, typed token: String) -> String {
        withoutStrayCapital(Self.matchCase(of: token, onto: candidate), typed: token)
    }

    /// `fix` for `token` as autocorrect puts it in: with `addsCapitals` off and nothing
    /// typed in capitals, all lowercase unless it is your own spelling; nil when that leaves
    /// just what you typed ("i").
    func withoutAddedCapitals(_ fix: String, typed token: String) -> String? {
        guard !addsCapitals, !token.contains(where: \.isUppercase), !isOwnSpelling(fix) else { return fix }
        let lowered = fix.lowercased()
        return lowered == token ? nil : lowered
    }

    /// Whether `word`, capitals and all, is one of your own spellings: a Contacts name or
    /// other `UILexicon` term, a text replacement's output, a word you explicitly kept, or a fix
    /// Afterword learned from you. Auto-capitalization off leaves their capitals alone, except a
    /// capital that `withoutStrayCapital` drops: a Contacts name or learned fix that is also a
    /// common word ("Will", "World") stays lowercase mid-sentence either way.
    func isOwnSpelling(_ word: String) -> Bool {
        lexiconShortcuts.values.contains(word)
            || ((lexiconTerms.contains(word) || learning.typos.values.contains(word) || learnedWords.words.contains(word))
                && withoutStrayCapital(word, typed: "") == word)
    }

    /// The very common two-letter word (`commonTwoLetterWords`, commonest first) one neighbouring key or one swap away from `lower`, if any.
    private func commonTwoLetterFix(for lower: String) -> String? {
        var best: (word: String, cost: Double)?
        for word in KeyboardLanguage.commonTwoLetterWords {
            guard let cost = Self.singleEditKeyboardCost(from: lower, to: word),
                  cost > 0, cost <= 0.65 else { continue }
            if best == nil || cost < best!.cost { best = (word, cost) }
        }
        return best?.word
    }

    /// What spatial autocorrect makes of `token`'s taps, or nil when it doesn't apply: no
    /// model, an apostrophe or one letter typed, a letter the model lacks, or taps that don't
    /// match the word.
    func decoderDecision(for token: String) -> TypingDecoder.Decision? {
        if let preparedSuggestions { return preparedSuggestions.decision }
        syncUserWords()
        guard decoder != nil, decoderKeys != nil, let taps = decoderTaps,
              token.count >= 2, taps.count == token.count, !token.contains("'") else { return nil }
        let before = beforeInput ?? ""
        let neural = neuralSnapshot(before: before, token: token)?.contextKey
        if let cache = decoderCache, cache.before == before, cache.taps == taps,
           cache.neural == neural { return cache.decision }
        let search = suggestionSearch(token: token, before: before, predictionModel: nil)
        #if !AFTERWORD_DISTRIBUTION
        // Afterword (CBT-177): what the typing log keeps of a finished word (the strip's own
        // searches, a key at a time, come prepared and skip this).
        var logged = search
        if recordsNeuralDiagnostic { logged.decoder?.candidateDepth = TypingDecoder.loggedCandidates }
        let decision = logged.decide(valid: search.valid)
        #else
        let decision = search.decide(valid: search.valid)
        #endif
        decoderCache = (before, taps, search.decoder?.neural?.contextKey, decision)
        return decision
    }

    /// Capture UIKit/user state before crossing the worker boundary. The worker only reads
    /// value snapshots and immutable mmap models.
    /// Maximum normalised distance from each key's geometric centre for an unknown two-letter
    /// token's taps to count as precise deliberate hits (keeps the real-word 7-nat wall without
    /// adding a stray title-case capital). Measured on 50 two-letter abbreviations + en/es/fr gates.
    static let preciseTwoLetterMaxPitch = 0.25

    func suggestionSearch(token: String, before: String?, predictionModel: TypingDecoderModel?) -> SuggestionSearch {
        syncUserWords()
        let known = knowsAsTyped(token) || properNoun(for: token) != nil
        let taps = decoderTaps ?? []
        let geometric = decoderGeometricKeys ?? decoderBaselineKeys ?? decoderKeys
        let preciseUnknownTwoLetter = !known && token.count == 2
            && geometric.map { TypingDecoder.arePrecise(taps, on: token, keys: $0, maxPitch: Self.preciseTwoLetterMaxPitch) } == true
        var search = SuggestionSearch(
            decoder: decoder, keys: decoderKeys, baseline: decoderBaselineKeys, taps: taps,
            token: token, previous: Self.previousWord(before ?? "", token: token),
            valid: known || preciseUnknownTwoLetter,
            vocabularySpellings: vocabularyIndex.spellings,
            model: predictionModel,
            neural: neuralSnapshot(before: before, token: token),
            offensive: offensiveWords, lexiconWords: lexiconWords, shortcutWords: shortcutWords
        )
        search.decoder?.neural = search.neural
        search.decoder?.recordsNeuralDiagnostic = recordsNeuralDiagnostic
        if preciseUnknownTwoLetter, let validMargin = search.decoder?.parameters.validMargin {
            search.decoder?.parameters.validMargin = max(validMargin, 8.0)
        }
        if token.first?.isLowercase == true {
            search.decoder?.properNouns = BundledWordList.names
        }
        return search
    }

    /// `token` capitalised when it is all lowercase and the dictionary knows it only that way
    /// (a name, day or place: "mary" -> "Mary", "monday" -> "Monday"), else nil. Two-letter tokens need evidence beyond `UITextChecker`'s
    /// title-case answer (`hasTwoLetterNameEvidence`), because UIKit accepts arbitrary
    /// capitalised two-letter pairs ("Js", "Jt", "Jn").
    func properNoun(for token: String) -> String? {
        guard token.count >= 2, token == token.lowercased(), let first = token.first else { return nil }
        let capitalised = first.uppercased() + token.dropFirst()
        guard checker.isWordValid(capitalised), !checker.isWordValid(token) else { return nil }
        if token.count == 2, !hasTwoLetterNameEvidence(token) { return nil }
        return capitalised
    }

    private func isTitleCaseTwoLetter(_ token: String) -> Bool {
        guard token.count == 2, let first = token.first, let second = token.last else { return false }
        return first.isUppercase && second.isLowercase
    }

    /// Evidence that a two-letter lowercase token is a real word or name beyond
    /// `UITextChecker`'s title-case validity check: the typing model, `en.names`, or your own terms.
    func hasTwoLetterNameEvidence(_ lower: String) -> Bool {
        if let model = contextModel ?? decoder?.model,
           model.index(of: lower) != nil || modelSpelling(of: lower) != nil {
            return true
        }
        if BundledWordList.names?.contains(lower) == true { return true }
        return learnedWords.contains(lower)
            || vocabularyTerm(for: lower) != nil
            || lexiconWords.contains(lower)
            || lexiconShortcuts[lower] != nil || shortcutWords.contains(lower)
    }

    /// `word` as the model spells it with capitals, or as a proper noun, else nil.
    private func nounCapitalised(for word: String) -> String? {
        modelSpelling(of: word) ?? properNoun(for: word)
    }

    /// One word in place of `first`, a space tapped near the letter row's edge (`space`) and
    /// the word being finished (`decoderTaps`), when Spatial autocorrect reads the space as a
    /// letter ("deli ate" -> "delicate"); nil to keep both. `before` is the text up to the
    /// end of `first`. `first` and `firstTaps` are as you typed them.
    /// `standing` is the first word as it now reads in the field, when autocorrect changed it
    /// ("I'm" for "im", "work" for "wor"): the word before it is read from that. When
    /// `standingIsTyped` (the fix kept the typed letters: "im" -> "I'm"), it also decides
    /// whether the first word is a word, so two words never join ("I'm proving").
    func merge(
        first: String, firstTaps: [CGPoint], space: CGPoint, second: String, before: String,
        standing: String? = nil, standingIsTyped: Bool = false
    ) -> String? {
        // Adaptive touch's personal centres never join words: the centres read without it decide.
        guard isEnabled, let decoder, let keys = decoderBaselineKeys ?? decoderKeys, let taps = decoderTaps,
              !first.contains("'"), !second.contains("'") else { return nil }
        for word in [first, second] {
            let lower = word.lowercased()
            if suppressedInSession.contains(lower) || learning.rejected.contains(lower) || learnedWords.contains(lower)
                || Self.shorthandAllowlist.contains(lower) || lexiconWords.contains(lower)
                || vocabularyTerm(for: word) != nil {
                return nil
            }
        }
        let previous = Self.previousWord(before, token: standing ?? first)
        // A first word autocorrect made a word of its letters ("im" -> "I'm") is one: two words
        // never join. A fragment it lengthened or cut ("wor" -> "work") may still rejoin.
        let firstIsValid = knowsAsTyped(first) || (standingIsTyped && standing.map { knowsAsTyped($0) } == true)
        guard let merged = decoder.merge(
            first: first, firstTaps: firstTaps, space: space, second: second, secondTaps: taps,
            previous: previous, firstIsValid: firstIsValid, secondIsValid: knowsAsTyped(second), keys: keys
        ), mayOffer(merged, after: previous) else { return nil }
        // What was typed has the space in it: a rejoined word ("beau tiful" -> "beautiful") is
        // a change even though it's the same letters (CBT-36).
        return withoutAddedCapitals(Self.matchCase(of: first, onto: merged), typed: first + " " + second)
    }

    /// Your own words for Swipe typing: Contacts names and other `UILexicon` terms, one-word
    /// text replacements, and words you explicitly kept that may be offered.
    var ownWords: [String] {
        lexiconTerms + lexiconShortcuts.values.filter { !$0.contains(" ") }
            + learnedWords.words.filter { mayOffer($0) }
    }

    /// The English contractions Afterword corrects to or offers ("I'm", "don't", "we'll"), which
    /// Swipe typing reads as common words.
    static let englishContractions: [String] = Set(
        unambiguousFixes.values.filter { $0.contains("'") } + suggestOnlyContractions.values
    ).sorted()

    /// Gives the decoder your own words: Contacts names and other `UILexicon` terms, the
    /// one-word outputs of text replacements, words you explicitly kept, and typo fixes Afterword
    /// learned. Rebuilt only when one of them, or the model, changed.
    ///
    /// Also hands it the words never to offer (`OffensiveWords`). Words Afterword learned are left
    /// out when offensive; your `UILexicon` words never are.
    private func syncUserWords() {
        guard let model = decoder?.model else { return }
        let id = ObjectIdentifier(model)
        if let built = userWordsBuilt, built.revision == userWordsRevision, built.model == id { return }
        let learned = (learnedWords.words + Array(learning.typos.values)).filter { mayOffer($0) }
        let words = lexiconTerms + Array(lexiconShortcuts.values) + learned
        decoder?.userWords = TypingDecoder.UserWords(words, model: model)
        decoder?.neverSuggest = TypingDecoder.NeverSuggest(offensiveWords.entries, model: model)
        userWordsBuilt = (userWordsRevision, id)
        decoderCache = nil
    }

    /// A `UITextChecker` guess as autocorrect and the strip may use it, or nil. A guess adds
    /// no character you didn't type but letters and a contraction's apostrophe (never "t.b."
    /// for "tb"). One that splits what you typed into two words ("up-to" or "up to" for
    /// "upto") is used only as two words with a space, never hyphenated, and only when its
    /// letters are exactly yours (a missed space), both parts are words, and the checker
    /// offers the spaced form itself.
    func usableGuess(_ guess: String, typed token: String, among guesses: [String]) -> String? {
        let plainGuess = SmartPunctuation.plain(guess)
        let isSeparator: (Character) -> Bool = { $0 == " " || $0 == "-" }
        guard plainGuess.contains(where: isSeparator) else {
            let typed = Set(token)
            let addsOnlyLetters = plainGuess.allSatisfy { $0.isLetter || $0 == "'" || typed.contains($0) }
            return addsOnlyLetters ? plainGuess : nil
        }
        let parts = guess.split(separator: " ", omittingEmptySubsequences: false)
            .flatMap { $0.split(separator: "-", omittingEmptySubsequences: false) }
            .map(String.init)
        guard parts.count == 2,
              parts.joined().lowercased() == token.lowercased(),
              parts.allSatisfy({ isSplitWord($0) })
        else { return nil }
        let spaced = parts.joined(separator: " ")
        guard guesses.contains(where: { $0.caseInsensitiveCompare(spaced) == .orderedSame }) else { return nil }
        return spaced
    }

    /// One half of a split guess: a word of two or more letters the dictionary knows, or
    /// English "a" and "I" (`UITextChecker` accepts every single letter as a word).
    private func isSplitWord(_ part: String) -> Bool {
        guard !part.isEmpty, part.allSatisfy(\.isLetter) else { return false }
        if part.count == 1 {
            return (part.lowercased() == "a" || part.lowercased() == "i")
        }
        return checker.isWordValid(part)
    }

    private func rankedGuesses(for token: String) -> [String] {
        let lower = token.lowercased()
        let strippedLower = lower.replacingOccurrences(of: "'", with: "")
        let requiresApostrophe = token.contains("'")
        let guesses = spellingGuesses.flatMap { $0.token == token ? $0.guesses : nil } ?? checker.guesses(for: token)
        return guesses
            .compactMap { usableGuess($0, typed: token, among: guesses) }
            .filter { !requiresApostrophe || $0.contains("'") }
            .prefix(8)
            .enumerated()
            .sorted { a, b in
                let costA = Self.singleEditKeyboardCost(
                    from: strippedLower,
                    to: a.element.replacingOccurrences(of: "'", with: "").lowercased()
                ) ?? (2.0 + Double(abs(a.element.count - token.count)) * 0.3)
                let costB = Self.singleEditKeyboardCost(
                    from: strippedLower,
                    to: b.element.replacingOccurrences(of: "'", with: "").lowercased()
                ) ?? (2.0 + Double(abs(b.element.count - token.count)) * 0.3)
                return (costA + Double(a.offset) * 0.08) < (costB + Double(b.offset) * 0.08)
            }
            .map(\.element)
    }
}
