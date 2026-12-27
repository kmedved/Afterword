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
    /// The share of a segment's words, in order, that others were saying just then for it to be an echo.
    private static let echoShare = 0.7
    /// A shorter segment always stays: "yeah" and "no" are said on both sides all the time.
    private static let echoMinWords = 3
    /// The fewest words in a row taken off one end of a segment as an echo.
    private static let echoRun = 4

    /// `me` without what the microphone heard of the others: on speakers instead of headphones, their words come in on
    /// both channels. Words count as an echo only while the others were saying them, so repeating someone afterwards
    /// stays. The recording itself is never changed.
    static func removingEcho(from me: [TranscriptSegment], of others: [TranscriptSegment]) -> [TranscriptSegment] {
        me.compactMap { segment -> TranscriptSegment? in
            let near = others.filter { $0.startMs < segment.endMs && $0.endMs + echoSlackMs > segment.startMs }
            let words = segment.text.split(whereSeparator: \.isWhitespace)
            guard !near.isEmpty, words.count >= echoMinWords else { return segment }
            let window = segment.startMs - wordSlackMs...segment.endMs + wordSlackMs
            let theirs = near.flatMap { other -> [String] in
                let said = other.text.split(whereSeparator: \.isWhitespace)
                return said.indices.filter { window.contains(other.time(ofWord: $0, of: said.count)) }.map { folded(said[$0]) }
            }
            let isMatched = matches(words.map(folded), theirs)

            func isDuringOthers(_ range: Range<Int>) -> Bool {
                let start = segment.time(ofWord: range.lowerBound, of: words.count)
                let end = max(segment.time(ofWord: range.upperBound, of: words.count), start + 1)
                let shared = near.reduce(0) { $0 + max(0, min(end, $1.endMs + echoSlackMs) - max(start, $1.startMs)) }
                return shared * 2 >= end - start
            }

            let matched = isMatched.count { $0 }
            if Double(matched) >= echoShare * Double(words.count), isDuringOthers(0..<words.count) { return nil }
            // The others' last words and then my own, or the other way round, in one segment.
            var kept = 0..<words.count
            let head = isMatched.prefix { $0 }.count
            if head >= echoRun, isDuringOthers(0..<head) { kept = head..<words.count }
            let tail = isMatched[kept].reversed().prefix { $0 }.count
            if tail >= echoRun, isDuringOthers(kept.upperBound - tail..<kept.upperBound) {
                kept = kept.lowerBound..<kept.upperBound - tail
            }
            guard kept.count < words.count else { return segment }
            return TranscriptSegment(
                index: segment.index,
                startMs: segment.time(ofWord: kept.lowerBound, of: words.count),
                endMs: segment.time(ofWord: kept.upperBound, of: words.count),
                text: words[kept].joined(separator: " "), speaker: segment.speaker
            )
        }
    }

    private static func folded(_ word: Substring) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Which of `words` are part of the longest run of words, in order but not always side by side, also in `others`.
    private static func matches(_ words: [String], _ others: [String]) -> [Bool] {
        var length = Array(repeating: Array(repeating: 0, count: others.count + 1), count: words.count + 1)
        for i in words.indices.reversed() {
            for j in others.indices.reversed() {
                length[i][j] = words[i] == others[j] ? length[i + 1][j + 1] + 1 : max(length[i + 1][j], length[i][j + 1])
            }
        }
        var isMatched = Array(repeating: false, count: words.count)
        var (i, j) = (0, 0)
        while i < words.count, j < others.count {
            if words[i] == others[j] {
                isMatched[i] = true
                (i, j) = (i + 1, j + 1)
            } else if length[i + 1][j] >= length[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return isMatched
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
