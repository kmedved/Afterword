import Foundation

/// Makes a recorded call's transcript from one per channel: the left is `Transcript.meSpeakerLabel`, the right
/// `Transcript.othersSpeakerLabel` or, when speakers were identified there, each of them.
public enum CallTranscript {
    /// `me` and `others` are the channels' transcripts, nil for a silent one. Both come from `engine`.
    public static func combining(
        me: Transcript?, others: Transcript?, recordingId: UUID, engine: String, completedAt: Date = Date()
    ) -> Transcript {
        let theirs = labelingOthers(others?.segments ?? [])
        let mine = removingEcho(from: me?.segments ?? [], of: theirs).map { $0.spoken(by: Transcript.meSpeakerLabel) }
        // Which language it was is told by whichever side said something.
        let source = [others, me].compactMap { $0 }.first { !$0.segments.isEmpty } ?? others ?? me
        return Transcript(
            recordingId: recordingId,
            engine: engine,
            model: source?.model,
            localeIdentifier: source?.localeIdentifier ?? "auto",
            completedAt: completedAt,
            segments: (mine + theirs).sorted { ($0.startMs, $0.endMs) < ($1.startMs, $1.endMs) },
            audioLayout: .stereoMeOthers
        )
    }

    /// `segments` of such a transcript with the others told apart by `turns`, found in the right channel. What Me said
    /// stays as it is.
    public static func identifyingOthers(in segments: [TranscriptSegment], turns: [DiarizedTurn]) -> [TranscriptSegment] {
        func isMe(_ segment: TranscriptSegment) -> Bool { segment.speaker == Transcript.meSpeakerLabel }
        var theirs = labelingOthers(SpeakerAlignment.assignSpeakers(to: segments.filter { !isMe($0) }, turns: turns)).makeIterator()
        return segments.map { isMe($0) ? $0 : theirs.next() ?? $0 }
    }

    /// One voice on the other side is simply the others.
    private static func labelingOthers(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        let hasSeveral = Set(segments.compactMap(\.speaker)).count > 1
        return segments.map { $0.spoken(by: hasSeveral ? $0.speaker ?? Transcript.othersSpeakerLabel : Transcript.othersSpeakerLabel) }
    }

    // MARK: - Echo

    /// How much later than it was said an echo can be written down: the sound's way through the room, and what the
    /// engine's times are off by.
    private static let echoSlackMs = 500
    /// How far off a word's time can be when it is worked out from its place in its segment.
    private static let wordSlackMs = 2_000
    /// A shorter segment always stays: "yeah" and "no" are said on both sides all the time.
    private static let echoMinWords = 3
    /// The fewest of the others' words that are an echo inside a longer segment.
    private static let echoRun = 4
    /// The share of an echo's words that are the others', the rest misheard.
    private static let echoShare = 0.7

    /// `me` without what the microphone heard of the others: on speakers instead of headphones, their words come in on
    /// both channels. Words count as an echo only while the others were saying them, so repeating someone afterwards
    /// stays, and so does every word before, inside or after an echo that they didn't say ("Can you sign today? No.").
    /// The recording itself is never changed.
    static func removingEcho(from me: [TranscriptSegment], of others: [TranscriptSegment]) -> [TranscriptSegment] {
        me.flatMap { segment -> [TranscriptSegment] in
            let near = others.filter { $0.startMs < segment.endMs && $0.endMs + echoSlackMs > segment.startMs }
            let words = segment.text.split(whereSeparator: \.isWhitespace)
            guard !near.isEmpty, words.count >= echoMinWords else { return [segment] }
            let window = segment.startMs - wordSlackMs...segment.endMs + wordSlackMs
            let theirs = near.flatMap { other -> [String] in
                let said = other.text.split(whereSeparator: \.isWhitespace)
                return said.indices.filter { window.contains(other.time(ofWord: $0, of: said.count)) }.map { folded(said[$0]) }
            }
            let echo = overlap(of: words.map(folded), with: theirs)
            guard !echo.hasMeaningChange,
                  echo.matched >= min(echoRun, words.count),
                  Double(echo.matched) >= echoShare * Double(echo.words.count) else {
                return [segment]
            }
            let start = segment.time(ofWord: echo.range.lowerBound, of: words.count)
            let end = max(segment.time(ofWord: echo.range.upperBound, of: words.count), start + 1)
            let shared = near.reduce(0) { $0 + max(0, min(end, $1.endMs + echoSlackMs) - max(start, $1.startMs)) }
            guard shared * 2 >= end - start else { return [segment] }

            let kept = words.indices.filter { !echo.words.contains($0) }
            var runs: [Range<Int>] = []
            for index in kept {
                if let last = runs.last, last.upperBound == index {
                    runs[runs.count - 1] = last.lowerBound..<index + 1
                } else {
                    runs.append(index..<index + 1)
                }
            }
            return runs.map { run in
                TranscriptSegment(
                    index: segment.index,
                    startMs: segment.time(ofWord: run.lowerBound, of: words.count),
                    endMs: segment.time(ofWord: run.upperBound, of: words.count),
                    text: words[run].joined(separator: " "), speaker: segment.speaker
                )
            }
        }
    }

