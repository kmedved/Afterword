#if !os(watchOS)
import AfterwordCore
#if os(iOS) && AFTERWORD_OWNER_BUILD
import AfterwordKeyboardKit
#endif
import Foundation
import Observation

/// "Tag My Voice as Me": learns the owner's voice on this device and tells which speaker of a recording they are
/// (docs/DECISIONS.md §49). Off until it is turned on, and turning it off deletes the voiceprint.
@MainActor
@Observable
final class OwnerVoice {
    private(set) var voiceprint: OwnerVoiceprint?
    private(set) var isLearning = false
    /// The last try found too little of the owner's voice. The next time speakers are identified it is tried again.
    private(set) var needsMoreSpeech = false

    private let url: URL
    /// The library's, never the Private section's: nothing is learned from what is in there.
    private let library: FileRecordingRepository
    private let diarizer: SpeakerDiarizationService
    private let settings: AfterwordSettings
    private let log: AppLog

    init(library: FileRecordingRepository, diarizer: SpeakerDiarizationService, settings: AfterwordSettings, log: AppLog) {
        url = library.layout.rootURL.appendingPathComponent("OwnerVoiceprint.json")
        self.library = library
        self.diarizer = diarizer
        self.settings = settings
        self.log = log
        voiceprint = settings.tagMyVoiceAsMe ? OwnerVoiceprint.load(from: url) : nil
    }

    /// The speaker who is clearly the owner, if any. Learns the voice first when that hasn't happened yet.
    func owner(among voices: [SpeakerVoice]) async -> String? {
        guard settings.tagMyVoiceAsMe, !voices.isEmpty else { return nil }
        if voiceprint == nil { await learn() }
        guard settings.tagMyVoiceAsMe, let voiceprint else { return nil }
        let owner = voiceprint.owner(among: voices)
        let scores = voices.map { voice in
            "\(voice.speakerId) \(voiceprint.similarity(to: voice.embedding).map { String(format: "%.2f", $0) } ?? "?") (\(voice.turnCount) turns)"
        }
        log.info("Voiceprint: \(owner.map { "\($0) is Me" } ?? "nobody is clearly Me"): \(scores.joined(separator: ", "))")
        return owner
    }

    func learn() async {
        guard settings.tagMyVoiceAsMe, !isLearning else { return }
        isLearning = true
        defer { isLearning = false }
        do {
            let dictations = Task.detached(priority: .userInitiated) { Self.dictationClips() }
            let clips = try await library.ownerVoiceClips() + dictations.value
            let learned = OwnerVoiceprint(clips: try await diarizer.embeddings(of: clips))
            // Turned off meanwhile: nothing is kept.
            guard settings.tagMyVoiceAsMe else { return }
            needsMoreSpeech = learned == nil
            guard let learned else { return log.info("Voiceprint: \(clips.count) clip(s) are too few to learn from") }
            try learned.save(to: url)
            voiceprint = learned
            log.info("Voiceprint: learned from \(learned.clipCount) of \(clips.count) clips")
        } catch {
            log.warning("Voiceprint: couldn't learn the voice: \(error.localizedDescription)")
        }
    }

    func forget() {
        voiceprint = nil
        needsMoreSpeech = false
        try? FileManager.default.removeItem(at: url)
    }

    /// Personal builds also learn from the dictations Training Capture keeps on this device.
    private nonisolated static func dictationClips() -> [OwnerVoiceClip] {
        #if AFTERWORD_OWNER_BUILD
        guard !ProcessInfo.processInfo.arguments.contains("--seed-demo") else { return [] }
        #if os(macOS)
        return TrainingVault(root: MacTrainingCapture.defaultVaultURL).ownerVoiceClips()
        #else
        guard let container = KeyboardKitStorage.containerURL else { return [] }
        let root = container.appendingPathComponent(TrainingCaptureBuild.appGroupRelativePath, isDirectory: true)
        return TrainingStore(root: root).ownerVoiceClips()
        #endif
        #else
        return []
        #endif
    }
}
#endif
