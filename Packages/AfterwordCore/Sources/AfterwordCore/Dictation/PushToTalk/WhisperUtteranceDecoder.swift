import Foundation

/// Pure release-tail policy for Mac push-to-talk capture.
///
/// Normally (`whisperMode == false`), Mac PTT uses `MacDictationSpeechDetector` (-52 dBFS) to end
/// the release tail early once ~120 ms of quiet is detected. When `whisperMode == true`, quiet
/// whispered syllables can sit below -52 dBFS, so the adaptive speech-detector cutoff is bypassed
/// and the full bounded `tailPaddingMs` is recorded on key-up.
public enum MacWhisperTailPolicy {
    public struct Plan: Equatable, Sendable {
        /// Bounded release tail cap in milliseconds (`0...500`).
        public let tailCapMs: Int
        /// When `true`, ignore frame-energy early cutoffs and record until `tailCapMs` (still
        /// stopping immediately on mute, max utterance limit, cancel, or a new press).
        public let bypassAdaptiveSpeechCutoff: Bool

        public init(tailCapMs: Int, bypassAdaptiveSpeechCutoff: Bool) {
            self.tailCapMs = tailCapMs
            self.bypassAdaptiveSpeechCutoff = bypassAdaptiveSpeechCutoff
        }
    }

    public static func plan(tailPaddingMs: Int, whisperMode: Bool) -> Plan {
        let clamped = min(max(tailPaddingMs, 0), 500)
        return Plan(tailCapMs: clamped, bypassAdaptiveSpeechCutoff: whisperMode)
    }
}

/// Whole-utterance decoder for opt-in Mac PTT Whisper Mode (`16 kHz` mono Float32 PCM).
///
/// Bypasses both the `-44.4 dBFS` (`LiveTranscriptionSession`) and `-52 dBFS`
/// (`MacDictationSpeechDetector`) energy gates, keeps PCM gain un-normalized and `LocalVQE` off,
/// guards against pure digital silence with `CohereLoopGuard.isSilent` (`-60 dBFS` peak, `1e-3`),
/// and decodes the entire utterance in a single pass on release (splitting into fixed-overlap
/// windows only when the utterance exceeds the engine's maximum window cap).
public enum WhisperUtteranceDecoder {
    public typealias WindowDecoder = @Sendable (_ samples: [Float]) async throws -> String

    public struct Configuration: Equatable, Sendable {
        /// Engine's single-window cap in samples at 16 kHz (e.g. 30 s for Cohere, 15 s for Parakeet).
        public var maxWindowSamples: Int
        /// Fixed overlap between consecutive chunks when an utterance exceeds `maxWindowSamples`.
        public var overlapSamples: Int
        /// Minimum samples required by the engine's single-pass decoder (zero-padded at the end if
        /// shorter, without modifying any captured sample amplitudes).
        public var minimumClipSamples: Int
        /// Maximum number of boundary words inspected when deduplicating overlap seams.
        public var maxOverlapWords: Int

        public init(
            maxWindowSamples: Int,
            overlapSamples: Int = 2 * CohereLoopGuard.sampleRate,
            minimumClipSamples: Int = 0,
            maxOverlapWords: Int = 8
        ) {
            let safeMax = max(CohereLoopGuard.sampleRate, maxWindowSamples)
            self.maxWindowSamples = safeMax
            self.overlapSamples = min(max(0, overlapSamples), safeMax / 2)
            self.minimumClipSamples = max(0, minimumClipSamples)
            self.maxOverlapWords = max(0, maxOverlapWords)
        }

        /// Cohere 2.0 (2B) & 2.0 Nano: 30 s single window, 2 s fixed overlap if exceeded.
        public static let cohere = Configuration(
            maxWindowSamples: 30 * CohereLoopGuard.sampleRate,
            overlapSamples: 2 * CohereLoopGuard.sampleRate,
            minimumClipSamples: 0
        )

        /// Parakeet TDT / Fluid Speech Pro: 15 s single window, 2 s fixed overlap if exceeded.
        public static let parakeet = Configuration(
            maxWindowSamples: 15 * CohereLoopGuard.sampleRate,
            overlapSamples: 2 * CohereLoopGuard.sampleRate,
            minimumClipSamples: CohereLoopGuard.sampleRate
        )
    }

    /// Computes fixed-overlap slice ranges for `totalSamples`. Always returns one range when
    /// `0 < totalSamples <= configuration.maxWindowSamples`.
    public static func windowRanges(
        totalSamples: Int,
        configuration: Configuration
    ) -> [Range<Int>] {
        guard totalSamples > 0 else { return [] }
        let maxWindow = configuration.maxWindowSamples
        if totalSamples <= maxWindow {
            return [0..<totalSamples]
        }
        let stride = max(1, maxWindow - configuration.overlapSamples)
        var ranges: [Range<Int>] = []
        var start = 0
        while start < totalSamples {
            let end = min(totalSamples, start + maxWindow)
            ranges.append(start..<end)
            if end == totalSamples { break }
            start += stride
        }
        return ranges
    }