    private static func folded(_ word: Substring) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static let negationWords: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without",
        "cannot", "cant", "dont", "doesnt", "didnt", "wont", "wouldnt", "shouldnt", "couldnt",
        "isnt", "arent", "wasnt", "werent", "havent", "hasnt", "hadnt", "aint", "mustnt",
        "unable", "impossible", "unlikely",
    ]

    private static let cardinalNumberValues: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
        "hundred": 100, "thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000,
    ]

    private static let ordinalNumberValues: [String: String] = [
        "first": "1st", "second": "2nd", "third": "3rd", "fourth": "4th", "fifth": "5th",
    ]

    /// Common ASR homophone confusions with number words ("to"/"too"/"two", "for"/"four", etc.) that occur in real echo.
    private static let numberHomophonePairs: Set<String> = [
        "to|two", "too|two", "for|four", "one|won", "ate|eight",
    ]

    private static func isCardinalToken(_ word: String) -> Bool {
        Int(word) != nil || cardinalNumberValues[word] != nil
    }

    /// Evaluates a contiguous cardinal number run containing `index` (e.g. `["twenty", "five"]` → `25`, `["100"]` → `100`).
    private static func cardinalSpan(in words: [String], around index: Int) -> (range: Range<Int>, value: Int)? {
        guard words.indices.contains(index), isCardinalToken(words[index]) else { return nil }
        var low = index
        while low > 0, isCardinalToken(words[low - 1]) { low -= 1 }
        var high = index + 1
        while high < words.count, isCardinalToken(words[high]) { high += 1 }
        if high - low == 1, let direct = Int(words[low]) {
            return (low..<high, direct)
        }
        var total = 0
        var current = 0
        for token in words[low..<high] {
            guard let v = Int(token) ?? cardinalNumberValues[token] else { return nil }
            if v == 100 {
                current = max(current, 1) * 100
            } else if v >= 1_000 {
                total += max(current, 1) * v
                current = 0
            } else {
                current += v
            }
        }
        return (low..<high, total + current)
    }

    private static func normalizedFigure(_ words: [String], at index: Int) -> String? {
        if let span = cardinalSpan(in: words, around: index) {
            return String(span.value)
        }
        let word = words[index]
        if let ordinal = ordinalNumberValues[word] { return ordinal }
        return word.contains(where: \.isNumber) ? word : nil
    }

    private static func isHomophonePair(_ a: String, _ b: String) -> Bool {
        let pair = a < b ? "\(a)|\(b)" : "\(b)|\(a)"
        return numberHomophonePairs.contains(pair)
    }

    private static func isMeaningChangingSubstitution(
        me words: [String], at i: Int, others: [String], at j: Int
    ) -> Bool {
        let meWord = words[i]
        let otherWord = others[j]
        guard meWord != otherWord else { return false }
        if negationWords.contains(meWord) != negationWords.contains(otherWord) {
            return true
        }
        if isHomophonePair(meWord, otherWord) {
            return false
        }
        let meNum = normalizedFigure(words, at: i)
        let otherNum = normalizedFigure(others, at: j)
        if meNum != nil || otherNum != nil {
            return meNum != otherNum
        }
        return false
    }

    /// True if `source[index]` is a part of a multi-word number spelling whose value matches an adjacent number in `target`.
    private static func matchesAdjacentNumberSpan(
        source: [String], at index: Int, target: [String], near targetIndex: Int
    ) -> Bool {
        guard let src = cardinalSpan(in: source, around: index) else { return false }
        for candidate in [targetIndex, targetIndex - 1] where target.indices.contains(candidate) {
            if let dst = cardinalSpan(in: target, around: candidate), dst.value == src.value {
                return true
            }
        }
        return false
    }

    /// The stretch of `words` most like a stretch of `others` (Smith-Waterman): `range` is where it is, `words` those in
    /// it that stand for one of the others' words, `matched` how many of them are the same word, and `hasMeaningChange`
    /// whether a substitution, added/dropped negation, or differing number reversed polarity or changed a figure ("can"
    /// vs "can't", "will sign" vs "will not sign", "10" vs "20") so echo removal never erases or fragments an objection.
    /// A word in `range` but not in `words` was added between theirs (such as a standalone "No." interruption).
    private static func overlap(
        of words: [String], with others: [String]
    ) -> (range: Range<Int>, words: Set<Int>, matched: Int, hasMeaningChange: Bool) {
        func worth(_ i: Int, _ j: Int) -> Int { words[i] == others[j] ? 2 : -1 }
        var score = Array(repeating: Array(repeating: 0, count: others.count + 1), count: words.count + 1)
        var best = (score: 0, i: 0, j: 0)
        for i in words.indices {
            for j in others.indices {
                let value = max(0, score[i][j] + worth(i, j), score[i][j + 1] - 1, score[i + 1][j] - 1)
                score[i + 1][j + 1] = value
                if value > best.score { best = (value, i + 1, j + 1) }
            }
        }
        var (i, j) = (best.i, best.j)
        var stands: Set<Int> = []
        var matched = 0
        var hasMeaningChange = false
        while i > 0, j > 0, score[i][j] > 0 {
            if score[i][j] == score[i - 1][j - 1] + worth(i - 1, j - 1) {
                (i, j) = (i - 1, j - 1)
                if words[i] == others[j] {
                    stands.insert(i)
                    matched += 1
                } else if isMeaningChangingSubstitution(me: words, at: i, others: others, at: j) {
                    hasMeaningChange = true
                } else {
                    stands.insert(i)
                }
            } else if score[i][j] == score[i - 1][j] - 1 {
                i -= 1
                if matchesAdjacentNumberSpan(source: words, at: i, target: others, near: j) {
                    // Part of a multi-word number spelling matching the same figure on the other side ("one hundred" vs "100").
                    stands.insert(i)
                } else if negationWords.contains(words[i]) && words[i] != "no" {
                    // Inserted negation flips the whole clause ("We will not sign..." vs "We will sign..."); exempt standalone "No.".
                    hasMeaningChange = true
                }
            } else {
                j -= 1
                if matchesAdjacentNumberSpan(source: others, at: j, target: words, near: i) {
                    continue
                }
                let dropped = others[j]
                if negationWords.contains(dropped) {
                    hasMeaningChange = true
                } else if dropped != "one", normalizedFigure(others, at: j) != nil {
                    hasMeaningChange = true
                }
            }
        }
        // A changed number or polarity word right at the edge of the local alignment ("...is 10." vs "...is 20.") falls
        // outside Smith-Waterman's positive-scoring span; check both immediate boundary pairs too.
        if !hasMeaningChange, i > 0, j > 0,
           isMeaningChangingSubstitution(me: words, at: i - 1, others: others, at: j - 1) {
            hasMeaningChange = true
        }
        if !hasMeaningChange, best.i < words.count, best.j < others.count,
           isMeaningChangingSubstitution(me: words, at: best.i, others: others, at: best.j) {
            hasMeaningChange = true
        }
        return (i..<best.i, stands, matched, hasMeaningChange)
    }
}

private extension TranscriptSegment {
    /// About when its word number `index` of `count` starts.
    func time(ofWord index: Int, of count: Int) -> Int {
        startMs + (endMs - startMs) * index / count
    }

    func spoken(by speaker: String) -> TranscriptSegment {
        TranscriptSegment(index: index, startMs: startMs, endMs: endMs, text: text, speaker: speaker)
    }
}
