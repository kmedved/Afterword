#if !AFTERWORD_DISTRIBUTION
import Foundation

// Phase 2 of Training Capture (`docs/TRAINING_CAPTURE.md`): what went wrong in each kept
// dictation, and which stage of the pipeline it came from.

/// Text helpers for attribution and candidate scoring.
public enum TrainingText {
    /// One change between two token lists: `removed` became `added`, with up to two unchanged
    /// tokens either side.
    public struct Hunk: Equatable, Sendable {
        public var before: [String]
        public var removed: [String]
        public var added: [String]
        public var after: [String]
    }

    private static let closing: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]", "}", "\"", "”", "’", "…"]
    private static let opening: Set<Character> = ["(", "[", "{", "\"", "“", "‘"]

    /// Exact tokens: words keep their case and inner punctuation (`models.py`, `--parallel`,
    /// `$15.40`); punctuation at either end of a word is its own token.
    public static func tokens(_ text: String) -> [String] {
        var out: [String] = []
        for piece in text.split(whereSeparator: \.isWhitespace) {
            var word = Substring(piece)
            var leading: [String] = []
            while let first = word.first, opening.contains(first), word.count > 1 {
                leading.append(String(first))
                word = word.dropFirst()
            }
            var trailing: [String] = []
            while let last = word.last, closing.contains(last), word.count > 1 {
                trailing.insert(String(last), at: 0)
                word = word.dropLast()
            }
            out += leading + [String(word)] + trailing
        }
        return out
    }

    /// Tokens back into text: a space between words, none before closing marks or after an
    /// opening bracket.
    public static func join(_ tokens: [String]) -> String {
        var out = ""
        for token in tokens {
            let isClosing = token.count == 1 && closing.contains(token.first!) && token != "\""
            if !out.isEmpty, !isClosing, !"([{“‘".contains(out.last!) {
                out += " "
            }
            out += token
        }
        return out
    }

    /// Lowercase words for comparing what was heard: letters, digits and inner apostrophes;
    /// everything else separates words and is dropped.
    public static func words(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        func flush() {
            let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if !trimmed.isEmpty { out.append(trimmed) }
            current = ""
        }
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if character == "'" || character == "’" {
                current.append("'")
            } else {
                flush()
            }
        }
        flush()
        return out
    }

    /// Token edit distance (substitutions, insertions and deletions each cost 1).
    public static func distance(_ a: [String], _ b: [String]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = a[i - 1] == b[j - 1]
                    ? previous[j - 1]
                    : 1 + min(previous[j - 1], previous[j], current[j - 1])
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    /// Word error rate of `hypothesis` against `reference`, on `words(_:)`.
    public static func errorRate(_ hypothesis: String, reference: String) -> Double {
        let ref = words(reference)
        let hyp = words(hypothesis)
        guard !ref.isEmpty else { return hyp.isEmpty ? 0 : 1 }
        return Double(distance(hyp, ref)) / Double(ref.count)
    }

    /// The changes that turn `a` into `b` (longest common subsequence).
    public static func hunks(_ a: [String], _ b: [String]) -> [Hunk] {
        let n = a.count, m = b.count
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
        }
        enum Op { case equal(String), removed(String), added(String) }
        var ops: [Op] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                ops.append(.equal(a[i])); i += 1; j += 1
            } else if j == m || (i < n && lcs[i + 1][j] >= lcs[i][j + 1]) {
                ops.append(.removed(a[i])); i += 1
            } else {
                ops.append(.added(b[j])); j += 1
            }
        }
        /// Up to two unchanged tokens next to a change, stopping at another change.
        func context(from index: Int, step: Int) -> [String] {
            var out: [String] = []
            var at = index
            while out.count < 2, at >= 0, at < ops.count, case .equal(let token) = ops[at] {
                out.append(token)
                at += step
            }
            return step < 0 ? out.reversed() : out
        }
        var hunks: [Hunk] = []
        var k = 0
        while k < ops.count {
            if case .equal = ops[k] { k += 1; continue }
            let start = k
            var removed: [String] = [], added: [String] = []
            scan: while k < ops.count {
                switch ops[k] {
                case .equal: break scan
                case .removed(let token): removed.append(token)
                case .added(let token): added.append(token)
                }
                k += 1
            }
            hunks.append(Hunk(
                before: context(from: start - 1, step: -1),
                removed: removed,
                added: added,
                after: context(from: k, step: 1)
            ))
        }
        return hunks
    }

    /// Whether `needle` occurs as a contiguous run in `haystack`.
    /// Whether `needle` appears contiguously in `haystack`; with `atStart` / `atEnd`, only
    /// right at its start / end.
    public static func contains(_ haystack: [String], _ needle: [String], atStart: Bool = false, atEnd: Bool = false) -> Bool {
        guard !needle.isEmpty else { return false }
        guard needle.count <= haystack.count else { return false }
        let last = haystack.count - needle.count
        for start in 0...last where haystack[start] == needle[0] {
            if atStart, start != 0 { break }
            if atEnd, start != last { continue }
            if Array(haystack[start..<(start + needle.count)]) == needle { return true }
        }
        return false
    }

    /// Hesitations a cleanup pass should remove.
    public static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "hmm", "mm", "mhm"]
}

