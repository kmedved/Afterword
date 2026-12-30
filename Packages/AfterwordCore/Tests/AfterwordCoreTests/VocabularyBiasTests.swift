@testable import AfterwordCore
import Foundation
import Testing

/// A small vocabulary in the shape of Cohere's: control tokens, bytes, merges in order, then single characters.
private enum Tiny {
    static let end = 0
    static let pieces: [String] = {
        let bytes = (0..<256).map { String(format: "<0x%02X>", $0) }
        let merges = [
            "▁K", "al", "man", "▁Kal", "▁k", "▁kal", "▁mul", "ti", "▁B", "ib", "ig", "on", "▁b", "▁work", "stream", "▁the", "▁T",
            "▁play", "er", "ma", "st", "re", "am", "▁w", "or", "▁wor", "stre", "▁t", "he",
            "▁p", "la", "y", "▁pla", "▁m", "ul", "▁bot",
        ]
        let characters = ["▁"] + "abcdefghijklmnopqrstuvwxzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.,'-".map(String.init)
        return ["<|endoftext|>"] + bytes + merges + characters.filter { !merges.contains($0) }
    }()
    static let tokenizer = CoherePieceTokenizer(pieces: pieces)

    static func trie(_ terms: String...) -> VocabularyBiasTrie { VocabularyBiasTrie(terms: terms, tokenizer: tokenizer) }
    static func id(_ piece: String) -> Int { pieces.firstIndex(of: piece)! }

    static func read(_ pieces: String..., in trie: VocabularyBiasTrie) -> VocabularyBiasTrie.State {
        pieces.reduce(VocabularyBiasTrie.State()) { trie.advance($0, by: id($1)) }
    }

    /// Logits that give `chances` (natural log) and next to nothing to the rest.
    static func logits(_ rows: [[String: Float]]) -> [Float] {
        rows.flatMap { chances in
            var row = [Float](repeating: -40, count: pieces.count)
            for (piece, chance) in chances { row[piece == "end" ? end : id(piece)] = chance }
            return row
        }
    }

    /// Decodes with a table from the text so far to the next pieces' chances.
    static func decode(
        _ trie: VocabularyBiasTrie, weight: Float, maximumTokens: Int = 12, _ next: (String) -> [String: Float]
    ) -> (text: String, isFinished: Bool, widest: Int) {
        var search = VocabularyBeamSearch(
            trie: trie, weight: weight, vocabulary: pieces.count, end: end, maximumTokens: maximumTokens
        )
        func text(_ tokens: [Int]) -> String { tokens.map { pieces[$0] }.joined() }
        var widest = 0
        while !search.active.isEmpty {
            widest = max(widest, search.active.count)
            logits(search.active.map { next(text($0.tokens)) }).withUnsafeBufferPointer { search.advance(logits: $0) }
        }
        return (text(search.best.tokens), search.best.isFinished, widest)
    }
}

@Suite("Vocabulary bias trie")
struct VocabularyBiasTrieTests {
    @Test func tokenizesInMergeOrder() {
        #expect(Tiny.tokenizer.encode(" Kalman") == [Tiny.id("▁Kal"), Tiny.id("man")])
        #expect(Tiny.tokenizer.encode(" workstream") == [Tiny.id("▁work"), Tiny.id("stream")])
        // A character without a piece is its bytes.
        #expect(Tiny.tokenizer.encode("@é") == ["<0x40>", "<0xC3>", "<0xA9>"].map(Tiny.id))
    }

    @Test func leavesOutStopwordsAndShortWords() {
        for useless in ["the", "And", "of the", "up", "ab", "", "  ", "-"] {
            #expect(!VocabularyBiasTrie.isUseful(useless), "\(useless)")
            #expect(Tiny.trie(useless).isEmpty)
        }
        for useful in ["T3", "NBA", "Elo", "via T3", "Kalman", "work stream"] {
            #expect(VocabularyBiasTrie.isUseful(useful), "\(useful)")
        }
    }

    @Test func readsEachSpellingAtTheStartOfAWordOnly() {
        #expect(VocabularyBiasTrie.spellings(of: "Kalman") == ["Kalman", "kalman"])
        #expect(VocabularyBiasTrie.spellings(of: "workstream") == ["workstream", "Workstream"])
        #expect(VocabularyBiasTrie.spellings(of: "Git") == ["Git"])

        let trie = Tiny.trie("Kalman")
        #expect(Tiny.read("▁Kal", "man", in: trie).weights == 2)
        #expect(Tiny.read("▁kal", "man", in: trie).weights == 2)
        // Without its space after a hyphen, but not in the middle of a word.
        #expect(Tiny.read("▁the", "-", "K", in: trie).weights == 1)
        #expect(Tiny.read("▁the", "K", in: trie).weights == 0)
    }

