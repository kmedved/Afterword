import Foundation

/// Follows a dictation's 16 kHz audio 20 ms at a time against the room's noise floor, for the release tail: has the
/// user stopped talking? It never filters the audio.
public struct DictationRoomLevel: Sendable {
    private static let frameSamples = 320

    private var noiseFloorDB: Float = -60
    private var energy: Float = 0
    private var frameCount = 0

    /// Since the last frame well above the room. A fixed lower bound here would cut off soft endings on quiet
    /// microphones.
    public private(set) var samplesSinceSpeech = 0

    public init() {}

    /// Forgets how long it has been quiet (a new stream, a mute), and keeps the room's noise floor.
    public mutating func restart() {
        (energy, frameCount, samplesSinceSpeech) = (0, 0, 0)
    }

    public mutating func append(_ samples: some Sequence<Float>) {
        for sample in samples {
            energy += sample * sample
            frameCount += 1
            guard frameCount == Self.frameSamples else { continue }
            samplesSinceSpeech += frameCount
            hear(Self.decibels(meanSquare: energy / Float(frameCount)))
            (energy, frameCount) = (0, 0)
        }
    }

    private mutating func hear(_ dB: Float) {
        // Digital silence (a microphone starting up) is not the room: a floor that low would make room tone count
        // as speech for the next 10 to 20 seconds.
        guard dB > -90 else { return }
        // Down at once, up 1.5 dB a second.
        noiseFloorDB = dB < noiseFloorDB ? dB : min(noiseFloorDB + 0.03, -30)
        // However loud the room, -30 dBFS is speech.
        if dB > min(noiseFloorDB + 8, -30) { samplesSinceSpeech = 0 }
    }

    public static func decibels(meanSquare: Float) -> Float {
        meanSquare > 1e-12 ? 10 * log10(meanSquare) : -120
    }
}
