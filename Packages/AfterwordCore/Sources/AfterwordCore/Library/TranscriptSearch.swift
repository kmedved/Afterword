import Foundation

// A library search inside the recordings it found: which segments hold the words, so the Mac and the iPhone can show
// the line and go to its moment.

/// The words a library search looks for in transcripts, without its structured terms (`tag:`, `source:`…).
public struct TranscriptSearch: Sendable, Equatable {
    public let text: String

    /// Nil when there are no words to look for.
    public init?(query: String) {
        text = LibrarySearch.parse(query).text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
    }

    /// Every place the words are in `line`, found the way the library list finds them (`SearchText`).
    public func ranges(in line: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        while let range = firstRange(in: line, from: ranges.last?.upperBound), !range.isEmpty { ranges.append(range) }
        return ranges
    }

    /// The start of the segment, or for words further in, the part of it around them, on one line.
    public func excerpt(of segment: TranscriptSegment, before: Int = 40, limit: Int = 220) -> String {
        let line = segment.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        guard let found = firstRange(in: line),
              let cut = line.index(found.lowerBound, offsetBy: -before, limitedBy: line.startIndex), cut > line.startIndex
        else { return String(line.prefix(limit)) }
        // From the next whole word on, unless that is past the words found.
        let start = line[cut..<found.lowerBound].firstIndex(of: " ").map(line.index(after:)) ?? cut
        return "…" + line[start...].prefix(limit)
    }

    /// The first segment with the words: in the transcript shown by default when it has them, else in another engine's.
    public func firstMatch(in recording: StoredRecording, preferredEngineID: String? = nil) -> TranscriptSearchMatch? {
        // Most rows a search lists by title or tag have none of its words: don't read every line to learn that.
        guard recording.contentContains(SearchText(text)) else { return nil }
        let preferred = recording.preferredTranscript(preferredEngineID: preferredEngineID)
        let others = recording.transcriptsByEngine.sorted { $0.key < $1.key }.map(\.value).filter { $0.engine != preferred?.engine }
        for transcript in [preferred].compactMap({ $0 }) + others {
            if let segment = transcript.segments.first(where: matches) {
                return TranscriptSearchMatch(engine: transcript.engine, segment: segment)
            }
        }
        return nil
    }

    fileprivate func matches(_ segment: TranscriptSegment) -> Bool {
        firstRange(in: segment.text) != nil
    }

    private func firstRange(in line: String, from start: String.Index? = nil) -> Range<String.Index>? {
        line.range(of: text, options: .caseInsensitive, range: (start ?? line.startIndex)..<line.endIndex, locale: .current)
    }
}

/// Where a library search found its words in one recording.
public struct TranscriptSearchMatch: Sendable, Equatable {
    public let engine: String
    public let segment: TranscriptSegment
}

/// Every segment of the transcript on screen that holds the words searched for, and the one shown now.
public struct TranscriptMatches: Sendable, Equatable {
    public let search: TranscriptSearch
    /// In the transcript's order, never empty.
    public let segments: [TranscriptSegment]
    public private(set) var position = 0
    /// Goes up with every `move`, so going "on" from the only match still counts as a change and shows it again.
    private var moves = 0

    public var current: TranscriptSegment { segments[position] }

    /// Nil when the transcript doesn't have the words.
    public init?(_ search: TranscriptSearch, in transcript: Transcript) {
        self.search = search
        segments = transcript.segments.filter(search.matches)
        if segments.isEmpty { return nil }
    }

    /// The next match, or with a negative `step` an earlier one, going round at either end.
    public mutating func move(by step: Int) {
        let count = segments.count
        position = ((position + step) % count + count) % count
        moves += 1
    }

    /// These matches, still on the segment `previous` was on when it is one of them, so typing another letter or
    /// renaming a speaker doesn't jump away from it.
    public func keepingPlace(of previous: TranscriptMatches?) -> TranscriptMatches {
        guard let previous, let same = segments.firstIndex(of: previous.current) else { return self }
        var moved = self
        moved.position = same
        moved.moves = previous.moves
        return moved
    }
}