    @Test func givesBackWhatAnUnfinishedTermHadLent() {
        let trie = Tiny.trie("Bibigon")
        let partial = Tiny.read("▁B", "ib", "ig", in: trie)
        #expect(partial.weights == 3)
        #expect(partial.earned == 0)
        #expect(trie.advance(partial, by: Tiny.id("er")).weights == 0)
        #expect(trie.finish(partial).weights == 0)
    }

    @Test func keepsWhatAFinishedTermEarned() {
        let trie = Tiny.trie("Kalman")
        let next = Tiny.read("▁Kal", "man", "▁the", "▁play", "er", in: trie)
        #expect(next.weights == 2)
        #expect(next.earned == 2)
        #expect(trie.finish(Tiny.read("▁Kal", "man", in: trie)).weights == 2)
        // Said twice, earned twice.
        #expect(Tiny.read("▁Kal", "man", "▁Kal", "man", ",", in: trie).weights == 4)
    }

    @Test func aTermInsideALongerWordEarnsNothing() {
        let trie = Tiny.trie("play")
        #expect(Tiny.read("▁play", "er", in: trie).weights == 0)
        #expect(Tiny.read("▁play", "▁the", in: trie).weights == 1)
        #expect(Tiny.read("▁play", "s", in: trie).weights == 1)
        #expect(Tiny.read("▁play", "s", "▁the", in: trie).earned == 1)
        #expect(trie.finish(Tiny.read("▁play", "s", in: trie)).earned == 1)
        // A word that keeps going after `s` ("plays" inside "playst...") never keeps the plural bonus.
        #expect(Tiny.read("▁play", "s", "t", in: trie).weights == 0)
        #expect(trie.finish(Tiny.read("▁play", "s", "t", in: trie)).earned == 0)
    }

    @Test func rejectsLongProseHintsBeforeTokenizing() {
        let prose = String(repeating: "Kalman ", count: 2_300) // ~16,100 chars
        #expect(!VocabularyBiasTrie.isUseful(prose))
        #expect(Tiny.trie(prose).isEmpty)
    }

    @Test func aLongerTermGoesOnFromAShorterOne() {
        let trie = Tiny.trie("Kalman", "Kalman player")
        let both = Tiny.read("▁Kal", "man", "▁play", in: trie)
        #expect(both.weights == 3)
        #expect(both.earned == 2)
        #expect(trie.advance(both, by: Tiny.id("▁the")).weights == 2)
        #expect(Tiny.read("▁Kal", "man", "▁play", "er", ".", in: trie).earned == 4)
    }

    @Test func leavingOneTermGoesOnWithTheOneItEndsIn() {
        // "play Kal…" leaves the first term where the second has begun.
        let trie = Tiny.trie("play Kaler", "Kalman")
        let shared = Tiny.read("▁play", "▁Kal", in: trie)
        #expect(shared.weights == 2)
        let second = trie.advance(shared, by: Tiny.id("man"))
        #expect(second.weights == 2) // "▁play" is given back, "▁Kal" and "man" are not
        #expect(trie.advance(second, by: Tiny.id("▁the")).earned == 2)
    }

    @Test func clampsTheWeight() {
        #expect(VocabularyBiasTrie.clampedWeight(5) == 3)
        #expect(VocabularyBiasTrie.clampedWeight(.infinity) == 3)
        #expect(VocabularyBiasTrie.clampedWeight(2.5) == 2.5)
        #expect(VocabularyBiasTrie.clampedWeight(-1) == 0)
        #expect(VocabularyBiasTrie.clampedWeight(.nan) == 0)
        #expect((2.5...3).contains(VocabularyBiasTrie.defaultWeight))
    }

    @Test func oneTrieServesManyThreads() async {
        let trie = Tiny.trie("Kalman", "Bibigon", "workstream")
        let expected = Tiny.read("▁the", "▁B", "ib", "ig", "on", "▁Kal", "man", ".", in: trie)
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<64 {
                group.addTask {
                    (0..<200).allSatisfy { _ in Tiny.read("▁the", "▁B", "ib", "ig", "on", "▁Kal", "man", ".", in: trie) == expected }
                }
            }
            for await isSame in group { #expect(isSame) }
        }
        #expect(expected.earned == 6)
    }
}

@Suite("Vocabulary beam search")
struct VocabularyBeamSearchTests {
    /// The model hears "bot on", and "Bibigon" a little less: its first piece is the unlikelier one.
    private static func hearing(_ text: String) -> [String: Float] {
        switch text {
        case "": ["▁bot": -0.3, "▁B": -3]
        case "▁B": ["ib": -2, "er": -0.2]
        case "▁Bib": ["ig": -0.1]
        case "▁Bibig": ["on": -0.1]
        case "▁bot": ["▁the": -0.1]
        default: ["end": 0]
        }
    }

