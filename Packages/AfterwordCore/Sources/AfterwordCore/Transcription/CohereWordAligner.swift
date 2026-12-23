#if os(macOS)
import Foundation

/// Word times for one decoded Cohere window: a CTC Viterbi alignment of the decoder's text (80 ms frames),
/// sharpened by the model's 10 ms word-boundary head.
public enum CohereWordAligner {
    /// - Parameters:
    ///   - ctcLogits: `[encoderFrames, alignment.ctc_classes]`.
    ///   - boundaryLogits: `[melFrames, 2]`, the start and end score of every 10 ms frame.
    public static func alignWords(
        in text: String,
        pieceToID: [String: Int],
        ctcLogits: UnsafePointer<Float>,
        boundaryLogits: UnsafePointer<Float>,
        alignment: CohereMetalIndex.AlignmentConfig,
        encoderFrames: Int,
        melFrames: Int,
        offsetMs: Int
    ) -> [TimedTextPiece] {
        // Only what follows whitespace carries the word mark, as in the text the model learned.
        let words = text.split(whereSeparator: \.isWhitespace).flatMap { word in
            timedUnits(of: String(word)).enumerated().map { (text: $1, startsWord: $0 == 0) }
        }
        guard !words.isEmpty, encoderFrames > 0, melFrames > 0 else { return [] }

        let blank = alignment.blank
        let minDuration = alignment.boundary_min_duration_frames
        var tokens: [Int] = []
        let tokenRanges = words.map { word -> Range<Int> in
            let start = tokens.count
            tokens += ctcTokens(for: word.text, startsWord: word.startsWord, pieceToID: pieceToID, blank: blank)
            return start..<tokens.count
        }
        guard !tokens.isEmpty else {
            return [TimedTextPiece(startMs: offsetMs, endMs: offsetMs + melFrames * 10, text: text)]
        }
        let frames = tokenFrames(
            tokens, blank: blank, logits: ctcLogits, classes: alignment.ctc_classes, frameCount: encoderFrames
        )

        // Coarse word spans in 10 ms frames. A word with no CTC token (punctuation) sits at the last word's end.
        var spans: [(start: Int, end: Int)] = []
        var lastEnd = 0
        for range in tokenRanges {
            guard !range.isEmpty else {
                spans.append((lastEnd, min(melFrames, lastEnd + minDuration)))
                continue
            }
            let covered = frames[range].compactMap { $0 }
            let firstFrame = covered.map(\.lowerBound).min() ?? encoderFrames - 1
            let endFrame = max(firstFrame + 1, covered.map(\.upperBound).max() ?? 0)
            let start = min(melFrames - 1, firstFrame * 8)
            lastEnd = min(melFrames, max(start + minDuration, endFrame * 8))
            spans.append((start, lastEnd))
        }

        /// The highest-scoring frame in `range` for the start (0) or end (1) of a word.
        func peak(_ column: Int, in range: ClosedRange<Int>) -> Int {
            range.reduce(range.lowerBound) { best, frame in
                boundaryLogits[frame * 2 + column] > boundaryLogits[best * 2 + column] ? frame : best
            }
        }

        let halfWindow = max(4, alignment.boundary_window_frames / 2)
        var previousEnd = 0
        return zip(words, spans).enumerated().map { index, item in
            let (word, span) = item
            let nextStart = index + 1 < spans.count ? spans[index + 1].start : melFrames
            let startLow = max(previousEnd, span.start - halfWindow)
            let startHigh = min(melFrames - 1, span.start + halfWindow)
            let start = startLow <= startHigh ? peak(0, in: startLow...startHigh) : span.start
            let endLow = max(start + minDuration, span.end - halfWindow)
            let endHigh = min(melFrames - 1, nextStart + halfWindow / 2, span.end + halfWindow)
            var end = endLow <= endHigh ? peak(1, in: endLow...endHigh) : max(start + minDuration, span.end)
            end = min(melFrames, max(start + 1, end))
            previousEnd = end
            return TimedTextPiece(startMs: offsetMs + start * 10, endMs: offsetMs + end * 10, text: word.text)
        }
    }

