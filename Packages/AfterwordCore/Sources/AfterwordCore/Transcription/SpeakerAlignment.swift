import Foundation

/// A continuous time interval spoken by one identified speaker from on-device diarization.
public struct DiarizedTurn: Codable, Sendable, Equatable, Hashable {
    public let speakerId: String
    public let startMs: Int
    public let endMs: Int

    public init(speakerId: String, startMs: Int, endMs: Int) {
        self.speakerId = speakerId
        let clampedStart = max(0, startMs)
        self.startMs = clampedStart
        self.endMs = max(clampedStart, endMs)
    }
}

/// Pure, deterministic alignment helpers mapping diarization turns onto timed words or transcript segments.
public enum SpeakerAlignment {
    /// Sorts turns chronologically and normalizes raw diarizer IDs (e.g. `"S2"`, `"SPEAKER_00"`)
    /// into deterministic human-friendly labels (`"Speaker 1"`, `"Speaker 2"`, …) by order of first appearance.
    public static func normalizeTurns(_ turns: [DiarizedTurn]) -> [DiarizedTurn] {
        numbering(turns).turns
    }

    /// The speakers of `turns` under the labels `normalizeTurns` gives them, with how each sounds (`embeddings`, by raw
    /// diarizer ID). One without an embedding keeps an empty one.
    public static func voices(of turns: [DiarizedTurn], embeddings: [String: [Float]]) -> [SpeakerVoice] {
        let (normalized, labels) = numbering(turns)
        let turnCounts = Dictionary(grouping: normalized, by: \.speakerId).mapValues(\.count)
        return labels.map { id, label in
            SpeakerVoice(speakerId: label, embedding: embeddings[id] ?? [], turnCount: turnCounts[label] ?? 0)
        }
        .sorted { $0.speakerId.compare($1.speakerId, options: .numeric) == .orderedAscending }
    }

    private static func numbering(_ turns: [DiarizedTurn]) -> (turns: [DiarizedTurn], labels: [String: String]) {
        let sorted = turns
            .filter { !$0.speakerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.endMs > $0.startMs }
            .sorted { ($0.startMs, $0.endMs) < ($1.startMs, $1.endMs) }

        var labels: [String: String] = [:]
        let normalized = sorted.map { turn in
            let key = turn.speakerId.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = labels[key] ?? "Speaker \(labels.count + 1)"
            labels[key] = label
            return DiarizedTurn(speakerId: label, startMs: turn.startMs, endMs: turn.endMs)
        }
        return (normalized, labels)
    }

    /// Assigns the best-matching speaker label to each timed word/phrase piece before segment grouping.
    public static func assignSpeakers(
        to pieces: [TimedTextPiece],
        turns: [DiarizedTurn],
        nearestToleranceMs: Int = 1_500
    ) -> [TimedTextPiece] {
        let normalized = normalizeTurns(turns)
        guard !normalized.isEmpty else { return pieces }
        return pieces.map { piece in
            var piece = piece
            piece.speaker = bestSpeaker(startMs: piece.startMs, endMs: piece.endMs, in: normalized, nearestToleranceMs: nearestToleranceMs)
                ?? piece.speaker
            return piece
        }
    }

    /// Assigns the best-matching speaker label to each existing transcript segment.
    ///
    /// This is a fresh diarization: a segment with no nearby turn gets no speaker rather than keeping its label
    /// from an earlier run, whose "Speaker N" numbering may refer to a different voice.
    public static func assignSpeakers(
        to segments: [TranscriptSegment],
        turns: [DiarizedTurn],
        nearestToleranceMs: Int = 1_500
    ) -> [TranscriptSegment] {
        let normalized = normalizeTurns(turns)
        guard !normalized.isEmpty else { return segments }
        return segments.enumerated().map { offset, segment in
            TranscriptSegment(
                index: offset, startMs: segment.startMs, endMs: segment.endMs, text: segment.text,
                speaker: bestSpeaker(startMs: segment.startMs, endMs: segment.endMs, in: normalized, nearestToleranceMs: nearestToleranceMs)
            )
        }
    }

    private static func bestSpeaker(
        startMs: Int,
        endMs: Int,
        in turns: [DiarizedTurn],
        nearestToleranceMs: Int
    ) -> String? {
        let effectiveEnd = max(endMs, startMs + 1)
        var overlapBySpeaker: [String: Int] = [:]
        for turn in turns {
            if turn.startMs >= effectiveEnd { break }
            let overlap = min(effectiveEnd, turn.endMs) - max(startMs, turn.startMs)
            if overlap > 0 { overlapBySpeaker[turn.speakerId, default: 0] += overlap }
        }
        // Ties go to the lower speaker number, compared numerically ("Speaker 2" before "Speaker 10").
        if let best = overlapBySpeaker.max(by: {
            $0.value == $1.value ? $0.key.compare($1.key, options: .numeric) == .orderedDescending : $0.value < $1.value
        }) {
            return best.key
        }

        // No direct overlap (e.g. tight boundary or short word): the nearest turn within tolerance, the earlier of two.
        let midpoint = (startMs + effectiveEnd) / 2
        func distance(_ turn: DiarizedTurn) -> Int { max(turn.startMs - midpoint, midpoint - turn.endMs, 0) }
        return turns.filter { distance($0) <= nearestToleranceMs }.min { distance($0) < distance($1) }?.speakerId
    }
}
