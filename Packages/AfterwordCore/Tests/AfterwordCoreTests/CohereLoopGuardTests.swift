@testable import AfterwordCore
import Testing

@Suite("Cohere repetition-loop guard")
struct CohereLoopGuardTests {
    @Test func detectsConsecutivePhraseRepeats() {
        #expect(CohereLoopGuard.hasLoop("and then and then and then and then and then we left"))
        #expect(CohereLoopGuard.hasLoop("thank you. thank you. thank you. thank you. thank you. thank you."))
        #expect(CohereLoopGuard.hasLoop("yeah yeah yeah yeah yeah yeah yeah yeah yeah yeah"))
    }

    @Test func detectsDominatingNGram() {
        let looped = Array(repeating: "we should ship it today", count: 4).joined(separator: " ") + " okay"
        #expect(CohereLoopGuard.hasLoop(looped))
    }

    @Test func ignoresOrdinaryText() {
        #expect(!CohereLoopGuard.hasLoop("Refactor the transcription coordinator so dictation never waits behind library jobs."))
        #expect(!CohereLoopGuard.hasLoop("no no no"))
        #expect(!CohereLoopGuard.hasLoop(""))
        #expect(!CohereLoopGuard.hasLoop(
            "The meeting covered the roadmap, the budget, and the hiring plan. Then we reviewed the roadmap again briefly."
        ))
    }

    @Test func splitsOnlyLongCappedOrLoopedWindowsWithinDepth() {
        let long = 10 * 16_000
        #expect(CohereLoopGuard.shouldSplit(text: "fine", capped: true, sampleCount: long, depth: 0))
        #expect(CohereLoopGuard.shouldSplit(text: "go on go on go on go on go on go on", capped: false, sampleCount: long, depth: 1))
        #expect(!CohereLoopGuard.shouldSplit(text: "fine", capped: false, sampleCount: long, depth: 0))
        #expect(!CohereLoopGuard.shouldSplit(text: "fine", capped: true, sampleCount: 7 * 16_000, depth: 0))
        #expect(!CohereLoopGuard.shouldSplit(text: "fine", capped: true, sampleCount: long, depth: CohereLoopGuard.maxRecoveryDepth))
    }

    @Test func silenceGateUsesPeakBelowMinus60dBFS() {
        #expect(CohereLoopGuard.isSilent(ArraySlice([Float](repeating: 0.0005, count: 16_000))))
        var speech = [Float](repeating: 0.0005, count: 16_000)
        speech[8_000] = 0.2
        #expect(!CohereLoopGuard.isSilent(ArraySlice(speech)))
        // Quiet speech attenuated to -50 dBFS peak (~0.00316) must pass through untouched.
        var quietSpeech = [Float](repeating: 0, count: 16_000)
        quietSpeech[4_000] = 0.00316228
        #expect(!CohereLoopGuard.isSilent(ArraySlice(quietSpeech)))
        #expect(CohereLoopGuard.isSilent(ArraySlice([Float]())))
    }

    @Test func quietSplitLandsInTheQuietStretchNearTheMiddle() {
        // 10 s of loud noise with a quiet 300 ms gap at 5.6 s.
        var samples = (0..<(10 * 16_000)).map { Float(($0 * 7_919) % 200) / 200 - 0.5 }
        let gapStart = Int(5.6 * 16_000)
        for i in gapStart..<(gapStart + 4_800) { samples[i] = 0 }
        let cut = CohereLoopGuard.quietSplitIndex(ArraySlice(samples))
        #expect(cut >= gapStart && cut <= gapStart + 4_800)

        // Indices stay absolute for a slice that doesn't start at zero.
        let tail = samples[16_000...]
        let tailCut = CohereLoopGuard.quietSplitIndex(tail)
        #expect(tailCut >= tail.startIndex && tailCut < tail.endIndex)
    }
}
