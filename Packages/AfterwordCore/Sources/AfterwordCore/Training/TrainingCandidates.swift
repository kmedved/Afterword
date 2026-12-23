#if !AFTERWORD_DISTRIBUTION
import Foundation

/// A kept record a report or proposal was built from: it may not outlive it.
public struct TrainingSourceRef: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case dictation, typing
    }

    public var kind: Kind
    public var deviceID: String
    public var id: String
    public var capturedAt: Double

    public init(kind: Kind = .dictation, deviceID: String, id: String, capturedAt: Double) {
        self.kind = kind
        self.deviceID = deviceID
        self.id = id
        self.capturedAt = capturedAt
    }
}

/// How a proposal fared on one suite: cases it moved closer to what was wanted, and cases it
/// moved further away.
public struct TrainingScore: Codable, Equatable, Sendable {
    public var cases = 0
    public var fixes = 0
    public var breaks = 0

    public init(cases: Int = 0, fixes: Int = 0, breaks: Int = 0) {
        self.cases = cases
        self.fixes = fixes
        self.breaks = breaks
    }
}

/// A proposed fix. Nothing applies it: the report lists it with its score for the owner to try.
public struct TrainingCandidate: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// A personal dictionary replacement (`DictationReplacement`).
        case replacement
        /// A personal dictionary term, respelled by `SoundAlikeSpelling`.
        case dictionaryTerm
        /// A cleanup rule: remove this hesitation.
        case removeFiller
        /// A cleanup change: leave this cleanup engine's output as formatted (its prompt or rules
        /// removed words the user put back).
        case skipCleanup
        /// A typing change: stop autocorrecting this word to that one.
        case keepTypedWord
        /// An engine change: this engine's transcript, compared with what was used.
        case engine
    }

    public var id: String
    public var kind: Kind
    public var title: String
    public var from: String?
    public var to: String?
    public var source: String?
    /// How many times the miss behind it was seen in the window.
    public var seen: Int
    public var fixes: Int
    public var breaks: Int
    public var suites: [String: TrainingScore]
    /// Every word it would change is an ordinary word: expect it to fire where it shouldn't.
    public var commonWords: Bool
    public var sources: [TrainingSourceRef]

    /// Fixes minus breaks.
    public var net: Int { fixes - breaks }
}

/// One scoring case: `input` is what the pipeline produced, `expected` what was wanted.
public struct TrainingScoringCase: Sendable, Equatable {
    public var suite: String
    public var input: String
    public var expected: String

    public init(suite: String, input: String, expected: String) {
        self.suite = suite
        self.input = input
        self.expected = expected
    }
}

/// A dictation as the analysis sees it.
public struct TrainingAnalyzedDictation: Sendable {
    public var deviceID: String
    public var record: TrainingDictationRecord
    public var outcome: TrainingOutcomeRecord?
    public var references: TrainingReferenceTranscripts?
    public var attribution: TrainingAttribution
    /// Seconds of digital silence inside the clip (`TrainingClipHealth.internalSilence`).
    public var gapSeconds: Double?
    /// What a listener heard in the clip, blind (`TrainingListening`).
    public var listening: TrainingListening?
    /// The microphone it sounds like (`TrainingClipHealth.microphone`).
    public var microphone: String?
    /// The clip's 10.7 kHz cliff in dB: the keyboard's own measure when it recorded one, else the
    /// hub's (`TrainingClipHealth.callBandDropDB`).
    public var callBandDropDB: Double?

    public init(
        deviceID: String,
        record: TrainingDictationRecord,
        outcome: TrainingOutcomeRecord?,
        references: TrainingReferenceTranscripts?,
        attribution: TrainingAttribution,
        gapSeconds: Double? = nil,
        listening: TrainingListening? = nil,
        microphone: String? = nil,
        callBandDropDB: Double? = nil
    ) {
        self.deviceID = deviceID
        self.record = record
        self.outcome = outcome
        self.references = references
        self.attribution = attribution
        self.gapSeconds = gapSeconds
        self.listening = listening
        self.microphone = microphone
        self.callBandDropDB = callBandDropDB ?? record.callBandDropDB
    }

    public var ref: TrainingSourceRef { TrainingSourceRef(deviceID: deviceID, id: record.id, capturedAt: record.capturedAt) }
    public var inserted: String { record.insertedText ?? record.cleanedText ?? record.formattedText ?? record.rawText }