/// `derived/<id>.asr.json`: the Studio's own transcripts of a kept clip, for comparison.
public struct TrainingReferenceTranscripts: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// `cohere-2b`, `parakeet`, …
        public var engine: String
        public var text: String?
        public var error: String?
        public var ms: Int?

        public init(engine: String, text: String?, error: String? = nil, ms: Int? = nil) {
            self.engine = engine
            self.text = text
            self.error = error
            self.ms = ms
        }
    }

    public static let fileSuffix = "asr.json"

    public var schema = "afterword.training.reference"
    public var v = 1
    public var id: String
    public var capturedAt: Double
    public var generation: Int
    public var at: Double
    public var transcripts: [Entry]

    public init(id: String, capturedAt: Double, generation: Int, at: Double, transcripts: [Entry]) {
        self.id = id
        self.capturedAt = capturedAt
        self.generation = generation
        self.at = at
        self.transcripts = transcripts
    }

    /// Engines with a usable transcript.
    public var texts: [(engine: String, text: String)] {
        transcripts.compactMap { entry in entry.text.map { (entry.engine, $0) } }
    }
}

/// Which stage a mistake came from.
public enum TrainingErrorBucket: String, Codable, Sendable, CaseIterable {
    /// The engine misheard: the Studio's other engines heard it right, or nothing else explains it.
    case asrMiss
    /// Formatting (spacing, casing, punctuation, numbers, symbols, replacements) changed or
    /// missed it.
    case formatting
    /// A name or term heard as something that sounds like it: a dictionary entry would fix it.
    case soundAlike
    /// Cleanup removed or changed words the user put back.
    case cleanupOverEdit
    /// Cleanup left hesitations or repeats the user removed.
    case cleanupUnderEdit
    /// The user reworded what they said: not a mistake, excluded from error counts.
    case rewording

    /// The report's four groups.
    public var group: String {
        switch self {
        case .asrMiss: "asr"
        case .formatting, .soundAlike: "formatting"
        case .cleanupOverEdit, .cleanupUnderEdit: "cleanup"
        case .rewording: "rewording"
        }
    }

    public var isError: Bool { self != .rewording }
}

/// One mistake in a dictation.
public struct TrainingAttributedSpan: Codable, Equatable, Sendable {
    public var bucket: TrainingErrorBucket
    /// What went into the field (or, inferred, what the engine heard).
    public var produced: String
    /// What it should have been (the user's edit, or the Studio's engines).
    public var expected: String
    /// Why: `reference:<engine>`, `raw`, `formatted`, `filler`, `sounds-alike`, `references-agree`, …
    public var evidence: String?
    public var words: Int

    public init(bucket: TrainingErrorBucket, produced: String, expected: String, evidence: String?, words: Int) {
        self.bucket = bucket
        self.produced = produced
        self.expected = expected
        self.evidence = evidence
        self.words = words
    }
}

/// `derived/<id>.attr.json`: one dictation's attribution. Expires and is forgotten with the
/// dictation (it holds the dictation's words).
public struct TrainingAttribution: Codable, Equatable, Sendable {
    public static let fileSuffix = "attr.json"

    public var schema = "afterword.training.attribution"
    public var v = 1
    public var id: String
    public var deviceID: String
    public var capturedAt: Double
    public var generation: Int
    public var source: TrainingSource
    public var outcome: TrainingOutcome
    public var engine: String?
    public var cleanupEngine: String?
    public var appBundleID: String?
    public var spans: [TrainingAttributedSpan]
    /// Spans inferred from the Studio's engines alone (no user edit to go by).
    public var inferred: Bool
    /// Words in what it should have been (the edit, or what went in).
    public var words: Int
    /// Word error rate of the engine's raw text against each Studio transcript.
    public var referenceErrorRates: [String: Double]

