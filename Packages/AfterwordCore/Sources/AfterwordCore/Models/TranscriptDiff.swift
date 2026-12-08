import Foundation

/// A contiguous run of equal, removed, or added words produced by `TranscriptDiff`.
public struct TranscriptDiffSpan: Sendable, Equatable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Equatable, Hashable {
        case equal
        case removed
        case added
    }

    public let id: Int
    public let kind: Kind
    public let text: String
    public let wordCount: Int

    public init(id: Int, kind: Kind, text: String, wordCount: Int) {
        self.id = id
        self.kind = kind
        self.text = text
        self.wordCount = wordCount
    }
}

/// Summary and ordered inline spans comparing a base transcript against another engine's transcript.
public struct TranscriptDiffResult: Sendable, Equatable {
    public let spans: [TranscriptDiffSpan]
    public let unchangedWords: Int
    public let removedWords: Int
    public let addedWords: Int

    public init(spans: [TranscriptDiffSpan], unchangedWords: Int, removedWords: Int, addedWords: Int) {
        self.spans = spans
        self.unchangedWords = unchangedWords
        self.removedWords = removedWords
        self.addedWords = addedWords
    }

    public var isIdentical: Bool {
        removedWords == 0 && addedWords == 0
    }

    /// Fraction of changed words over total base + added words (`0.0 ... 100.0`).
    public var changePercentage: Double {
        let denom = max(1, unchangedWords + max(removedWords, addedWords))
        return Double(max(removedWords, addedWords)) * 100.0 / Double(denom)
    }

    /// Plain Markdown diff suitable for pasting into notes or issues.
    public func markdownSummary(baseLabel: String, compareLabel: String) -> String {
        var header = "### Transcript Diff: \(baseLabel) → \(compareLabel)\n"
        header += "Unchanged: \(unchangedWords) · Removed: \(removedWords) · Added: \(addedWords)\n\n"
        let body = spans.map { span -> String in
            switch span.kind {
            case .equal: return span.text
            case .removed: return "~~\(span.text)~~"
            case .added: return "**\(span.text)**"
            }
        }.joined(separator: " ")
        return header + body + "\n"
    }
}

/// Deterministic word-level Myers O(ND) diff between two transcripts or text strings.
///
/// Designed for side-by-side / inline multi-engine transcript comparison (e.g., `Cohere` vs
/// `Parakeet` or `Whisper`). Bounded so even hour-long transcripts diff quickly in O(ND) space.
public enum TranscriptDiff {
    public static func compare(base: Transcript, other: Transcript) -> TranscriptDiffResult {
        compare(baseText: base.plainText, otherText: other.plainText)
    }

    public static func compare(baseText: String, otherText: String) -> TranscriptDiffResult {
        let a = tokenize(baseText)
        let b = tokenize(otherText)

        if a.isEmpty && b.isEmpty {
            return TranscriptDiffResult(spans: [], unchangedWords: 0, removedWords: 0, addedWords: 0)
        }
        if a.isEmpty {
            let span = TranscriptDiffSpan(id: 0, kind: .added, text: b.joined(separator: " "), wordCount: b.count)
            return TranscriptDiffResult(spans: [span], unchangedWords: 0, removedWords: 0, addedWords: b.count)
        }
        if b.isEmpty {
            let span = TranscriptDiffSpan(id: 0, kind: .removed, text: a.joined(separator: " "), wordCount: a.count)
            return TranscriptDiffResult(spans: [span], unchangedWords: 0, removedWords: a.count, addedWords: 0)
        }

        // Trim common prefix and suffix first (fast path for identical or near-identical transcripts).
        var prefix = 0
        let minLen = min(a.count, b.count)
        while prefix < minLen && a[prefix] == b[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minLen - prefix) && a[a.count - 1 - suffix] == b[b.count - 1 - suffix] {
            suffix += 1
        }

        var ops: [(TranscriptDiffSpan.Kind, String)] = []
        ops.reserveCapacity(a.count + b.count)

        for i in 0..<prefix {
            ops.append((.equal, a[i]))
        }

        let midA = Array(a[prefix..<(a.count - suffix)])
        let midB = Array(b[prefix..<(b.count - suffix)])
        if !midA.isEmpty || !midB.isEmpty {
            let midOps = myersDiff(midA, midB, maxEdits: 2_000)
            ops.append(contentsOf: midOps)
        }

        for i in (a.count - suffix)..<a.count {
            ops.append((.equal, a[i]))
        }

        return coalesce(ops)
    }

