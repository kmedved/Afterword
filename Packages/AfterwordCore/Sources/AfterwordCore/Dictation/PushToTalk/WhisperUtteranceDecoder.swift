import Foundation

/// Mac push-to-talk final recognition, independent of the energy thresholds used for previews.
/// The only silence check is the -60 dBFS peak guard. Keep the captured 16 kHz samples at their
/// original gain and split only at the engine's window limit.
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
        /// Two seconds of quick speech can contain more than eight words. Inspect up to
        /// twelve by default, including short function words.
        public var maxOverlapWords: Int

        public init(
            maxWindowSamples: Int,
            overlapSamples: Int = 2 * CohereLoopGuard.sampleRate,
            minimumClipSamples: Int = 0,
            maxOverlapWords: Int = 12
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

    /// The same overlapping windows as `windowRanges`, ready as soon as the mic fills them.
    /// Only the overlap and the incomplete window need to survive until key-up.
    public struct WindowBuffer: Sendable {
        private let configuration: Configuration
        private var pending = [Float]()
        public private(set) var totalSamples = 0

        public init(configuration: Configuration) {
            self.configuration = configuration
        }

        public mutating func append(_ samples: ArraySlice<Float>) -> [[Float]] {
            totalSamples += samples.count
            pending.append(contentsOf: samples)
            let size = configuration.maxWindowSamples
            var windows = [[Float]]()
            while pending.count >= size {
                windows.append(Array(pending.prefix(size)))
                pending.removeFirst(size - configuration.overlapSamples)
            }
            return windows
        }

        /// The incomplete window so far, overlap included.
        public var openWindow: [Float]? { pending.isEmpty ? nil : pending }

        public mutating func takeTail() -> [Float]? {
            defer { pending = [] }
            // If the last sample ended a full window, the remaining overlap is already decoded.
            let alreadyDecoded = totalSamples >= configuration.maxWindowSamples ? configuration.overlapSamples : 0
            return pending.count > alreadyDecoded ? pending : nil
        }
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

    /// Decodes a complete window or an already buffered utterance.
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
    /// A word misheard at the cut is set aside when three or more words beside it match exactly.
    public static func stitchOverlappingChunks(_ chunks: [String], maxOverlapWords: Int = 12) -> String {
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
            if overlap > 0 {
                let remainder = nextWords.dropFirst(overlap)
                guard !remainder.isEmpty else { continue }
                // A hard window edge can supply an artificial period mid-sentence.
                // Trust the copy that heard the next word when both agree on the words.
                if overlap >= 2, result.last == ".", nextWords[overlap - 1].last?.isLetter == true,
                   remainder.first?.first?.isLowercase == true {
                    result.removeLast()
                }
                result += " " + remainder.joined(separator: " ")
                continue
            }

            // The decoder can guess a dangling connective at the cut. Only replace
            // those after a long, exact lead-in. Keep any conflicting content words,
            // including names, quantities and negations.
            var joined = false
            for clipped in 1...2 where accWords.count >= clipped + 3 {
                guard accWords.suffix(clipped).allSatisfy({
                    ["a", "an", "the", "and", "or", "but", "about", "of", "to"].contains(normalizedWord($0))
                }) else { continue }
                let prefix = Array(accWords.dropLast(clipped))
                let anchor = matchingBoundaryWordCount(
                    suffixOf: prefix, prefixOf: nextWords, maxWords: maxOverlapWords - clipped
                )
                guard anchor >= max(3, 2 * clipped), nextWords.count > anchor + clipped,
                      nextWords.prefix(anchor).contains(where: { normalizedWord($0).count >= 5 }) else { continue }
                result = (prefix.dropLast(anchor) + nextWords).joined(separator: " ")
                joined = true
                break
            }
            if joined { continue }
            if let clipped = joinAcrossClippedWords(accWords, nextWords, maxWords: maxOverlapWords) {
                result = clipped
            } else {
                result += " " + next
            }
        }
        return result
    }

    /// The join when a word cut by a window edge was misheard, so the shared phrase doesn't reach that edge: the
    /// left window's last word is only the start of what the right one heard there ("change" for "changes"), or the
    /// right window's first word is only the end of what the left one heard ("For" for "before"). Both copies of the
    /// phrase between them must agree on three words or more. Anything else is taken as said twice, and stays.
    private static func joinAcrossClippedWords(_ left: [String], _ right: [String], maxWords: Int) -> String? {
        for (cutLeft, cutRight) in [(1, 0), (0, 1), (1, 1)] {
            let heard = Array(left.dropLast(cutLeft))
            let next = Array(right.dropFirst(cutRight))
            let overlap = matchingBoundaryWordCount(suffixOf: heard, prefixOf: next, maxWords: maxWords)
            guard overlap >= 3 else { continue }
            if cutLeft == 1 {
                guard next.count > overlap else { continue }
                let clipped = normalizedWord(left[left.count - 1])
                let whole = normalizedWord(next[overlap])
                guard !clipped.isEmpty, !whole.isEmpty, whole.hasPrefix(clipped) || clipped.hasPrefix(whole) else { continue }
            }
            if cutRight == 1 {
                guard heard.count > overlap else { continue }
                let clipped = normalizedWord(right[0])
                let whole = normalizedWord(heard[heard.count - overlap - 1])
                guard !clipped.isEmpty, !whole.isEmpty, whole.hasSuffix(clipped) || clipped.hasSuffix(whole)
                    || (clipped.count >= 3 && whole.contains(clipped)) else { continue }
            }
            // The right window heard the phrase through to its end. Only its first word keeps the left copy, which
            // isn't capitalized as the start of a window.
            return (heard.dropLast(overlap - 1) + next.dropFirst(1)).joined(separator: " ")
        }
        return nil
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