    public var errorWords: Int { spans.filter(\.bucket.isError).reduce(0) { $0 + $1.words } }
}

/// Works out what went wrong in a dictation and where.
public enum TrainingAttributor {
    /// `isCommonWord` says whether a lowercase word is an ordinary dictionary word (names and
    /// terms are not). Without it, a word counts as a term only if it has a capital or a digit.
    public static func attribute(
        _ record: TrainingDictationRecord,
        deviceID: String,
        outcome: TrainingOutcomeRecord?,
        references: TrainingReferenceTranscripts?,
        isCommonWord: ((String) -> Bool)? = nil
    ) -> TrainingAttribution {
        let refs = references?.texts ?? []
        let inserted = record.insertedText ?? record.cleanedText ?? record.formattedText ?? record.rawText
        let kind = outcome?.outcome ?? .unknown
        var spans: [TrainingAttributedSpan] = []
        var inferred = false
        var expectedText = inserted

        switch kind {
        case .edited:
            let final = outcome?.finalText ?? inserted
            expectedText = final
            spans = editedSpans(record, inserted: inserted, final: final, references: refs, isCommonWord: isCommonWord)
        case .undone, .redictated, .unknown, .unchanged:
            // Kept as typed is not proof it was right: on the street the owner sends it as it is.
            spans = inferredMisses(record, inserted: inserted, references: refs)
            inferred = !spans.isEmpty
        }

        var rates: [String: Double] = [:]
        for ref in refs where !TrainingText.words(ref.text).isEmpty {
            rates[ref.engine] = (TrainingText.errorRate(record.rawText, reference: ref.text) * 1_000).rounded() / 1_000
        }
        return TrainingAttribution(
            id: record.id,
            deviceID: deviceID,
            capturedAt: record.capturedAt,
            generation: record.generation,
            source: record.source,
            outcome: kind,
            engine: record.actualEngine,
            cleanupEngine: record.cleanupEngine,
            appBundleID: record.appBundleID,
            spans: spans,
            inferred: inferred,
            words: max(TrainingText.words(expectedText).count, 1),
            referenceErrorRates: rates
        )
    }

    // MARK: Edited

    private static func editedSpans(
        _ record: TrainingDictationRecord,
        inserted: String,
        final: String,
        references: [(engine: String, text: String)],
        isCommonWord: ((String) -> Bool)?
    ) -> [TrainingAttributedSpan] {
        let raw = TrainingText.words(record.rawText)
        let formatted = TrainingText.words(record.formattedText ?? record.rawText)
        let cleaned = TrainingText.words(record.cleanedText ?? record.formattedText ?? record.rawText)
        let cleanupRan = record.cleanedText != nil && cleaned != formatted
        let formattingChangedWords = record.formattedText != nil && formatted != raw
        let refWords = references.map { ($0.engine, TrainingText.words($0.text)) }

        return TrainingText.hunks(TrainingText.tokens(inserted), TrainingText.tokens(final)).map { hunk in
            let removed = TrainingText.words(hunk.removed.joined(separator: " "))
            let added = TrainingText.words(hunk.added.joined(separator: " "))
            let produced = TrainingText.join(hunk.removed)
            let expected = TrainingText.join(hunk.added)
            let size = max(removed.count, added.count, 1)
            func span(_ bucket: TrainingErrorBucket, _ evidence: String?) -> TrainingAttributedSpan {
                TrainingAttributedSpan(bucket: bucket, produced: produced, expected: expected, evidence: evidence, words: size)
            }

            // Only case or punctuation changed.
            if removed == added { return span(.formatting, "case-or-punctuation") }
            // Hesitations or a stutter the user deleted.
            if added.isEmpty, !removed.isEmpty, isFillerOrRepeat(removed, hunk: hunk) {
                return span(.cleanupUnderEdit, "filler")
            }

            // Which stage still had what the user wanted (with its neighbours, so a common
            // word isn't found just anywhere)? A side with no neighbouring words is the text's
            // start or end, so the pattern must sit there: "call me" is not what "call me after
            // the meeting" became when the user cut the end.
            let pattern = TrainingText.words((hunk.before + hunk.added + hunk.after).joined(separator: " "))
            let atStart = TrainingText.words(hunk.before.joined(separator: " ")).isEmpty
            let atEnd = TrainingText.words(hunk.after.joined(separator: " ")).isEmpty
            func has(_ stage: [String]) -> Bool { TrainingText.contains(stage, pattern, atStart: atStart, atEnd: atEnd) }
            if pattern.count >= 2 || (!added.isEmpty && pattern.count >= 1) {
                let inRaw = has(raw)
                let inFormatted = has(formatted)
                let inCleaned = has(cleaned)
                if cleanupRan, inFormatted, !inCleaned { return span(.cleanupOverEdit, "formatted") }
                if formattingChangedWords, inRaw, !inFormatted { return span(.formatting, "raw") }
                if inCleaned { return span(.formatting, "cleaned") }
                if !inRaw, let hit = refWords.first(where: { has($0.1) }) {
                    return span(.asrMiss, "reference:\(hit.0)")
                }
            }

            if !removed.isEmpty, !added.isEmpty, removed.count <= 4, added.count <= 3,
               soundsAlike(removed, added) {
                let looksLikeTerm = hunk.added.contains { isTerm($0, isCommonWord: isCommonWord) }
                return span(looksLikeTerm ? .soundAlike : .asrMiss, "sounds-alike")
            }

            let overlap = Set(removed).intersection(added).count
            if (removed.isEmpty && added.count >= 3) || (added.isEmpty && removed.count >= 3)
                || (removed.count + added.count >= 5 && overlap * 3 < max(removed.count, added.count)) {
                return span(.rewording, nil)
            }
            return span(.asrMiss, nil)
        }
    }

