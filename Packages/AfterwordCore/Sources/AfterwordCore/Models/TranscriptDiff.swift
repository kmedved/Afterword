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
}

/// Summary and ordered inline spans comparing a base transcript against another engine's transcript.
public struct TranscriptDiffResult: Sendable, Equatable {
    public let spans: [TranscriptDiffSpan]
    public let unchangedWords: Int
    public let removedWords: Int
    public let addedWords: Int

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
/// `Parakeet` or `Whisper`). Two transcripts that differ in thousands of places are compared a stretch at a time, so
/// even hours of speech take bounded memory.
public enum TranscriptDiff {
    public static func compare(base: Transcript, other: Transcript) -> TranscriptDiffResult {
        compare(baseText: base.plainText, otherText: other.plainText)
    }

    public static func compare(baseText: String, otherText: String) -> TranscriptDiffResult {
        let a = tokenize(baseText)
        let b = tokenize(otherText)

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

        var midA = a[prefix..<(a.count - suffix)]
        var midB = b[prefix..<(b.count - suffix)]
        while !midA.isEmpty || !midB.isEmpty {
            let stretch = myersDiff(Array(midA), Array(midB), maxEdits: 1_000)
            ops += stretch
            midA = midA.dropFirst(stretch.count { $0.0 != .added })
            midB = midB.dropFirst(stretch.count { $0.0 != .removed })
        }

        for i in (a.count - suffix)..<a.count {
            ops.append((.equal, a[i]))
        }

        return coalesce(ops)
    }

    private static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Standard Myers O(ND) shortest edit script, for as far as `maxEdits` edits reach: its memory grows with their
    /// square. The caller goes on from there.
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

        var finalD = maxD
        var isComplete = false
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
                    finalD = d
                    isComplete = true
                    break outer
                }
                k += 2
            }
        }

        // Where the script ends: at the end of both texts, or as far into them as any path got.
        var x = n
        var y = m
        if !isComplete {
            let ends = stride(from: -maxD, through: maxD, by: 2).map { k in (x: v[k + offset], y: v[k + offset] - k) }
            guard let furthest = ends.filter({ $0.x <= n && $0.y <= m }).max(by: { $0.x + $0.y < $1.x + $1.y }) else {
                return a.map { (.removed, $0) } + b.map { (.added, $0) }
            }
            (x, y) = furthest
        }

        // Backtrack shortest edit script.
        var reversedOps: [(TranscriptDiffSpan.Kind, String)] = []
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