    /// Decodes a captured utterance on release.
    ///
    /// Returns `""` immediately without invoking `decode` if the entire utterance is digitally
    /// silent under `CohereLoopGuard.isSilent` (`peak < 1e-3`, `-60 dBFS`).
    public static func decode(
        samples: [Float],
        configuration: Configuration,
        decode windowDecode: WindowDecoder
    ) async throws -> String {
        guard !samples.isEmpty, !CohereLoopGuard.isSilent(samples[...]) else {
            return ""
        }
        let ranges = windowRanges(totalSamples: samples.count, configuration: configuration)
        var chunks: [String] = []
        chunks.reserveCapacity(ranges.count)

        for range in ranges {
            try Task.checkCancellation()
            let slice = samples[range]
            guard !CohereLoopGuard.isSilent(slice) else { continue }
            var pcm = Array(slice)
            if configuration.minimumClipSamples > 0, pcm.count < configuration.minimumClipSamples {
                pcm.append(contentsOf: repeatElement(Float(0), count: configuration.minimumClipSamples - pcm.count))
            }
            let text = try await windowDecode(pcm).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                chunks.append(text)
            }
        }
        return stitchOverlappingChunks(chunks, maxOverlapWords: configuration.maxOverlapWords)
    }

    /// Joins chunk transcripts from fixed-overlap windows, deduplicating repeated boundary phrases
    /// case-insensitively while preserving original casing/punctuation. Uses multi-word boundary
    /// matching (or a single non-trivial word >= 5 chars to avoid collapsing short repeated words
    /// like "go" across a pause) plus a CJK character-overlap fallback when chunks lack whitespace.
    public static func stitchOverlappingChunks(_ chunks: [String], maxOverlapWords: Int = 8) -> String {
        let nonEmpty = chunks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = nonEmpty.first else { return "" }
        if nonEmpty.count == 1 { return first }

        var result = first
        for next in nonEmpty.dropFirst() {
            let accWords = result.split(whereSeparator: \.isWhitespace).map(String.init)
            let nextWords = next.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !nextWords.isEmpty else { continue }

            // CJK / no-whitespace fallback: deduplicate >= 3 overlapping boundary characters.
            if accWords.count == 1 || nextWords.count == 1,
               containsCJK(result) && containsCJK(next) {
                let overlapChars = matchingBoundaryCharCount(suffixOf: result, prefixOf: next, minChars: 3, maxChars: 16)
                result += String(next.dropFirst(overlapChars))
                continue
            }

            let overlap = matchingBoundaryWordCount(
                suffixOf: accWords,
                prefixOf: nextWords,
                maxWords: maxOverlapWords
            )
            let remainder = nextWords.dropFirst(overlap)
            if !remainder.isEmpty {
                result += " " + remainder.joined(separator: " ")
            }
        }
        return result
    }

    private static func matchingBoundaryWordCount(
        suffixOf left: [String],
        prefixOf right: [String],
        maxWords: Int
    ) -> Int {
        let limit = min(maxWords, left.count, right.count)
        guard limit > 0 else { return 0 }
        let leftNorm = left.suffix(limit).map(normalizedWord)
        let rightNorm = right.prefix(limit).map(normalizedWord)
        for span in stride(from: limit, through: 1, by: -1) {
            let leftSlice = Array(leftNorm.suffix(span))
            let rightSlice = Array(rightNorm.prefix(span))
            guard !leftSlice.contains(""), leftSlice == rightSlice else { continue }
            // Avoid collapsing two genuinely separate short words (e.g. "go" ... "go") at a seam;
            // require either >= 2 matching words or a single distinctive word (>= 5 characters).
            if span == 1, leftSlice[0].count < 5 {
                continue
            }
            return span
        }
        return 0
    }

    private static func matchingBoundaryCharCount(
        suffixOf left: String,
        prefixOf right: String,
        minChars: Int,
        maxChars: Int
    ) -> Int {
        let leftChars = Array(left)
        let rightChars = Array(right)
        let limit = min(maxChars, leftChars.count, rightChars.count)
        guard limit >= minChars else { return 0 }
        for span in stride(from: limit, through: minChars, by: -1) {
            if Array(leftChars.suffix(span)) == Array(rightChars.prefix(span)) {
                return span
            }
        }
        return 0
    }

    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xAC00...0xD7AF:
                true
            default:
                false
            }
        }
    }

    private static func normalizedWord(_ token: String) -> String {
        token.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }
}
