import Foundation
import Synchronization

/// Writes phrases said as whole words, in any case, as their listed spelling, in one pass over the text
/// however many phrases there are. A phrase's words may have any whitespace between them, and a match
/// never sits inside a longer word, number, address, path or tag ("ops+alerts@example.com" keeps "ops").
struct PhraseReplacer: Sendable {
    struct Rule: Sendable {
        let phrase: String
        let replacement: String
        /// Asked about the phrase before it's replaced; a common word stays as said.
        var unlessCommonWord = false
    }

    private struct Compiled: Sendable {
        let words: [[UInt32]]
        let rule: Rule
    }

    private let rules: [Compiled]
    /// Rules by the first character of their phrase.
    private var byFirst: [UInt32: [Int]] = [:]

    private let crossesLines: Bool

    /// `rules`, most important first: where two overlap, the earlier one wins. Rules that write their own phrase
    /// only change its case, so those all apply ("Mac Studio" and "Studio Display") and the later one has the
    /// last word. `crossesLines` lets a line break stand between a phrase's words.
    init(_ rules: [Rule], crossesLines: Bool) {
        self.crossesLines = crossesLines
        self.rules = rules.compactMap { rule in
            let words = rule.phrase.split(whereSeparator: \.isWhitespace).map { $0.unicodeScalars.map(Self.folded) }
            return words.isEmpty ? nil : Compiled(words: words, rule: rule)
        }
        for (index, rule) in self.rules.enumerated() { byFirst[rule.words[0][0], default: []].append(index) }
    }

    func replacing(in text: String, isCommonWord: ((String) -> Bool)? = nil) -> String {
        guard !rules.isEmpty else { return text }
        var scalars = Array(text.unicodeScalars)
        let folded = scalars.map(Self.folded)
        var found: [(rule: Int, range: Range<Int>)] = []
        for start in folded.indices where start == 0 || !Self.blocksStart(scalars[start - 1]) {
            for rule in byFirst[folded[start]] ?? [] {
                if let end = end(of: rules[rule].words, at: start, folded, scalars) { found.append((rule, start..<end)) }
            }
        }
        guard !found.isEmpty else { return text }

        var taken: [(rule: Int, range: Range<Int>)] = []
        for match in found.sorted(by: { ($0.rule, $0.range.lowerBound) < ($1.rule, $1.range.lowerBound) })
        where !taken.contains(where: { $0.range.overlaps(match.range) }) {
            let rule = rules[match.rule].rule
            if rule.unlessCommonWord, isCommonWord?(rule.phrase.lowercased()) == true { continue }
            guard rule.phrase == rule.replacement else { taken.append(match); continue }
            var at = match.range.lowerBound
            for scalar in rule.phrase.unicodeScalars where !scalar.properties.isWhitespace {
                while scalars[at].properties.isWhitespace { at += 1 }
                scalars[at] = scalar
                at += 1
            }
        }

        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)
        var cursor = 0
        for match in taken.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            output.append(contentsOf: scalars[cursor..<match.range.lowerBound])
            cursor = match.range.upperBound
            let replacement = rules[match.rule].rule.replacement
            output.append(contentsOf: replacement.unicodeScalars)
            // A phrase replaced with nothing leaves its two spaces as one.
            if replacement.isEmpty, output.last == " " || output.isEmpty, cursor < scalars.count, scalars[cursor] == " " {
                cursor += 1
            }
        }
        output.append(contentsOf: scalars[cursor...])
        return String(output)
    }

    /// Where `words` said one after another from `start` end, or nil.
    private func end(of words: [[UInt32]], at start: Int, _ folded: [UInt32], _ scalars: [Unicode.Scalar]) -> Int? {
        var at = start
        for (number, word) in words.enumerated() {
            if number > 0 {
                let gap = at
                while at < scalars.count, scalars[at].properties.isWhitespace { at += 1 }
                if at == gap || (!crossesLines && scalars[gap..<at].contains("\n")) { return nil }
            }
            guard at + word.count <= folded.count else { return nil }
            for scalar in word {
                if folded[at] != scalar { return nil }
                at += 1
            }
        }
        guard at < scalars.count else { return at }
        if Self.isWord(scalars[at]) || scalars[at] == "_" { return nil }
        guard at + 1 < scalars.count else { return at }
        switch scalars[at] {
        case "'", "’": return Self.isLetter(scalars[at + 1]) ? nil : at
        case "@", "/", "+", ".": return Self.isWord(scalars[at + 1]) ? nil : at
        default: return at
        }
    }

    private static func blocksStart(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "_", "'", "’", "@", ".", "/", "+", "-": true
        default: isWord(scalar)
        }
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return (65...90).contains(scalar.value) || (97...122).contains(scalar.value) }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return isLetter(scalar) || (48...57).contains(scalar.value) }
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return isLetter(scalar)
        }
    }

    private static func folded(_ scalar: Unicode.Scalar) -> UInt32 {
        if scalar.isASCII { return (65...90).contains(scalar.value) ? scalar.value | 0x20 : scalar.value }
        let lower = scalar.properties.lowercaseMapping.unicodeScalars
        return lower.count == 1 ? lower.first!.value : scalar.value
    }
}

/// Keeps the last value built, so a dictionary is prepared once and not again for every dictation.
final class LastBuilt<Key: Equatable & Sendable, Value: Sendable>: Sendable {
    private let last = Mutex<(key: Key, value: Value)?>(nil)

    func value(for key: Key, build: () -> Value) -> Value {
        if let hit = last.withLock({ $0 }), hit.key == key { return hit.value }
        let value = build()
        last.withLock { $0 = (key, value) }
        return value
    }
}