    private static func isFillerOrRepeat(_ removed: [String], hunk: TrainingText.Hunk) -> Bool {
        if removed.allSatisfy({ TrainingText.fillers.contains($0) }) { return true }
        // "the the": the removed words repeat the words right before or after them.
        let before = TrainingText.words(hunk.before.joined(separator: " "))
        let after = TrainingText.words(hunk.after.joined(separator: " "))
        return removed.count <= 3 && (Array(before.suffix(removed.count)) == removed || Array(after.prefix(removed.count)) == removed)
    }

    /// Whether what was heard sounds like what was meant.
    static func soundsAlike(_ heard: [String], _ meant: [String]) -> Bool {
        let joinedHeard = heard.joined()
        let joinedMeant = meant.joined()
        if meant.count == 1, SoundAlikeSpelling.spokenSpanMatches(heard, term: meant[0]) { return true }
        if SoundAlikeSpelling.SoundKey(joinedHeard).consonants == SoundAlikeSpelling.SoundKey(joinedMeant).consonants,
           !SoundAlikeSpelling.SoundKey(joinedMeant).consonants.isEmpty {
            return true
        }
        let a = Array(joinedHeard), b = Array(joinedMeant)
        let longest = max(a.count, b.count)
        guard longest >= 4 else { return false }
        return Double(TrainingText.distance(a.map(String.init), b.map(String.init))) / Double(longest) <= 0.34
    }

    /// A name or technical term rather than an ordinary word.
    static func isTerm(_ token: String, isCommonWord: ((String) -> Bool)?) -> Bool {
        let letters = token.filter { $0.isLetter || $0.isNumber }
        guard letters.count >= 2 else { return false }
        if letters.contains(where: \.isNumber) { return true }
        let lower = letters.lowercased()
        if let isCommonWord { return !isCommonWord(lower) }
        return letters.contains(where: \.isUppercase)
    }

    // MARK: Inferred

