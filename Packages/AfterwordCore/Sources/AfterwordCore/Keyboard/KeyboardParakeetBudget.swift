import Foundation

/// What Parakeet may cost inside the keyboard extension, whose memory iOS limits (131 MB on
/// 6 GB iPhones, 177 MB measured on an iPhone 17 Pro). The model's weights sit with the Neural
/// Engine, outside that limit; what counts is the keyboard's own footprint around them.
/// Numbers from upstream measurements on a physical iPhone 17 Pro (anomalyco/hex, MIT):
/// - The keyboard recording a dictation: 91 MB at most.
/// - A transcription rises 16 MB above the recording; the first load, compiling the model for
///   the Neural Engine, rises 42 MB.
/// - FluidAudio reads the whole recording into memory before it transcribes (the capture as
///   floats, a copy, and the 16 kHz result): about 0.42 MB a second, counted at 0.5.
/// So a keyboard needs a limit of the recording, the transcription's rise and `margin` (131 MB);
/// as much left (`os_proc_available_memory`) as the load's rise plus 16 MB before it loads; and
/// the transcription's rise plus 8 MB plus the recording's own cost before each transcription,
/// which is at most `longestAudio` long. Anything longer or tighter goes to Apple Speech, which
/// streams the file.
public enum KeyboardParakeetBudget {
    public static let megabyte = 1_048_576
    public static let recordingFootprint = 91 * megabyte
    public static let margin = 24 * megabyte
    public static let transcriptionRise = 16 * megabyte
    public static let loadRise = 42 * megabyte

    /// The smallest keyboard limit Parakeet loads under (131 MB).
    public static var requiredLimit: Int { recordingFootprint + transcriptionRise + margin }
    public static var loadHeadroom: Int { loadRise + 16 * megabyte }
    public static var transcribeHeadroom: Int { transcriptionRise + 8 * megabyte }
    /// What a second of audio costs while FluidAudio holds the recording.
    public static let audioCostPerSecond = megabyte / 2
    /// The longest recording Parakeet transcribes in the keyboard. Almost every dictation is
    /// far shorter; longer ones go to Apple Speech.
    public static let longestAudio: TimeInterval = 90

    /// Room needed for a transcription of `audioSeconds` of audio.
    public static func transcribeHeadroom(audioSeconds: Double) -> Int {
        transcribeHeadroom + Int(max(0, audioSeconds) * Double(audioCostPerSecond))
    }

    /// Whether a keyboard with `footprint` and `available` bytes may load the model.
    /// `available` 0 is a process iOS sets no limit for (the Simulator): it may.
    public static func allowsLoad(footprint: Int, available: Int) -> Bool {
        guard available > 0 else { return true }
        return footprint + available >= requiredLimit && available >= loadHeadroom
    }

    /// Whether Parakeet may transcribe `audioSeconds` of audio now.
    public static func allowsTranscription(footprint: Int, available: Int, audioSeconds: Double) -> Bool {
        guard audioSeconds <= longestAudio else { return false }
        guard available > 0 else { return true }
        return footprint + available >= requiredLimit && available >= transcribeHeadroom(audioSeconds: audioSeconds)
    }
}