    /// The parts of `text` that get their own time: whitespace-separated words, and every Han or Kana character
    /// (with the punctuation after it), since Chinese and Japanese are written without spaces.
    static func timedUnits(of text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).flatMap { word -> [String] in
            var units: [String] = []
            var unit = ""
            var canSplit = false // the unit so far ends in Han or Kana, and punctuation at most after that
            for character in word {
                if canSplit, character.isHanOrKana {
                    units.append(unit)
                    unit = ""
                }
                unit.append(character)
                canSplit = character.isHanOrKana || (canSplit && !character.isLetter && !character.isNumber)
            }
            return units + [unit]
        }
    }

    /// Greedy longest-match CTC pieces for one unit; a character without a piece is its UTF-8 bytes. The word mark
    /// never is: alone it is the CTC blank, and three more tokens a character are more than the frames can hold.
    private static func ctcTokens(for word: String, startsWord: Bool, pieceToID: [String: Int], blank: Int) -> [Int] {
        let cleaned = word.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
        guard !cleaned.isEmpty else { return [] }
        let mark: Character = "\u{2581}"
        let characters = (startsWord ? [mark] : []) + Array(cleaned)
        var tokens: [Int] = []
        var position = 0
        while position < characters.count {
            let longest = min(20, characters.count - position)
            let match = stride(from: longest, through: 1, by: -1).lazy.compactMap { length -> (id: Int, length: Int)? in
                guard let id = pieceToID[String(characters[position..<(position + length)])], id != blank else { return nil }
                return (id, length)
            }.first
            if let match {
                tokens.append(match.id)
                position += match.length
            } else {
                if characters[position] != mark {
                    for byte in String(characters[position]).utf8 {
                        if let id = pieceToID[String(format: "<0x%02X>", byte)], id != blank { tokens.append(id) }
                    }
                }
                position += 1
            }
        }
        return tokens
    }

    /// The encoder frames each token covers on the best CTC path through `tokens` with blanks between them; nil for a
    /// token the path never reaches (more tokens than frames).
    private static func tokenFrames(
        _ tokens: [Int],
        blank: Int,
        logits: UnsafePointer<Float>,
        classes: Int,
        frameCount: Int
    ) -> [Range<Int>?] {
        let neededIDs = Array(Set(tokens + [blank]))
        let columns = Dictionary(uniqueKeysWithValues: neededIDs.enumerated().map { ($1, $0) })
        let columnCount = neededIDs.count
        // Raw logits, not log-probabilities: the softmax normaliser is the same for every path through a frame, so
        // it can't change the best one. Subtracting the frame's largest needed logit keeps the running sums small.
        var scores = [Float](repeating: 0, count: frameCount * columnCount)
        for t in 0..<frameCount {
            let row = logits + t * classes
            var top = -Float.infinity
            for id in neededIDs { top = max(top, row[id]) }
            for (column, id) in neededIDs.enumerated() { scores[t * columnCount + column] = row[id] - top }
        }

        // States alternate blank, token, blank, ...: odd state 2i + 1 is token i.
        let stateCount = 2 * tokens.count + 1
        let stateToken = (0..<stateCount).map { $0 % 2 == 1 ? tokens[$0 / 2] : blank }
        let stateColumn = stateToken.map { columns[$0]! }
        var best = [Float](repeating: -1e20, count: stateCount)
        var next = best
        var previous = [Int32](repeating: 0, count: frameCount * stateCount)
        best[0] = scores[stateColumn[0]]
        best[1] = scores[stateColumn[1]]
        for t in 1..<frameCount {
            for s in 0..<stateCount {
                var from = s
                if s > 0, best[s - 1] > best[from] { from = s - 1 }
                // A blank between two different tokens may be skipped.
                if s > 1, stateToken[s] != blank, stateToken[s] != stateToken[s - 2], best[s - 2] > best[from] { from = s - 2 }
                next[s] = best[from] + scores[t * columnCount + stateColumn[s]]
                previous[t * stateCount + s] = Int32(from)
            }
            swap(&best, &next)
        }

        var state = best[stateCount - 2] > best[stateCount - 1] ? stateCount - 2 : stateCount - 1
        var frames = [Range<Int>?](repeating: nil, count: tokens.count)
        for t in stride(from: frameCount - 1, through: 0, by: -1) {
            if state % 2 == 1 {
                frames[state / 2] = t..<(frames[state / 2]?.upperBound ?? t + 1)
            }
            if t > 0 { state = Int(previous[t * stateCount + state]) }
        }
        return frames
    }
}
#endif
