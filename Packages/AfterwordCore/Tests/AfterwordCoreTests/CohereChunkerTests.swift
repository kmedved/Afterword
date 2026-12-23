@testable import AfterwordCore
import Foundation
import Testing

@Suite("Cohere recording windows and word times")
struct CohereChunkerTests {
    /// Speech-like noise at `level` dBFS RMS (syllables at 4 Hz over a floor 30 dB below), silent-ish in `pauses`.
    private static func speech(seconds: Int, level: Float, pauses: [ClosedRange<Double>] = []) -> [Float] {
        let amplitude = pow(10, level / 20) * 2.2
        var state: UInt32 = 7
        return (0..<(seconds * 16_000)).map { i in
            state = state &* 1_664_525 &+ 1_013_904_223
            let noise = Float(state >> 16) / 32_768 - 1
            let time = Double(i) / 16_000
            let syllable = Float(0.25 + 0.75 * abs(sin(4 * .pi * time)))
            return noise * amplitude * (pauses.contains { $0.contains(time) } ? 0.03 : syllable)
        }
    }

    /// The windows `transcribe` decodes, with one word per 500 ms of audio.
    private static func windows(_ samples: [Float]) async throws -> (cuts: [Range<Int>], words: [TimedTextPiece]) {
        var cuts: [Range<Int>] = []
        let words = try await CohereChunker.transcribe(samples) { window, offsetMs in
            cuts.append(window.startIndex..<window.endIndex)
            return (0..<(window.count / 8_000)).map {
                TimedTextPiece(startMs: offsetMs + $0 * 500 + 50, endMs: offsetMs + $0 * 500 + 450, text: "w")
            }
        }
        return (cuts, words)
    }

    @Test("Cuts at real pauses, and never inside continuous speech, however quiet the recording", arguments: [-20, -30, -45, -50] as [Float])
    func cutsAtPausesAtAnyLevel(level: Float) async throws {
        let paused = try await Self.windows(Self.speech(seconds: 40, level: level, pauses: [15.0...15.7, 31.0...31.7]))
        #expect(paused.cuts.count == 3)
        #expect((15.0...15.7).contains(Double(paused.cuts[0].upperBound) / 16_000))
        #expect((31.0...31.7).contains(Double(paused.cuts[1].upperBound) / 16_000))

        // No pause: the window is the full 20 s, and the next one starts where the last word kept (before 18 s) ended.
        let continuous = try await Self.windows(Self.speech(seconds: 40, level: level))
        #expect(continuous.cuts[0] == 0..<(20 * 16_000))
        #expect(continuous.cuts[1].lowerBound == 17_950 * 16)
        #expect(zip(continuous.words, continuous.words.dropFirst()).allSatisfy { $0.endMs <= $1.startMs })
    }

    @Test("Short and empty recordings are one window or none")
    func shortRecordings() async throws {
        #expect(try await Self.windows(Self.speech(seconds: 20, level: -20)).cuts == [0..<(20 * 16_000)])
        #expect(try await Self.windows([]).cuts.isEmpty)
    }

    @Test("Chinese and Japanese get a time per character, joined without spaces; everything else a time per word")
    func timedUnits() {
        #expect(CohereWordAligner.timedUnits(of: "Hello, world 그는 갔다.") == ["Hello,", "world", "그는", "갔다."])
        #expect(CohereWordAligner.timedUnits(of: "今天，我们用iPhone拍照。") == ["今", "天，", "我", "们", "用iPhone拍", "照。"])
        let pieces = CohereWordAligner.timedUnits(of: "今天，我们用iPhone拍照。").enumerated().map {
            TimedTextPiece(startMs: $0 * 100, endMs: $0 * 100 + 90, text: $1)
        }
        #expect(TranscriptSegmentBuilder.buildSegments(from: pieces).map(\.text) == ["今天，我们用iPhone拍照。"])
        #expect(LiveTranscriptionSession.joinSegments(pieces.map(\.text)) == "今天，我们用iPhone拍照。")
    }
}
