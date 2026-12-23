import AfterwordCore
import Foundation
import Synchronization
import Testing

@Suite("Push-to-talk window session")
struct DictationWindowSessionTests {
    private static let roomDB: Float = -63

    /// A tone at `dB` dBFS (RMS).
    private func tone(_ dB: Float, ms: Int, hertz: Float = 440) -> [Float] {
        let peak = powf(10, dB / 20) * sqrtf(2)
        return (0..<(ms * 16)).map { peak * sinf(2 * .pi * hertz * Float($0) / 16_000) }
    }

    @Test("The text is one decode of everything captured, however soft the ending on a quiet microphone")
    func decodesASoftEnding() async throws {
        let consonant = zip(tone(Self.roomDB, ms: 40), tone(Self.roomDB - 3, ms: 40, hertz: 6_000)).map(+)
        for ending in [consonant] + [2, 6, 20].map({ tone(Self.roomDB + $0, ms: 40) }) {
            let decoded = Mutex([[Float]]())
            let session = DictationWindowSession(
                configuration: .cohere, preview: .general,
                previewDecode: { _, _ in LiveTranscriptionDecodeResult(text: "preview") },
                decode: { samples in
                    decoded.withLock { $0.append(samples) }
                    return "text"
                }
            )
            // Speech and the start of a pause, shown in the HUD before the key comes up.
            let speech = tone(Self.roomDB, ms: 200) + tone(-38, ms: 1_000) + tone(Self.roomDB, ms: 100)
            session.append(speech)
            for await text in session.partials where text == "preview" { break }
            session.append(ending)
            #expect(try await session.finish() == ("text", 21_440))
            #expect(decoded.withLock { $0 } == [speech + ending])
        }
    }

    @Test("A preview that fails costs nothing; the last decode failing is the dictation's error")
    func survivesAFailedPreview() async throws {
        struct Failure: Error {}
        for isWorking in [true, false] {
            let (previewed, preview) = AsyncStream<Void>.makeStream()
            let session = DictationWindowSession(
                configuration: .cohere, preview: .general,
                previewDecode: { _, _ in
                    preview.yield()
                    throw Failure()
                },
                decode: { samples in
                    guard isWorking else { throw Failure() }
                    return "\(samples.count)"
                }
            )
            session.append(tone(-20, ms: 1_000) + tone(Self.roomDB, ms: 100))
            for await _ in previewed { break }
            if isWorking {
                #expect(try await session.finish().text == "17600")
            } else {
                await #expect(throws: Failure.self) { try await session.finish() }
            }
        }
    }

    @Test("Digital silence at the microphone's start doesn't make room tone count as speech")
    func ignoresStartupZeros() {
        var room = DictationRoomLevel()
        room.append([Float](repeating: 0, count: 1_600) + tone(-20, ms: 500) + tone(Self.roomDB, ms: 120))
        #expect(room.samplesSinceSpeech == 1_920)
    }
}
