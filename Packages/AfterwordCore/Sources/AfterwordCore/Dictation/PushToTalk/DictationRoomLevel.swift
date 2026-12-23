import Foundation

/// Follows a dictation's 16 kHz audio 20 ms at a time against the room's noise floor, for two questions: has the
/// user stopped talking (the release tail), and is a decode still up to date (`DictationWindowSession`). It never
/// filters the audio.
public struct DictationRoomLevel: Sendable {
    public static let frameSamples = 320

    private var noiseFloorDB: Float = -60
    private var frameEnergy: Float = 0
    private var frameCount = 0

    public private(set) var totalSamples = 0
    /// The end of the last frame well above the room. A fixed lower bound here would cut off soft endings on quiet
    /// microphones.
    public private(set) var speechUpTo = 0
    /// The end of the last frame a little above the room: speech too soft for `speechUpTo` still counts.
    public private(set) var soundUpTo = 0

    public init() {}

    public var samplesSinceSpeech: Int { totalSamples - speechUpTo }

    /// Forgets how long it has been quiet (a new stream, a mute), and keeps the room's noise floor.
    public mutating func restart() {
        (frameEnergy, frameCount) = (0, 0)
        (speechUpTo, soundUpTo) = (totalSamples, totalSamples)
    }

    public mutating func append(_ samples: some Sequence<Float>) {
        for sample in samples {
            frameEnergy += sample * sample
            frameCount += 1
            guard frameCount == Self.frameSamples else { continue }
            totalSamples += frameCount
            hear(dB: Self.decibels(meanSquare: frameEnergy / Float(frameCount)))
            (frameEnergy, frameCount) = (0, 0)
        }
    }

    private mutating func hear(dB: Float) {
        // Digital silence (a microphone starting up) is not the room: a floor that low would make room tone count
        // as speech for the next 10 to 20 seconds.
        guard dB > -90 else { return }
        noiseFloorDB = dB < noiseFloorDB ? dB : min(noiseFloorDB + 0.03, -30)
        if dB > min(noiseFloorDB + 8, -30) { speechUpTo = totalSamples }
        if dB > min(noiseFloorDB + 4, -30) { soundUpTo = totalSamples }
    }

    public static func decibels(meanSquare: Float) -> Float {
        meanSquare > 1e-12 ? 10 * log10(meanSquare) : -120
    }
}
