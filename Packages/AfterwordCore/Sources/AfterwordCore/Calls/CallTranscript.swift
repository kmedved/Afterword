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
            guard echo.matched >= min(echoRun, words.count), Double(echo.matched) >= echoShare * Double(echo.words.count) else {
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

    /// The stretch of `words` most like a stretch of `others` (Smith-Waterman): `range` is where it is, `words` those in
    /// it that stand for one of the others' words, `matched` how many of them are the same word. A word in `range` but
    /// not in `words` was added between theirs.
    private static func overlap(of words: [String], with others: [String]) -> (range: Range<Int>, words: Set<Int>, matched: Int) {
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
        while i > 0, j > 0, score[i][j] > 0 {
            if score[i][j] == score[i - 1][j - 1] + worth(i - 1, j - 1) {
                (i, j) = (i - 1, j - 1)
                stands.insert(i)
                if words[i] == others[j] { matched += 1 }
            } else if score[i][j] == score[i - 1][j] - 1 {
                i -= 1
            } else {
                j -= 1
            }
        }
        return (i..<best.i, stands, matched)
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