    /// With no edit to go by (undone, re-dictated, no outcome, or kept as typed): the engine's
    /// text was probably wrong when the Studio's independent engines agree with each other and
    /// not with it, as a whole or in short spans, and what was typed (`inserted`) missed too: a
    /// slip the dictionary or cleanup already put right never reached the owner.
    private static func inferredMisses(
        _ record: TrainingDictationRecord,
        inserted: String,
        references: [(engine: String, text: String)]
    ) -> [TrainingAttributedSpan] {
        // Rates leave out hesitations: one engine writing "um" that another drops is no miss.
        func spoken(_ text: String) -> [String] { TrainingText.words(text).filter { !TrainingText.fillers.contains($0) } }
        func errorRate(_ hypothesis: String, reference: String) -> Double {
            let ref = spoken(reference), hyp = spoken(hypothesis)
            guard !ref.isEmpty else { return hyp.isEmpty ? 0 : 1 }
            return Double(TrainingText.distance(hyp, ref)) / Double(ref.count)
        }
        let own = record.actualEngine.map(engineKey)
        let independent = references.filter { engineKey($0.engine) != own && !spoken($0.text).isEmpty }
        guard let best = independent.min(by: {
            errorRate(record.rawText, reference: $0.text) < errorRate(record.rawText, reference: $1.text)
        }) else { return [] }
        let rate = errorRate(record.rawText, reference: best.text)
        let whole = TrainingAttributedSpan(
            bucket: .asrMiss,
            produced: record.rawText,
            expected: best.text,
            evidence: independent.count >= 2 ? "references-agree" : "reference:\(best.engine)",
            words: max(TrainingText.distance(spoken(record.rawText), spoken(best.text)), 1)
        )
        let typedRate = errorRate(inserted, reference: best.text)
        guard independent.count >= 2 else { return rate >= 0.34 && typedRate >= 0.34 ? [whole] : [] }
        let others = independent.filter { $0.engine != best.engine }
        if rate >= 0.2, typedRate >= 0.2, others.allSatisfy({ errorRate($0.text, reference: best.text) <= 0.15 }) {
            return [whole]
        }
        return agreedSpans(record.rawText, best: best.text, others: others.map(\.text), typed: inserted)
    }

    /// Short spans (up to four words) every independent engine heard the same way, at the same
    /// place with the same neighbours, and the engine used heard differently: "Passing, does this"
    /// where both heard "Testing, does this". Agreement is read off each engine's alignment to the
    /// best one, so a phrase said twice can't vouch for the other time. Hesitations one engine
    /// writes and another drops never count, nor a span `typed` (what went in) has right at
    /// that place, aligned the same way.
    private static func agreedSpans(_ raw: String, best: String, others: [String], typed: String) -> [TrainingAttributedSpan] {
        let heard = TrainingText.words(raw), reference = TrainingText.words(best)
        func matched(_ text: String) -> Set<Int> {
            Set(alignment(reference, TrainingText.words(text)).compactMap { $0.a != nil && $0.b != nil ? $0.a : nil })
        }
        let agreed = others.map(matched)
        let typedRight = matched(typed)
        var spans: [TrainingAttributedSpan] = []
        var removed: [String] = [], added: [Int] = []
        func flush() {
            defer { removed = []; added = [] }
            guard let low = added.min(), let high = added.max(), added.count <= 4, removed.count <= 4,
                  !added.allSatisfy({ TrainingText.fillers.contains(reference[$0]) }) else { return }
            let neighbours = [low - 1, high + 1].filter { reference.indices.contains($0) }
            guard !neighbours.isEmpty else { return }
            let needed = Array(low...high) + neighbours
            guard agreed.allSatisfy({ set in needed.allSatisfy(set.contains) }),
                  !(low...high).allSatisfy(typedRight.contains) else { return }
            spans.append(TrainingAttributedSpan(
                bucket: .asrMiss,
                produced: removed.joined(separator: " "),
                expected: (low...high).map { reference[$0] }.joined(separator: " "),
                evidence: "references-agree",
                words: max(removed.count, high - low + 1)
            ))
        }
        for step in alignment(heard, reference) {
            switch (step.a, step.b) {
            case (_?, _?): flush()
            case let (i?, nil): removed.append(heard[i])
            case let (nil, j?): added.append(j)
            default: break
            }
        }
        flush()
        return spans
    }

    /// A longest-common-subsequence alignment of `a` and `b`: matched pairs, and indices only one
    /// side has.
    static func alignment(_ a: [String], _ b: [String]) -> [(a: Int?, b: Int?)] {
        let n = a.count, m = b.count
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
        }
        var out: [(a: Int?, b: Int?)] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                out.append((i, j)); i += 1; j += 1
            } else if j == m || (i < n && lcs[i + 1][j] >= lcs[i][j + 1]) {
                out.append((i, nil)); i += 1
            } else {
                out.append((nil, j)); j += 1
            }
        }
        return out
    }

    /// `Cohere 2B`, `cohere-2b`, `cohere-2.0`, `hub-cohere-2.0` and `cohere2B` are the same engine.
    static func engineKey(_ name: String) -> String {
        let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
        if key == "hubcohere20" || key == "hubcohere2b" || key == "cohere20" {
            return "cohere2b"
        }
        return key
    }
}
#endif
