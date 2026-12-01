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
        let sorted = turns
            .filter { !$0.speakerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.endMs > $0.startMs }
            .sorted {
                if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
                return $0.endMs < $1.endMs
            }

        var mapping: [String: String] = [:]
        var nextNumber = 1
        return sorted.map { turn in
            let key = turn.speakerId.trimmingCharacters(in: .whitespacesAndNewlines)
            let label: String
            if let existing = mapping[key] {
                label = existing
            } else {
                label = "Speaker \(nextNumber)"
                mapping[key] = label
                nextNumber += 1
            }
            return DiarizedTurn(speakerId: label, startMs: turn.startMs, endMs: turn.endMs)
        }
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
            let speaker = bestSpeaker(
                startMs: piece.startMs,
                endMs: piece.endMs,
                in: normalized,
                nearestToleranceMs: nearestToleranceMs
            ) ?? piece.speaker
            return TimedTextPiece(
                startMs: piece.startMs,
                endMs: piece.endMs,
                text: piece.text,
                speaker: speaker
            )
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
            let speaker = bestSpeaker(
                startMs: segment.startMs,
                endMs: segment.endMs,
                in: normalized,
                nearestToleranceMs: nearestToleranceMs
            )
            return TranscriptSegment(
                index: offset,
                startMs: segment.startMs,
                endMs: segment.endMs,
                text: segment.text,
                speaker: speaker
            )
        }
    }

    private static func speakerOrder(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func number(_ label: String) -> Int? {
            label.split(separator: " ").last.flatMap { Int($0) }
        }
        if let l = number(lhs), let r = number(rhs), l != r {
            return l < r ? .orderedAscending : .orderedDescending
        }
        return lhs < rhs ? .orderedAscending : (lhs == rhs ? .orderedSame : .orderedDescending)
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
            if turn.endMs <= startMs { continue }
            if turn.startMs >= effectiveEnd { break }
            let overlap = min(effectiveEnd, turn.endMs) - max(startMs, turn.startMs)
            if overlap > 0 {
                overlapBySpeaker[turn.speakerId, default: 0] += overlap
            }
        }
        // Ties go to the lower speaker number, compared numerically ("Speaker 2" before "Speaker 10").
        if let best = overlapBySpeaker.max(by: {
            if $0.value != $1.value { return $0.value < $1.value }
            return speakerOrder($0.key, $1.key) == .orderedDescending
        }) {
            return best.key
        }

        // No direct overlap (e.g. tight boundary or short word): pick nearest turn within tolerance.
        let midpoint = (startMs + effectiveEnd) / 2
        var bestNearest: (speaker: String, distance: Int)?
        for turn in turns {
            let distance: Int
            if midpoint < turn.startMs {
                distance = turn.startMs - midpoint
            } else if midpoint > turn.endMs {
                distance = midpoint - turn.endMs
            } else {
                distance = 0
            }
            if distance <= nearestToleranceMs {
                if bestNearest == nil || distance < bestNearest!.distance {
                    bestNearest = (turn.speakerId, distance)
                }
            }
        }
        return bestNearest?.speaker
    }
}