    @Test func findsATermWhoseFirstPieceIsUnlikely() {
        let trie = Tiny.trie("Bibigon")
        #expect(Tiny.decode(trie, weight: 2.5, Self.hearing).text == "▁Bibigon")
        #expect(Tiny.decode(trie, weight: 0, Self.hearing).text == "▁bot▁the")
    }

    @Test func anotherTermChangesNothing() {
        #expect(Tiny.decode(Tiny.trie("workstream"), weight: 3, Self.hearing).text == "▁bot▁the")
    }

    @Test func withoutATermTheTextIsThePlainOne() {
        // Taken whole, "the" is the likelier text (0.4 to 0.33). The greedy decoder says "bot er", and so does this.
        func heard(_ text: String) -> [String: Float] {
            switch text {
            case "": ["▁bot": log(0.6), "▁the": log(0.4)]
            case "▁bot": ["er": log(0.55), "ig": log(0.45)]
            default: ["end": 0]
            }
        }
        #expect(Tiny.decode(Tiny.trie("Kalman"), weight: 3, heard).text == "▁boter")
        #expect(Tiny.decode(Tiny.trie("the bot"), weight: 3, heard).text == "▁boter")
    }

    @Test func aBeginningAloneWinsNothing() {
        // "B" leads to "Ber" only: without the rest of the term, what it lent goes back.
        let result = Tiny.decode(Tiny.trie("Bibigon"), weight: 3) { text in
            text == "▁B" ? ["er": 0] : Self.hearing(text)
        }
        #expect(result.text == "▁bot▁the")
        #expect(result.isFinished)
    }

    @Test func aWeightAboveTheCeilingIsTheCeiling() {
        // Four pieces at 3 each make up for 11, not for 13: at 5 they would.
        func heard(_ cost: Float) -> String {
            Tiny.decode(Tiny.trie("Bibigon"), weight: 5) { text in
                text.isEmpty ? ["▁bot": 0, "▁B": -cost] : text == "▁B" ? ["ib": 0] : Self.hearing(text)
            }.text
        }
        #expect(heard(11) == "▁Bibigon")
        #expect(heard(13) == "▁bot▁the")
    }

    @Test func rowsFollowTheirParents() {
        var search = VocabularyBeamSearch(
            trie: Tiny.trie("Bibigon"), weight: 2.5, vocabulary: Tiny.pieces.count, end: Tiny.end, maximumTokens: 8
        )
        var texts = [""]
        while !search.active.isEmpty {
            Tiny.logits(texts.map(Self.hearing)).withUnsafeBufferPointer { search.advance(logits: $0) }
            #expect(search.active.count <= VocabularyBeamSearch.width)
            for hypothesis in search.active {
                #expect(hypothesis.tokens.map { Tiny.pieces[$0] }.joined() == texts[hypothesis.parent] + Tiny.pieces[hypothesis.tokens.last!])
            }
            texts = search.active.map { $0.tokens.map { Tiny.pieces[$0] }.joined() }
        }
        #expect(search.best.tokens.map { Tiny.pieces[$0] }.joined() == "▁Bibigon")
    }

    @Test func finishedGreedyBeatsLowerScoringTerms() {
        // Greedy ends immediately (logit 0), while four single-token terms (-2.25) momentarily outrank it with +2.5
        // pending and evict it from the 4-wide beam, then pay log(0.55) to end (-0.348 net below greedy).
        let trie = Tiny.trie("Kal", "mul", "bot", "pla")
        let result = Tiny.decode(trie, weight: 2.5) { text in
            if text.isEmpty {
                return ["end": 0, "▁Kal": -2.25, "▁mul": -2.25, "▁bot": -2.25, "▁pla": -2.25]
            }
            return ["end": log(0.55), ".": log(0.45)]
        }
        #expect(result.text == "")
        #expect(result.isFinished)
    }

    @Test func stopsAtTheLimitWithoutAnEnd() {
        let result = Tiny.decode(Tiny.trie("Kalman"), weight: 3, maximumTokens: 10) { _ in ["▁the": 0] }
        #expect(!result.isFinished)
        #expect(result.text == String(repeating: "▁the", count: 10))
        #expect(result.widest <= VocabularyBeamSearch.width)
        // As the engine reads it: cut off, so the window is split and heard again.
        #expect(CohereLoopGuard.shouldSplit(
            text: result.text.replacingOccurrences(of: "▁", with: " "), capped: !result.isFinished, sampleCount: 10 * 16_000, depth: 0
        ))
    }
}
