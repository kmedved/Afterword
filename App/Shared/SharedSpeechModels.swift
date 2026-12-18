#if os(iOS)
import AfterwordCore
import AfterwordKeyboardKit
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

    // MARK: - Narrow Shared-Speech App Group (T3 Tabs Compatibility)

    /// Container for the narrow `group.com.kmedved.afterword.shared-speech` App Group (separate
    /// from Afterword's private keyboard group). Returns `nil` when unprovisioned/unavailable so
    /// standalone builds and Simulator runs degrade cleanly to a no-op.
    static var sharedSpeechContainer: URL? {
        SharedSpeechExport.containerURL()
    }

    static var sharedSpeechParakeetRoot: URL? {
        sharedSpeechContainer.map { SharedSpeechExport.parakeetModelsDirectory(in: $0) }
    }

    static var sharedSpeechVocabularyURL: URL? {
        sharedSpeechContainer.map { SharedSpeechExport.vocabularyFileURL(in: $0) }
    }

    static var sharedSpeechFormattingURL: URL? {
        sharedSpeechContainer.map { SharedSpeechExport.formattingFileURL(in: $0) }
    }

    /// Mirrors the keyboard's vocabulary, style and formatting options into the narrow
    /// shared-speech App Group (`vocabulary.json`, `formatting.json`), so another app formats its
    /// transcripts the way the keyboard would.
    static func mirrorPreferences(_ preferences: KeyboardPreferences, log: AppLog? = nil) {
        mirrorVocabulary(preferences.vocabulary, log: log)
        guard let url = sharedSpeechFormattingURL else { return }
        do {
            let formatting = SharedSpeechFormatting(
                style: preferences.style,
                options: preferences.formatting,
                cleanupTier: preferences.hostCleanupTier.rawValue
            )
            if try SharedSpeechExport.writeFormatting(formatting, to: url) {
                log?.info("Mirrored formatting (\(preferences.style.rawValue)) to shared-speech App Group")
            }
        } catch {
            log?.warning("Couldn't mirror formatting to shared-speech App Group: \(error.localizedDescription)")
        }
    }

    /// Copies the keyboard's common-word lists into the shared-speech group, so another app's
    /// formatting makes the keyboard's calls (`SharedSpeechExport.commonEnglishWords(in:)`).
    static func mirrorWordLists(log: AppLog? = nil) {
        guard let container = sharedSpeechContainer else { return }
        for source in [KeyboardCommonWordChecker.namesURL, KeyboardCommonWordChecker.validURL].compactMap({ $0 }) {
            do {
                if try SharedSpeechExport.mirrorWordList(source, to: container) {
                    log?.info("Mirrored \(source.lastPathComponent) to shared-speech App Group")
                }
            } catch {
                log?.warning("Couldn't mirror \(source.lastPathComponent) to shared-speech App Group: \(error.localizedDescription)")
            }
        }
    }

    /// Free space on the data volume (the App Groups' volume), for the Cohere Nano mirror's log.
    /// Read with `statfs` each time: `URL` resource values are cached, so they'd hide the change.
    static func volumeFreeBytes(at url: URL) -> Int64? {
        var stats = statfs()
        guard statfs(url.path, &stats) == 0 else { return nil }
        return Int64(stats.f_bavail) * Int64(stats.f_bsize)
    }

    /// Mirrors personal `DictationVocabulary` into the narrow shared-speech App Group (`vocabulary.json`).
    static func mirrorVocabulary(_ vocabulary: DictationVocabulary, log: AppLog? = nil) {
        guard let url = sharedSpeechVocabularyURL else { return }
        do {
            _ = try SharedSpeechExport.writeVocabulary(vocabulary, to: url)
        } catch {
            log?.warning("Couldn't mirror vocabulary to shared-speech App Group: \(error.localizedDescription)")
        }
    }

    /// Serializes startup sweeps, download mirrors, and explicit removals into
    /// `group.com.kmedved.afterword.shared-speech` so staging directories never collide and a
    /// concurrent mirror can never resurrect a deleted model.
    actor ParakeetMirrorCoordinator {
        func syncAll(
            from sourceRoot: URL,
            allowedFolderNames: Set<String>,
            log: AppLog
        ) {
            guard let destRoot = SharedSpeechModels.sharedSpeechParakeetRoot else { return }
            let mirrored = SharedSpeechExport.syncAllCompleteParakeetBundles(
                from: sourceRoot,
                to: destRoot,
                allowedFolderNames: allowedFolderNames
            )
            if mirrored > 0 {
                log.info("Mirrored \(mirrored) complete Parakeet bundle(s) to shared-speech App Group")
            }
        }

        func mirrorVariant(
            folderName: String,
            from sourceRoot: URL,
            forceRefresh: Bool,
            log: AppLog
        ) {
            guard let destRoot = SharedSpeechModels.sharedSpeechParakeetRoot else { return }
            do {
                if try SharedSpeechExport.mirrorParakeetBundle(
                    named: folderName,
                    from: sourceRoot,
                    to: destRoot,
                    forceRefresh: forceRefresh
                ) {
                    log.info("Mirrored Parakeet bundle '\(folderName)' to shared-speech App Group")
                }
            } catch {
                log.warning("Couldn't mirror Parakeet bundle '\(folderName)' to shared-speech App Group: \(error.localizedDescription)")
            }
        }

        /// Mirrors the installed Cohere Nano into the shared-speech `models` folder (an APFS clone,
        /// so the phone's free space drops by Nano's size once), unless that release is already there.
        @discardableResult
        func mirrorCohereNano(log: AppLog) -> Bool {
            guard let sourceRoot = SharedSpeechModels.modelsRoot,
                  let container = SharedSpeechModels.sharedSpeechContainer,
                  CohereNanoModelStore.isInstalled() else { return false }
            let destinationRoot = SharedSpeechExport.modelsDirectory(in: container)
            let freeBefore = SharedSpeechModels.volumeFreeBytes(at: container)
            do {
                guard try SharedSpeechExport.mirrorCohereNanoBundle(from: sourceRoot, to: destinationRoot) else { return false }
                let freeAfter = SharedSpeechModels.volumeFreeBytes(at: container)
                let used = freeBefore.flatMap { before in freeAfter.map { (before - $0) >> 20 } }
                log.info("Mirrored Cohere Nano to shared-speech App Group (free space used: \(used.map { "\($0) MB" } ?? "unknown"))")
                return true
            } catch {
                log.warning("Couldn't mirror Cohere Nano to shared-speech App Group: \(error.localizedDescription)")
                return false
            }
        }

        /// Removes the shared-speech Cohere Nano copy (the owner-build check re-measures its mirror).
        func removeCohereNano(log: AppLog) {
            guard let container = SharedSpeechModels.sharedSpeechContainer else { return }
            do {
                try SharedSpeechExport.removeMirroredParakeetBundle(
                    named: SharedSpeechExport.cohereNanoFolderName,
                    in: SharedSpeechExport.modelsDirectory(in: container)
                )
            } catch {
                log.warning("Couldn't remove the shared-speech Cohere Nano copy: \(error.localizedDescription)")
            }
        }

        func removeVariant(folderName: String, log: AppLog) {
            guard let destRoot = SharedSpeechModels.sharedSpeechParakeetRoot else { return }
            do {
                try SharedSpeechExport.removeMirroredParakeetBundle(named: folderName, in: destRoot)
            } catch {
                log.warning("Couldn't remove mirrored Parakeet bundle '\(folderName)': \(error.localizedDescription)")
            }
        }
    }

    static let parakeetMirror = ParakeetMirrorCoordinator()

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
