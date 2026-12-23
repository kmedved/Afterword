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

    /// A second of speech and the start of a pause, decoded before the key comes up; then `ending`.
    private func dictate(ending: [Float]) async throws -> (text: String, decodes: Int) {
        let decodes = Mutex(0)
        let session = DictationWindowSession(configuration: .cohere) { samples in
            decodes.withLock { $0 += 1 }
            return "\(samples.count)"
        }
        session.append(tone(Self.roomDB, ms: 200) + tone(-20, ms: 1_000) + tone(Self.roomDB, ms: 100))
        for await text in session.partials where text == "20800" { break }
        session.append(ending)
        return (try await session.finish().text, decodes.withLock { $0 })
    }

    @Test("The decode made in the pause is the text when only the room follows it")
    func reusesTheDecodeFromThePause() async throws {
        let result = try await dictate(ending: tone(Self.roomDB, ms: 40))
        #expect(result == ("20800", 1))
    }

    @Test("A soft last word after the pause is always decoded", arguments: [6, 20] as [Float])
    func decodesASoftEnding(aboveTheRoom dB: Float) async throws {
        let result = try await dictate(ending: tone(Self.roomDB + dB, ms: 40))
        #expect(result == ("21440", 2))
    }

    @Test("A last consonant below the room's own level is always decoded")
    func decodesAFinalConsonant() async throws {
        let hiss = zip(tone(Self.roomDB, ms: 40), tone(Self.roomDB - 3, ms: 40, hertz: 6_000)).map(+)
        let result = try await dictate(ending: hiss)
        #expect(result == ("21440", 2))
    }

    @Test("An early decode that fails costs nothing; the last one failing is the dictation's error")
    func survivesAFailedEarlyDecode() async throws {
        struct Failure: Error {}
        for failures in [1, 2] {
            let (started, start) = AsyncStream<Void>.makeStream()
            let decodes = Mutex(0)
            let session = DictationWindowSession(configuration: .cohere) { samples in
                start.yield()
                if decodes.withLock({ $0 += 1; return $0 }) <= failures { throw Failure() }
                return "\(samples.count)"
            }
            session.append(tone(-20, ms: 1_000) + tone(Self.roomDB, ms: 100))
            for await _ in started { break }
            if failures == 1 {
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
