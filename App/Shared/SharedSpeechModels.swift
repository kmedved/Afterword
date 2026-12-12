#if os(iOS)
import AfterwordCore
import Foundation

/// Where the iPhone keeps Parakeet's Core ML files: in the App Group, so the keyboard can load
/// them as well as the app (in-keyboard dictation, no app switch). Before, they lived in the app's
/// own Application Support, which the keyboard can't read; `moveLegacyParakeetModels` moves them
/// once, never downloading them again.
enum SharedSpeechModels {
    /// `Library/Application Support/models` in the App Group, beside the typing model (devicectl
    /// can list `Library` inside a group container, not its root). Nil without an App Group (an
    /// unsigned Simulator build).
    static var modelsRoot: URL? {
        guard let group = KeyboardBridge.appGroupIdentifier(),
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            return nil
        }
        return container.appendingPathComponent("Library/Application Support/models", isDirectory: true)
    }

    /// `models/parakeet`: FluidAudio's model folders.
    static var parakeetRoot: URL? {
        modelsRoot?.appendingPathComponent("parakeet", isDirectory: true)
    }

    /// `models/cohere-nano-v1`: Cohere Transcribe 2.0 Nano, compiled (`CohereNanoModelStore`).
    static var cohereNanoDirectory: URL? {
        modelsRoot?.appendingPathComponent(CohereNanoModelStore.folderName, isDirectory: true)
    }

    /// Fast Local's cleanup model: `models/cleanup-v3` (`CleanupTaggerModel`). Only the app
    /// downloads it; the app's warm session and the keyboard load it.
    static var cleanupTaggerRoot: URL? { modelsRoot }

    /// This process's one Fast Local tagger (thread-safe); it lets the model go under memory
    /// pressure.
    static let cleanupTagger = CleanupTagger(modelRoot: modelsRoot)

    /// The keyboard's crash-loop guard for loading the Fast Local model (`KeyboardTaggerCleanup`).
    static func cleanupTaggerLoadGuard() -> KeyboardModelLoadGuard? {
        KeyboardBridge.appGroupIdentifier()
            .flatMap { UserDefaults(suiteName: $0) }
            .map { KeyboardModelLoadGuard(model: "keyboardCleanupTagger", defaults: $0) }
    }

    /// The keyboard's crash-loop guard for loading Parakeet `variant` (`KeyboardParakeet`), kept
    /// in the App Group's defaults so the app can forget it when it downloads the model again.
    static func parakeetLoadGuard(variant: String) -> KeyboardModelLoadGuard? {
        KeyboardBridge.appGroupIdentifier()
            .flatMap { UserDefaults(suiteName: $0) }
            .map { KeyboardModelLoadGuard(model: "keyboardParakeet.\(variant)", defaults: $0) }
    }

    /// The keyboard's crash-loop guard for transcribing with Parakeet `variant` (Hex #3708). Kept
    /// apart from the load guard: a load that finishes clears its own record, so sharing one would
    /// let each reload wipe out the transcription that ended the keyboard before it.
    static func parakeetTranscriptionGuard(variant: String) -> KeyboardModelLoadGuard? {
        KeyboardBridge.appGroupIdentifier()
            .flatMap { UserDefaults(suiteName: $0) }
            .map { KeyboardModelLoadGuard(model: "keyboardParakeet.\(variant).transcription", defaults: $0) }
    }

    /// Moves each model folder from the app's old `legacyRoot` into `sharedRoot`, unless one is
    /// already there; a folder that can't move stays where it was (the app downloads it again into
    /// the shared folder when it's next needed). Returns how many folders moved.
    @discardableResult
    static func moveLegacyParakeetModels(from legacyRoot: URL, to sharedRoot: URL, log: AppLog) -> Int {
        let fileManager = FileManager.default
        guard legacyRoot.standardizedFileURL != sharedRoot.standardizedFileURL,
              let folders = try? fileManager.contentsOfDirectory(
                  at: legacyRoot,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else { return 0 }
        try? fileManager.createDirectory(at: sharedRoot, withIntermediateDirectories: true)
        var moved = 0
        for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            // A staging folder from an interrupted download is never moved.
            guard !folder.lastPathComponent.contains(".staging-") else { continue }
            let destination = sharedRoot.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
            guard !fileManager.fileExists(atPath: destination.path) else { continue }
            do {
                try fileManager.moveItem(at: folder, to: destination)
                moved += 1
                log.info("Moved Parakeet model folder \(folder.lastPathComponent) to the App Group")
            } catch {
                log.warning("Couldn't move Parakeet model folder \(folder.lastPathComponent) to the App Group: \(error.localizedDescription)")
            }
        }
        return moved
    }
}
#endif
