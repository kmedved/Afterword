import Foundation

/// Follows a dictation's 16 kHz audio 20 ms at a time against the room's noise floor, for two questions: has the
/// user stopped talking (the release tail), and is a decode still up to date (`DictationWindowSession`). It never
/// filters the audio.
public struct DictationRoomLevel: Sendable {
    public static let frameSamples = 320

    /// The room's level: down at once, up 1.5 dB a second.
    private struct Floor {
        private var dB: Float = -60

        /// How far above the room `level` is, once the floor has followed it.
        mutating func excess(_ level: Float) -> Float {
            dB = level < dB ? level : min(dB + 0.03, -30)
            return level - dB
        }
    }

    private var room = Floor()
    /// The same without the low frequencies, where most room noise is and an "s", "t" or "f" is not.
    private var highRoom = Floor()
    private var energy: Float = 0
    private var highEnergy: Float = 0
    private var previous: Float = 0
    private var frameCount = 0

    public private(set) var totalSamples = 0
    /// The end of the last frame well above the room. A fixed lower bound here would cut off soft endings on quiet
    /// microphones.
    public private(set) var speechUpTo = 0
    /// The end of the last frame a little above the room, high frequencies counted on their own: speech too soft for
    /// `speechUpTo`, down to the last consonant of a word.
    public private(set) var soundUpTo = 0

    public init() {}

    public var samplesSinceSpeech: Int { totalSamples - speechUpTo }

    /// Forgets how long it has been quiet (a new stream, a mute), and keeps the room's noise floor.
    public mutating func restart() {
        (energy, highEnergy, frameCount) = (0, 0, 0)
        (speechUpTo, soundUpTo) = (totalSamples, totalSamples)
    }

    public mutating func append(_ samples: some Sequence<Float>) {
        for sample in samples {
            energy += sample * sample
            let high = sample - 0.97 * previous
            highEnergy += high * high
            previous = sample
            frameCount += 1
            guard frameCount == Self.frameSamples else { continue }
            totalSamples += frameCount
            hear(
                Self.decibels(meanSquare: energy / Float(frameCount)),
                high: Self.decibels(meanSquare: highEnergy / Float(frameCount))
            )
            (energy, highEnergy, frameCount) = (0, 0, 0)
        }
    }

    private mutating func hear(_ dB: Float, high: Float) {
        // Digital silence (a microphone starting up) is not the room: a floor that low would make room tone count
        // as speech for the next 10 to 20 seconds.
        guard dB > -90 else { return }
        let excess = room.excess(dB), highExcess = highRoom.excess(max(high, -90))
        // However loud the room, -30 dBFS is speech.
        if excess > 8 || dB > -30 { speechUpTo = totalSamples }
        if excess > 4 || highExcess > 2.5 || dB > -30 { soundUpTo = totalSamples }
    }

    public static func decibels(meanSquare: Float) -> Float {
        meanSquare > 1e-12 ? 10 * log10(meanSquare) : -120
    }
}