    private static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Standard Myers O(ND) shortest edit script with a bounded edit budget (`maxEdits`) so
    /// completely unrelated multi-hour transcripts never blow up memory or time.
    private static func myersDiff(
        _ a: [String],
        _ b: [String],
        maxEdits: Int
    ) -> [(TranscriptDiffSpan.Kind, String)] {
        let n = a.count
        let m = b.count
        if n == 0 { return b.map { (.added, $0) } }
        if m == 0 { return a.map { (.removed, $0) } }

        let maxD = min(n + m, maxEdits)
        let offset = maxD
        var v = [Int](repeating: 0, count: 2 * maxD + 1)
        var trace: [[Int]] = []
        trace.reserveCapacity(min(maxD + 1, 256))

        var foundD: Int?
        outer: for d in 0...maxD {
            trace.append(v)
            var k = -d
            while k <= d {
                var x: Int
                if k == -d || (k != d && v[k - 1 + offset] < v[k + 1 + offset]) {
                    x = v[k + 1 + offset]
                } else {
                    x = v[k - 1 + offset] + 1
                }
                var y = x - k
                while x < n && y < m && a[x] == b[y] {
                    x += 1
                    y += 1
                }
                v[k + offset] = x
                if x >= n && y >= m {
                    foundD = d
                    break outer
                }
                k += 2
            }
        }

        guard let finalD = foundD else {
            // Budget exceeded on two very divergent huge texts: emit clean delete-then-insert block.
            return a.map { (.removed, $0) } + b.map { (.added, $0) }
        }

        // Backtrack shortest edit script.
        var reversedOps: [(TranscriptDiffSpan.Kind, String)] = []
        var x = n
        var y = m
        for d in stride(from: finalD, through: 0, by: -1) {
            let prevV = trace[d]
            let k = x - y
            let prevK: Int
            if k == -d || (k != d && prevV[k - 1 + offset] < prevV[k + 1 + offset]) {
                prevK = k + 1
            } else {
                prevK = k - 1
            }
            let prevX = prevV[prevK + offset]
            let prevY = prevX - prevK

            while x > prevX && y > prevY {
                reversedOps.append((.equal, a[x - 1]))
                x -= 1
                y -= 1
            }
            if d > 0 {
                if x == prevX {
                    reversedOps.append((.added, b[y - 1]))
                    y -= 1
                } else {
                    reversedOps.append((.removed, a[x - 1]))
                    x -= 1
                }
            }
        }
        return reversedOps.reversed()
    }

    private static func coalesce(_ ops: [(TranscriptDiffSpan.Kind, String)]) -> TranscriptDiffResult {
        var spans: [TranscriptDiffSpan] = []
        var unchanged = 0
        var removed = 0
        var added = 0

        var currentKind: TranscriptDiffSpan.Kind?
        var currentWords: [String] = []

        func flush() {
            guard let kind = currentKind, !currentWords.isEmpty else { return }
            spans.append(
                TranscriptDiffSpan(
                    id: spans.count,
                    kind: kind,
                    text: currentWords.joined(separator: " "),
                    wordCount: currentWords.count
                )
            )
            currentWords.removeAll(keepingCapacity: true)
        }

        for (kind, word) in ops {
            switch kind {
            case .equal: unchanged += 1
            case .removed: removed += 1
            case .added: added += 1
            }
            if currentKind == kind {
                currentWords.append(word)
            } else {
                flush()
                currentKind = kind
                currentWords = [word]
            }
        }
        flush()

        return TranscriptDiffResult(
            spans: spans,
            unchangedWords: unchanged,
            removedWords: removed,
            addedWords: added
        )
    }
}
