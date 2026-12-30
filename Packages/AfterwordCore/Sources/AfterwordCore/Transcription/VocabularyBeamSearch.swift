import Accelerate
import Foundation

/// Beam search over a decoder's logits that leans towards the terms of a `VocabularyBiasTrie`. It only chooses: the
/// caller runs the decoder for `active`, one row a hypothesis, and gives back the logits.
///
/// One of the hypotheses is always the plain text: the likeliest token at each step. Another one wins only with more of a
/// term in it. A beam search by itself also rewrites clips without any term, and leaves small words out.
public struct VocabularyBeamSearch: Sendable {
    public static let width = 4
    /// Tokens looked at per row, besides those that go on with a term. More than `width`: the likeliest few may all
    /// give back what a term had lent, and lose to one that doesn't.
    private static let candidates = 2 * width

    public struct Hypothesis: Sendable {
        public fileprivate(set) var tokens: [Int] = []
        /// The row of the last logits this one goes on from.
        public fileprivate(set) var parent = 0
        fileprivate var logProbability: Float = 0
        fileprivate var state = VocabularyBiasTrie.State()
        fileprivate var score: Float = 0
        fileprivate var isFinished = false
        fileprivate var isPlain = true
    }

    /// The hypotheses to run the decoder for next, the best first; none at the end.
    public private(set) var active = [Hypothesis()]
    /// The best `width`, finished or not, the best first.
    private var hypotheses = [Hypothesis()]
    private var plain = Hypothesis()
    private let trie: VocabularyBiasTrie
    private let weight: Float
    private let end: Int
    private let maximumTokens: Int
    private let firstTokens: [Int]
    private var probabilities: [Float]

    /// - Parameters:
    ///   - end: The token that ends the text.
    ///   - maximumTokens: Where a hypothesis stops without it.
    public init(trie: VocabularyBiasTrie, weight: Float, vocabulary: Int, end: Int, maximumTokens: Int) {
        self.trie = trie
        self.weight = VocabularyBiasTrie.clampedWeight(weight)
        self.end = end
        self.maximumTokens = maximumTokens
        firstTokens = trie.firstTokens.filter { $0 < vocabulary }.sorted()
        probabilities = [Float](repeating: 0, count: vocabulary)
    }

    /// The best text, and whether it came to its end. One that was cut off wins over a less likely one that did: a caller
    /// has to know that the decoder ran on.
    public var best: (tokens: [Int], isFinished: Bool) {
        func weights(_ hypothesis: Hypothesis) -> Int { trie.finish(hypothesis.state).weights }
        func settled(_ hypothesis: Hypothesis) -> Float {
            hypothesis.logProbability + weight * Float(weights(hypothesis))
        }
        let leaning = hypotheses.max { settled($0) < settled($1) }
        let best = leaning.flatMap { weights($0) > weights(plain) && settled($0) > settled(plain) ? $0 : nil } ?? plain
        return (best.tokens, best.isFinished)
    }

    /// Extends every active hypothesis by one token and keeps the best `width`, finished ones among them, and the plain one.
    ///
    /// `logits`: a row of the whole vocabulary for each of `active`, in its order.
    public mutating func advance(logits: UnsafeBufferPointer<Float>) {
        let vocabulary = probabilities.count
        precondition(logits.count >= active.count * vocabulary)
        var next = hypotheses.filter(\.isFinished)
        for (row, hypothesis) in active.enumerated() {
            let logits = UnsafeBufferPointer(rebasing: logits[row * vocabulary..<(row + 1) * vocabulary])
            let total = logSum(logits)
            let likeliest = Self.highest(Self.candidates, of: logits.indices, in: logits)
            var tokens = Set(likeliest)
            tokens.formUnion(Self.highest(Self.candidates, of: firstTokens, in: logits))
            tokens.formUnion(trie.continuations(of: hypothesis.state).filter { $0 < vocabulary })
            tokens.insert(end)
            // Sorted, so equal scores come out the same way every time.
            for token in tokens.sorted() {
                var extended = hypothesis
                extended.parent = row
                extended.isPlain = hypothesis.isPlain && token == likeliest.first
                extended.logProbability += logits[token] - total
                if token == end {
                    extended.isFinished = true
                    extended.state = trie.finish(hypothesis.state)
                } else {
                    extended.tokens.append(token)
                    extended.state = trie.advance(hypothesis.state, by: token)
                }
                extended.score = extended.logProbability + weight * Float(extended.state.weights)
                if extended.isPlain { plain = extended }
                let place = next.firstIndex { $0.score < extended.score } ?? next.count
                guard place < Self.width else { continue }
                next.insert(extended, at: place)
                if next.count > Self.width { next.removeLast() }
            }
        }
        if !plain.isFinished, !next.contains(where: \.isPlain) {
            next = next.prefix(Self.width - 1) + [plain]
        }
        hypotheses = next
        active = next.filter { !$0.isFinished && $0.tokens.count < maximumTokens }
    }

    /// log Σ exp, which makes the logits of different rows comparable.
    private mutating func logSum(_ logits: UnsafeBufferPointer<Float>) -> Float {
        guard let base = logits.baseAddress else { return 0 }
        var top: Float = 0, sum: Float = 0, count = Int32(logits.count)
        vDSP_maxv(base, 1, &top, vDSP_Length(logits.count))
        var offset = -top
        probabilities.withUnsafeMutableBufferPointer { probabilities in
            let output = probabilities.baseAddress!
            vDSP_vsadd(base, 1, &offset, output, 1, vDSP_Length(logits.count))
            vvexpf(output, output, &count)
            vDSP_sve(output, 1, &sum, vDSP_Length(logits.count))
        }
        return top + log(sum)
    }

    /// The `count` tokens with the highest logits, the lowest id first among equals.
    private static func highest(_ count: Int, of tokens: some Sequence<Int>, in logits: UnsafeBufferPointer<Float>) -> [Int] {
        var best: [(logit: Float, token: Int)] = []
        best.reserveCapacity(count + 1)
        var floor = -Float.infinity
        for token in tokens where logits[token] > floor {
            let logit = logits[token]
            best.insert((logit, token), at: best.firstIndex { $0.logit < logit } ?? best.count)
            if best.count > count { best.removeLast() }
            if best.count == count { floor = best[count - 1].logit }
        }
        return best.map(\.token)
    }
}
