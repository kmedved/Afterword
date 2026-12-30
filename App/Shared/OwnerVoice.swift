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

    private var learningTask: Task<Void, Never>?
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
    /// Never logs speaker identities, scores, or turn counts for Private recordings.
    func owner(among voices: [SpeakerVoice], isPrivate: Bool = false) async throws -> String? {
        try Task.checkCancellation()
        guard settings.tagMyVoiceAsMe, !voices.isEmpty else { return nil }
        if voiceprint == nil {
            await learn()
            try Task.checkCancellation()
        }
        guard settings.tagMyVoiceAsMe, let voiceprint else { return nil }
        let owner = voiceprint.owner(among: voices)
        if !isPrivate {
            let scores = voices.map { voice in
                "\(voice.speakerId) \(voiceprint.similarity(to: voice.embedding).map { String(format: "%.2f", $0) } ?? "?") (\(voice.turnCount) turns)"
            }
            log.info("Voiceprint: \(owner.map { "\($0) is Me" } ?? "nobody is clearly Me"): \(scores.joined(separator: ", "))")
        }
        return owner
    }

    func learn() async {
        guard settings.tagMyVoiceAsMe else { return }
        if let existing = learningTask {
            await existing.value
            return
        }
        isLearning = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.learningTask = nil
                self.isLearning = false
            }
            do {
                let dictations = Task.detached(priority: .userInitiated) { Self.dictationClips() }
                let clips = try await withTaskCancellationHandler {
                    try await self.library.ownerVoiceClips() + dictations.value
                } onCancel: {
                    dictations.cancel()
                }
                try Task.checkCancellation()
                let learned = OwnerVoiceprint(clips: try await self.diarizer.embeddings(of: clips))
                // Turned off or forgotten meanwhile: nothing is kept.
                guard !Task.isCancelled, self.settings.tagMyVoiceAsMe else { return }
                self.needsMoreSpeech = learned == nil
                guard let learned else { return self.log.info("Voiceprint: \(clips.count) clip(s) are too few to learn from") }
                try learned.save(to: self.url)
                self.voiceprint = learned
                self.log.info("Voiceprint: learned from \(learned.clipCount) of \(clips.count) clips")
            } catch is CancellationError {
                return
            } catch {
                self.log.warning("Voiceprint: couldn't learn the voice: \(error.localizedDescription)")
            }
        }
        learningTask = task
        await task.value
    }

    func forget() {
        learningTask?.cancel()
        learningTask = nil
        isLearning = false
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