    /// What it should have been, when the owner showed it: their edit, or the text they kept
    /// (unless the Studio's engines agree it was misheard: kept is not proof it was right).
    public var expected: String? {
        switch attribution.outcome {
        case .edited: outcome?.finalText
        case .unchanged: attribution.inferred ? nil : inserted
        default: nil
        }
    }
}

/// A typing record with the device it came from.
public struct TrainingAnalyzedTyping: Sendable {
    public var deviceID: String
    public var record: TrainingTypingRecord

    public init(deviceID: String, record: TrainingTypingRecord) {
        self.deviceID = deviceID
        self.record = record
    }
}

/// Builds and scores proposals ("fixes N / breaks M").
public enum TrainingCandidates {
    public static let editsSuite = "your-edits"
    public static let acceptedSuite = "your-accepted"
    public static let fixturesSuite = "test-cases"
    public static let g2Suite = "g2-bench"
    public static let dictationsSuite = "your-dictations"
    public static let typingSuite = "your-typing"

    /// The text suites every text proposal runs against: the owner's edits (what they changed it
    /// to), the dictations they kept as typed (which must stay as they are), the approved test
    /// cases, and the G2 bench's reference sentences (which must stay as they are).
    public static func corpus(
        dictations: [TrainingAnalyzedDictation],
        fixtures: [TrainingFixture],
        benchReferences: [String]
    ) -> [TrainingScoringCase] {
        var cases: [TrainingScoringCase] = []
        for item in dictations {
            switch item.attribution.outcome {
            case .edited:
                guard let final = item.outcome?.finalText,
                      item.attribution.spans.contains(where: \.bucket.isError) else { continue }
                cases.append(TrainingScoringCase(suite: editsSuite, input: item.inserted, expected: final))
            case .unchanged:
                guard let kept = item.expected else { continue }
                cases.append(TrainingScoringCase(suite: acceptedSuite, input: item.inserted, expected: kept))
            default:
                continue
            }
        }
        for fixture in fixtures {
            cases.append(TrainingScoringCase(suite: fixturesSuite, input: fixture.producedText ?? fixture.rawText, expected: fixture.expectedText))
        }
        for reference in benchReferences where !reference.isEmpty {
            cases.append(TrainingScoringCase(suite: g2Suite, input: reference, expected: reference))
        }
        return cases
    }

