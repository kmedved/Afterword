import CoreGraphics
import Testing
@testable import AfterwordKeyboardKit

/// CBT-177: the decoder's whole candidate list, which the typing log and the replay bench read to
/// tell a word it can't reach from one it only ranked low. Only the set-up is on the main actor: the
/// searches are wide, and other suites' waits run there.
@Suite("Typing: deeper candidates")
struct TypingCandidateTests {
    private typealias Bench = TypingReplayBenchTests

    /// `typed` tapped at its keys' exact centres, as space would read it.
    @MainActor
    private func search(_ typed: String) throws -> SuggestionSearch {
        let layout = KeyboardLayout(width: 402)
        let keys = try #require(TypingDecoder.Keys(layout: layout))
        let corrector = AutocorrectEngine()
        corrector.decoder = TypingDecoder(model: try #require(TypingDecoderModel.bundled))
        corrector.decoderKeys = keys
        corrector.decoderTaps = try typed.map { try #require(keys.centres[$0]) }
        return corrector.suggestionSearch(token: typed, before: typed, predictionModel: nil)
    }

    private func reach(of meant: String, typed: String) async throws -> Bench.Reach {
        let word = try await search(typed)
        return Bench.reach(of: meant, in: word, wide: Bench.everything(in: word, beam: Bench.reachBeam)?.candidates ?? [])
    }

    @Test("Keeping candidates never changes the decision, and lists more than it hands on, best first")
    func decisionIsUnchanged() async throws {
        for typed in ["teh", "thr", "bepow", "house", "thenkeybord", "zxqv"] {
            let asked = try await search(typed)
            let plain = try #require(asked.decide(valid: asked.valid))
            #expect(plain.candidates.isEmpty)
            let deep = try #require(Bench.everything(in: asked, beam: Bench.reachBeam))
            #expect(deep.replacement == plain.replacement && deep.readings == plain.readings)
            #expect(deep.nearMisses == plain.nearMisses && deep.literalCost == plain.literalCost)
            #expect(deep.candidates.map(\.cost) == deep.candidates.map(\.cost).sorted())
            let texts = deep.candidates.map { $0.text.lowercased() }
            #expect(Set(texts).count == texts.count && !texts.contains(typed))
            #expect(Set((plain.readings + plain.nearMisses).map { $0.text.lowercased() }).isSubset(of: texts))
        }
        var logged = try await search("thr")
        logged.decoder?.candidateDepth = TypingDecoder.loggedCandidates
        let kept = try #require(logged.decide(valid: logged.valid)).candidates.count
        #expect(kept > 5 && kept <= TypingDecoder.loggedCandidates, "\(kept) with no second search")
    }

    @Test("A word far down the list is reachable; one two slips away, or no word, isn't")
    func reach() async throws {
        let thr = try await search("thr")
        let list = try #require(Bench.everything(in: thr, beam: Bench.reachBeam)).candidates
        let shipped = try #require(thr.decide(valid: thr.valid))
        let handedOn = Set((shipped.readings + shipped.nearMisses).map(\.text))
        let deep = try #require(list.indices.first { $0 >= 5 && !handedOn.contains(list[$0].text) })
        let found = Bench.reach(of: Bench.normalized(list[deep].text), in: thr, wide: list)
        #expect(!found.logged && found.rank == deep + 1 && found.decoded && found.known)

        let the = try await reach(of: "the", typed: "teh")
        #expect(the.logged && the.rank == 1 && the.shippedRank == 1)
        let far = try await reach(of: "keyboard", typed: "kybrd")
        #expect(far.rank == nil && far.known && far.decoded && !far.logged)
        let unknown = try await reach(of: "zorblatt", typed: "zorblat"), letter = try await reach(of: "in", typed: "i")
        #expect(!unknown.known && !letter.decoded)
    }

    @Test("Reach is counted once for each word, and what's absent by why")
    func counts() {
        let counts = Bench.reachCounts([
            .init(logged: true, rank: 1, shippedRank: 1), .init(rank: 3, shippedRank: 3), .init(rank: 4, shippedRank: 4),
            .init(rank: 11), .init(rank: 60, shippedRank: 21),
            .init(), .init(edits: 3, offered: true), .init(known: false), .init(decoded: false, known: false, offered: true),
        ])
        #expect(counts == [
            "words": 9, "notLogged": 8, "notInDeeperLog": 6, "rank1to3": 2, "rank4to10": 1, "rank11to20": 1, "rankPast20": 1, "absent": 4,
            "pastShippedBeam": 1, "absentNotDecoded": 1, "absentUnknownWord": 1, "absentNear": 1, "absentFar": 1, "absentOffered": 2,
        ])
        #expect(Bench.edits(from: "teh", to: "the") == 1 && Bench.edits(from: "thr", to: "there") == 2)
        #expect(Bench.edits(from: "in", to: "tomorrow") == 8)
    }
}
