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

    @Test("ASCII punctuation between Chinese or Japanese characters gets no space, and keeps it everywhere else", arguments: [
        "今天天气很好,我们去公园.好吗?好", "そうですね,行きましょう", "OK, 我们走", "Well, then, right?",
    ])
    func asciiPunctuationBetweenCharacters(text: String) {
        let units = CohereWordAligner.timedUnits(of: text)
        let pieces = units.enumerated().map { TimedTextPiece(startMs: $0 * 100, endMs: $0 * 100 + 90, text: $1) }
        #expect(TranscriptSegmentBuilder.buildSegments(from: pieces, maxSegmentDurationMs: 60_000).map(\.text) == [text])
        #expect(LiveTranscriptionSession.joinSegments(units) == text)
    }

    /// The word times for `text` when the CTC head says each of its `tokens` in turn, evenly over a 20 s window
    /// (250 frames of 80 ms), with a vocabulary built like Cohere's: the word mark alone is the blank, the bytes
    /// have pieces, and few characters have a piece with the mark.
    private static func align(_ text: String, saying tokens: [String]) -> [TimedTextPiece] {
        var pieces = (0..<256).map { String(format: "<0x%02X>", $0) } + ["\u{2581}我", "\u{2581}今", "\u{2581}so"]
        pieces += Set(tokens).subtracting(pieces).sorted() + ["\u{2581}"]
        let ids = Dictionary(uniqueKeysWithValues: zip(pieces, 0...))
        let frames = 250, blank = pieces.count - 1
        var logits = [Float](repeating: -20, count: frames * pieces.count)
        for frame in 0..<frames { logits[frame * pieces.count + blank] = 0 }
        for (index, token) in tokens.enumerated() {
            logits[(index * frames / tokens.count) * pieces.count + ids[token]!] = 10
        }
        return CohereWordAligner.alignWords(
            in: text, pieceToID: ids, ctcLogits: logits, boundaryLogits: [Float](repeating: 0, count: frames * 8 * 2),
            alignment: .init(
                timestamp_layer: 0, boundary_layer: 0, ctc_classes: pieces.count, blank: blank, hidden_size: 0, kernel_size: 0,
                dilations: [], boundary_window_frames: 8, boundary_min_duration_frames: 1
            ),
            encoderFrames: frames, melFrames: frames * 8, offsetMs: 0
        )
    }

    @Test("Every character of unspaced Chinese gets its own time, across the whole window")
    func unspacedChineseTimes() {
        // 80 characters: a word mark for each (3 bytes and the character) would be 320 tokens for 250 frames.
        let text = String(repeating: "我们今天在公园里走了很久", count: 7).prefix(80)
        // Only the first character follows a word break, so only it is said as the piece with the mark.
        let words = Self.align(String(text), saying: ["\u{2581}我"] + text.dropFirst().map(String.init))
        #expect(words.map(\.text) == text.map(String.init))
        for (index, word) in words.enumerated() { #expect(abs(word.startMs - index * 250) <= 120, "\(index): \(word)") }
    }

    @Test("Words after a space keep their piece with the mark; a word without one is its bare pieces")
    func wordMarks() {
        let words = Self.align("so 我 갔", saying: ["\u{2581}so", "\u{2581}我", "갔"])
        #expect(words.map(\.text) == ["so", "我", "갔"])
        for (word, startMs) in zip(words, [0, 6_640, 13_280]) { #expect(abs(word.startMs - startMs) <= 120, "\(word)") }
    }
}