    /// Every proposal the window's data supports, scored and best first.
    public static func propose(
        dictations: [TrainingAnalyzedDictation],
        typing: [TrainingAnalyzedTyping],
        corpus: [TrainingScoringCase],
        isCommonWord: (@Sendable (String) -> Bool)? = nil,
        limit: Int = 25
    ) -> [TrainingCandidate] {
        var drafts: [String: Draft] = [:]
        /// `ref` is kept with the proposal when its text quotes the record (so it expires with it).
        func note(_ draft: Draft, _ ref: TrainingSourceRef, quotes: Bool = true) {
            drafts[draft.key, default: draft].seen += 1
            if quotes { drafts[draft.key]!.sources.insert(ref) }
        }

        for item in dictations {
            for span in item.attribution.spans where item.attribution.outcome == .edited && !item.attribution.inferred {
                switch span.bucket {
                case .asrMiss, .soundAlike:
                    let heard = TrainingText.words(span.produced)
                    let meant = trimmedPunctuation(span.expected)
                    guard (1...4).contains(heard.count), !meant.isEmpty,
                          (1...3).contains(TrainingText.words(meant).count),
                          heard != TrainingText.words(meant) else { continue }
                    note(Draft(kind: .replacement, from: heard.joined(separator: " "), to: meant), item.ref)
                    let meantTokens = meant.split(separator: " ").map(String.init)
                    // Only a term the dictionary would apply in prose (a capitalized word of letters,
                    // as `SoundAlikeSpelling` takes it); others stay a replacement, which always applies.
                    if meantTokens.count == 1, TrainingAttributor.isTerm(meant, isCommonWord: isCommonWord),
                       meant.count >= 3, meant.allSatisfy(\.isLetter), meant.first?.isUppercase == true {
                        note(Draft(kind: .dictionaryTerm, from: nil, to: meant), item.ref)
                    }
                case .cleanupUnderEdit:
                    for word in Set(TrainingText.words(span.produced)) where TrainingText.fillers.contains(word) {
                        note(Draft(kind: .removeFiller, from: word, to: nil), item.ref)
                    }
                case .cleanupOverEdit:
                    if let engine = item.record.cleanupEngine {
                        note(Draft(kind: .skipCleanup, from: engine, to: nil), item.ref, quotes: false)
                    }
                case .formatting, .rewording:
                    continue
                }
            }
            // Another engine than the one that ran: the same engine re-run on the Studio is no proposal.
            let ran = item.record.actualEngine.map(TrainingAttributor.engineKey)
            for entry in item.references?.texts ?? [] where item.expected != nil && TrainingAttributor.engineKey(entry.engine) != ran {
                note(Draft(kind: .engine, from: entry.engine, to: nil, source: item.record.source.rawValue), item.ref, quotes: false)
            }
        }

        let undos = typing.filter { $0.record.kind == "correction" && $0.record.op == "autocorrect_undo" }
        for undo in undos {
            // An undo's `from` is what autocorrect wrote, `to` the word typed.
            guard let corrected = undo.record.from, let typed = undo.record.to, corrected != typed else { continue }
            note(Draft(kind: .keepTypedWord, from: typed, to: corrected),
                 TrainingSourceRef(kind: .typing, deviceID: undo.deviceID, id: undo.record.id, capturedAt: undo.record.capturedAt))
        }

        let scored = drafts.values.map { draft in
            score(draft, dictations: dictations, typing: typing, corpus: corpus, isCommonWord: isCommonWord)
        }
        return Array(scored.sorted {
            if $0.net != $1.net { return $0.net > $1.net }
            if $0.seen != $1.seen { return $0.seen > $1.seen }
            return $0.id < $1.id
        }.prefix(limit))
    }

    // MARK: Scoring

    private struct Draft {
        var kind: TrainingCandidate.Kind
        var from: String?
        var to: String?
        var source: String?
        var seen = 0
        var sources: Set<TrainingSourceRef> = []

        init(kind: TrainingCandidate.Kind, from: String?, to: String?, source: String? = nil) {
            self.kind = kind
            self.from = from
            self.to = to
            self.source = source
        }

        var key: String { [kind.rawValue, from ?? "", to ?? "", source ?? ""].joined(separator: "\u{1F}") }
    }

    private static func score(
        _ draft: Draft,
        dictations: [TrainingAnalyzedDictation],
        typing: [TrainingAnalyzedTyping],
        corpus: [TrainingScoringCase],
        isCommonWord: (@Sendable (String) -> Bool)?
    ) -> TrainingCandidate {
        var suites: [String: TrainingScore] = [:]
        var commonWords = false
        let title: String

        func scoreText(_ transform: (String) -> String) {
            for item in corpus {
                let before = TrainingText.distance(TrainingText.tokens(item.input), TrainingText.tokens(item.expected))
                let after = TrainingText.distance(TrainingText.tokens(transform(item.input)), TrainingText.tokens(item.expected))
                suites[item.suite, default: TrainingScore()].cases += 1
                if after < before { suites[item.suite]!.fixes += 1 }
                if after > before { suites[item.suite]!.breaks += 1 }
            }
        }

        switch draft.kind {
        case .replacement:
            let from = draft.from ?? "", to = draft.to ?? ""
            title = "Dictionary replacement: “\(from)” → “\(to)”"
            let vocabulary = DictationVocabulary(replacements: [DictationReplacement(from: from, to: to)])
            scoreText { vocabulary.applyingReplacements(to: $0) }
            commonWords = isCommonWord.map { check in TrainingText.words(from).allSatisfy(check) } ?? false
        case .dictionaryTerm:
            let term = draft.to ?? ""
            title = "Dictionary term: “\(term)”"
            scoreText { SoundAlikeSpelling.apply([term], to: $0, isCommonWord: isCommonWord) }
        case .removeFiller:
            let word = draft.from ?? ""
            title = "Cleanup: remove “\(word)”"
            scoreText { removingFiller(word, from: $0) }
        case .skipCleanup:
            let engine = draft.from ?? ""
            title = "Cleanup: leave \(engine)'s text as formatted"
            var score = TrainingScore()
            for item in dictations where item.record.cleanupEngine == engine {
                guard let expected = item.expected, let cleaned = item.record.cleanedText else { continue }
                let formatted = item.record.formattedText ?? item.record.rawText
                guard TrainingText.tokens(cleaned) != TrainingText.tokens(formatted) else { continue }
                score.cases += 1
                let withCleanup = TrainingText.distance(TrainingText.tokens(cleaned), TrainingText.tokens(expected))
                let without = TrainingText.distance(TrainingText.tokens(formatted), TrainingText.tokens(expected))
                if without < withCleanup { score.fixes += 1 }
                if without > withCleanup { score.breaks += 1 }
            }
            suites[dictationsSuite] = score
        case .keepTypedWord:
            let typed = draft.from ?? "", corrected = draft.to ?? ""
            title = "Typing: stop correcting “\(typed)” to “\(corrected)”"
            // Fixes every undone autocorrection; loses every one the owner kept. Builds that stamp
            // `build` say so (`autocorrect_kept`: still in the field when it was sent, left or
            // hidden). Older records only had undos, so there every autocorrection not undone
            // counts as kept, as before; erased and retyped as some third word is neither.
            var undone = 0, kept = 0, oldUndone = 0, oldAutocorrected = 0
            for item in typing where item.record.kind == "correction" {
                let record = item.record
                switch record.op {
                case "autocorrect_undo" where record.to == typed && record.from == corrected:
                    undone += 1
                    if record.build == nil { oldUndone += 1 }
                case "autocorrect_kept" where record.from == typed && record.to == corrected:
                    kept += 1
                case "autocorrect" where record.from == typed && record.to == corrected && record.build == nil:
                    oldAutocorrected += 1
                default:
                    break
                }
            }
            let breaks = kept + max(0, oldAutocorrected - oldUndone)
            suites[typingSuite] = TrainingScore(cases: undone + breaks, fixes: undone, breaks: breaks)
        case .engine:
            let engine = draft.from ?? ""
            title = "Engine: \(engine) for \(draft.source ?? "dictation")"
            var score = TrainingScore()
            for item in dictations where item.record.source.rawValue == draft.source {
                guard let expected = item.expected,
                      let text = item.references?.texts.first(where: { $0.engine == engine })?.text else { continue }
                score.cases += 1
                let used = TrainingText.distance(TrainingText.words(item.record.rawText), TrainingText.words(expected))
                let other = TrainingText.distance(TrainingText.words(text), TrainingText.words(expected))
                if other < used { score.fixes += 1 }
                if other > used { score.breaks += 1 }
            }
            suites[dictationsSuite] = score
        }

        return TrainingCandidate(
            id: stableID(draft.key),
            kind: draft.kind,
            title: title,
            from: draft.from,
            to: draft.to,
            source: draft.source,
            seen: draft.seen,
            fixes: suites.values.reduce(0) { $0 + $1.fixes },
            breaks: suites.values.reduce(0) { $0 + $1.breaks },
            suites: suites,
            commonWords: commonWords,
            sources: draft.sources.sorted { ($0.capturedAt, $0.id) < ($1.capturedAt, $1.id) }
        )
    }

    /// `text` without the hesitation `word` (and a comma right after it).
    static func removingFiller(_ word: String, from text: String) -> String {
        guard !word.isEmpty,
              let regex = try? NSRegularExpression(
                  pattern: "(?i)(?<![\\p{L}\\p{N}'])" + NSRegularExpression.escapedPattern(for: word) + "(?![\\p{L}\\p{N}'])[,]?\\s*"
              ) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        var out = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        out = out.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
        if let first = out.first, first.isLowercase, let original = text.first, original.isUppercase {
            out = first.uppercased() + out.dropFirst()
        }
        return out
    }

    /// Without sentence punctuation at either end (`.gitignore` and `--force` keep theirs).
    private static func trimmedPunctuation(_ text: String) -> String {
        var out = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let last = out.last, ".,!?;:)]}\"”’…".contains(last) { out = out.dropLast() }
        while let first = out.first, "([{\"“‘".contains(first) { out = out.dropFirst() }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// A short hash of the proposal (FNV-1a), the same on every run.
    static func stableID(_ key: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
#endif
