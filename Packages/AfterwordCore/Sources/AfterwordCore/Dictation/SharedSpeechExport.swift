import Foundation

/// Narrow, allowlisted shared-speech export for cross-app local dictation (e.g. T3 Tabs).
///
/// On iOS, writes **only** these artifacts into the dedicated `group.com.kmedved.afterword.shared-speech`
/// App Group container while leaving Afterword's private keyboard App Group (`group.com.kmedved.afterword`)
/// completely isolated:
/// - `Library/Application Support/models/parakeet/<variant>/` (only complete Parakeet bundles carrying
///   `.afterword-complete`, staged and swapped atomically; never `.staging-*` or partial downloads)
/// - `Library/Application Support/models/cohere-nano-v1/` (the complete Cohere Nano folder, an APFS
///   clone of the private copy so it takes its disk space once; `.afterword-complete` written last)
/// - `Library/Application Support/vocabulary.json` (plain `DictationVocabulary` JSON)
/// - `Library/Application Support/formatting.json` (the keyboard's style and formatting options,
///   `SharedSpeechFormatting`) and `wordlists/en.names`, `wordlists/en.valid` (its common-word
///   check, `CommonEnglishWords`)
/// - `Library/Application Support/training-inbox/status.json` (whether Training Capture takes
///   clips, `SharedSpeechTrainingInbox`); the other app writes the clips there itself
///
/// On macOS, mirrors **only** personal `DictationVocabulary` into
/// `<AppSupport>/Afterword/shared-speech/vocabulary.json` (`0600`, atomic write) — never recordings,
/// transcripts, dictation history, pinned project symbols, profiles, or API keys.
public enum SharedSpeechExport {
    /// Info.plist key on `Afterword-iPhone` holding `$(AFTERWORD_SHARED_SPEECH_APP_GROUP)`.
    public static let appGroupInfoKey = "AfterwordSharedSpeechAppGroup"
    /// Narrow App Group ID shared between `Afterword-iPhone` and T3 Tabs on iOS.
    public static let defaultAppGroupIdentifier = "group.com.kmedved.afterword.shared-speech"
    /// Relative path inside the shared-speech iOS App Group for complete Parakeet model folders.
    public static let parakeetRelativePath = "Library/Application Support/models/parakeet"
    /// Relative path inside the shared-speech iOS App Group for personal vocabulary JSON.
    public static let vocabularyRelativePath = "Library/Application Support/vocabulary.json"
    /// Relative path inside the shared-speech iOS App Group for the keyboard's formatting choices.
    public static let formattingRelativePath = "Library/Application Support/formatting.json"
    /// Relative path inside the shared-speech iOS App Group for every mirrored model folder.
    public static let modelsRelativePath = "Library/Application Support/models"
    /// Cohere Nano's folder name under `modelsRelativePath` (`CohereNanoModel.folderName`).
    public static let cohereNanoFolderName = "cohere-nano-v1"
    /// The marker inside Afterword's own Cohere Nano folder (`CohereNanoModel.completeMarker`).
    static let cohereNanoSourceMarkerName = ".complete"
    /// Relative path inside the shared-speech iOS App Group for the common-word lists
    /// (`CommonEnglishWords`: `en.names`, `en.valid`).
    public static let wordListsRelativePath = "Library/Application Support/wordlists"
    /// Subfolder inside Mac `Application Support/Afterword` holding the read-only vocabulary mirror
    /// and the private shared-speech Unix-domain socket.
    public static let macSharedSpeechFolderName = "shared-speech"
    public static let vocabularyFilename = "vocabulary.json"
    public static let engineSocketFilename = "engine.sock"
    public static let engineSocketLockFilename = "engine.sock.lock"
    /// Completion marker written last inside every mirrored Parakeet model folder.
    public static let completeMarkerName = ".afterword-complete"

    public enum ExportError: Error, Equatable, Sendable {
        case unsafeFolderName(String)
    }

    /// Reads the shared-speech App Group identifier from `bundle`'s Info.plist, ignoring empty or
    /// unexpanded Xcode build settings (`$(...)`).
    public static func appGroupIdentifier(bundle: Bundle = .main) -> String? {
        guard let value = bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    /// Resolves the shared-speech App Group container URL, or `nil` when unavailable/unprovisioned.
    public static func containerURL(
        bundle: Bundle = .main,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let group = appGroupIdentifier(bundle: bundle) else { return nil }
        return fileManager.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    public static func parakeetModelsDirectory(in containerURL: URL) -> URL {
        containerURL.appendingPathComponent(parakeetRelativePath, isDirectory: true)
    }

    public static func vocabularyFileURL(in containerURL: URL) -> URL {
        containerURL.appendingPathComponent(vocabularyRelativePath, isDirectory: false)
    }

    public static func formattingFileURL(in containerURL: URL) -> URL {
        containerURL.appendingPathComponent(formattingRelativePath, isDirectory: false)
    }

    public static func modelsDirectory(in containerURL: URL) -> URL {
        containerURL.appendingPathComponent(modelsRelativePath, isDirectory: true)
    }

    public static func cohereNanoDirectory(in containerURL: URL) -> URL {
        modelsDirectory(in: containerURL).appendingPathComponent(cohereNanoFolderName, isDirectory: true)
    }

    /// Which Cohere Nano release the shared-speech copy holds (its `.afterword-complete`, the
    /// release's checksum), or nil when there is no complete copy. Another app keeps its loaded
    /// model while this stays the same and reloads when it changes.
    public static func cohereNanoVersion(in containerURL: URL) -> String? {
        let marker = cohereNanoDirectory(in: containerURL).appendingPathComponent(completeMarkerName)
        guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return nil }
        let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return version.isEmpty ? nil : version
    }

    public static func wordListsDirectory(in containerURL: URL) -> URL {
        containerURL.appendingPathComponent(wordListsRelativePath, isDirectory: true)
    }

    /// The keyboard's common-word check over the word lists Afterword left in the shared-speech
    /// group, for `DictationFormatter.format(..., isCommonWord:)`.
    public static func commonEnglishWords(in containerURL: URL) -> CommonEnglishWords {
        let folder = wordListsDirectory(in: containerURL)
        return CommonEnglishWords(
            names: folder.appendingPathComponent(CommonEnglishWords.namesFileName),
            valid: folder.appendingPathComponent(CommonEnglishWords.validFileName)
        )
    }

    /// Copies one word list (`source`, named as `CommonEnglishWords` expects) into the shared-speech
    /// group unless an identical copy is there. Returns `true` if it wrote.
    @discardableResult
    public static func mirrorWordList(_ source: URL, to containerURL: URL, fileManager: FileManager = .default) throws -> Bool {
        let destination = wordListsDirectory(in: containerURL).appendingPathComponent(source.lastPathComponent)
        let data = try Data(contentsOf: source)
        if let existing = try? Data(contentsOf: destination), existing == data { return false }
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: [.atomic])
        return true
    }

    #if os(iOS)
    /// The shared-speech copy of Cohere Nano, when Afterword finished mirroring it
    /// (`.afterword-complete`) and it holds the complete pinned release. Load it with
    /// `CohereNanoRunner(installed:)`.
    public static func installedCohereNano(in containerURL: URL) -> CohereNanoModel.Installed? {
        let directory = cohereNanoDirectory(in: containerURL)
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(completeMarkerName).path) else {
            return nil
        }
        return CohereNanoModel.installed(in: directory)
    }
    #endif

    public static func macVocabularyFileURL(appSupportRoot: URL) -> URL {
        appSupportRoot
            .appendingPathComponent(macSharedSpeechFolderName, isDirectory: true)
            .appendingPathComponent(vocabularyFilename, isDirectory: false)
    }

    public static func macEngineSocketURL(appSupportRoot: URL) -> URL {
        appSupportRoot
            .appendingPathComponent(macSharedSpeechFolderName, isDirectory: true)
            .appendingPathComponent(engineSocketFilename, isDirectory: false)
    }

    public static func macEngineSocketLockURL(appSupportRoot: URL) -> URL {
        appSupportRoot
            .appendingPathComponent(macSharedSpeechFolderName, isDirectory: true)
            .appendingPathComponent(engineSocketLockFilename, isDirectory: false)
    }

    // MARK: - Vocabulary Mirror

    /// Encodes `vocabulary` as deterministic `DictationVocabulary` JSON and writes it atomically to `url`.
    /// Skips writing when existing bytes are already identical. Returns `true` if the file was written.
    @discardableResult
    public static func writeVocabulary(
        _ vocabulary: DictationVocabulary,
        to url: URL,
        restrictPermissions: Bool = false,
        fileManager: FileManager = .default
    ) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(vocabulary)

        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if restrictPermissions {
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }

        if let existing = try? Data(contentsOf: url), existing == data {
            if restrictPermissions {
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            return false
        }

        if restrictPermissions {
            // Create temp file directly with mode 0600 before atomic rename so the file is never
            // momentarily visible with looser umask permissions.
            let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
            var installed = false
            defer {
                if !installed {
                    try? fileManager.removeItem(at: tempURL)
                }
            }
            guard fileManager.createFile(
                atPath: tempURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: url)
            }
            installed = true
        } else {
            try data.write(to: url, options: [.atomic])
        }
        return true
    }

    /// Decodes a `DictationVocabulary` file written by `writeVocabulary`.
    public static func readVocabulary(from url: URL) -> DictationVocabulary? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DictationVocabulary.self, from: data)
    }

    // MARK: - Formatting Mirror

    /// Writes `formatting` atomically to `url` unless the file already holds the same style and
    /// options. Returns `true` if the file was written.
    @discardableResult
    public static func writeFormatting(
        _ formatting: SharedSpeechFormatting,
        to url: URL,
        fileManager: FileManager = .default
    ) throws -> Bool {
        if let existing = readFormatting(from: url), existing.style == formatting.style, existing.options == formatting.options,
           existing.cleanupTier == formatting.cleanupTier {
            return false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(formatting)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
        return true
    }

    /// Decodes a `formatting.json` written by `writeFormatting`; nil when missing or another schema.
    public static func readFormatting(from url: URL) -> SharedSpeechFormatting? {
        guard let data = try? Data(contentsOf: url),
              let formatting = try? JSONDecoder().decode(SharedSpeechFormatting.self, from: data),
              formatting.schema == SharedSpeechFormatting.schemaName else { return nil }
        return formatting
    }

    // MARK: - Complete Parakeet Bundle Mirror

    /// Validates that `folderName` is a single safe, non-hidden, non-staging directory name.
    public static func isSafeBundleFolderName(_ folderName: String) -> Bool {
        guard !folderName.isEmpty,
              !folderName.hasPrefix("."),
              !folderName.contains("/"),
              !folderName.contains("\\"),
              !folderName.contains("\0"),
              !folderName.contains(".staging-"),
              folderName != ".",
              folderName != ".." else {
            return false
        }
        return true
    }

    /// Removes interrupted `*.staging-*` remnants inside `destinationRoot` without touching complete bundles.
    public static func sweepStagingDirectories(
        in destinationRoot: URL,
        fileManager: FileManager = .default
    ) {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: destinationRoot,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for entry in entries where entry.lastPathComponent.contains(".staging-") {
            try? fileManager.removeItem(at: entry)
        }
    }

    /// Mirrors one complete Parakeet bundle (`folderName`) from `sourceRoot` into `destinationRoot`.
    ///
    /// - Refuses incomplete folders (missing `.afterword-complete`) and unsafe folder names.
    /// - Stages into `<folderName>.staging-<UUID>`, copies model files (APFS copy-on-write clones
    ///   when on the same volume), writes `.afterword-complete` last inside staging, and atomically
    ///   installs the completed bundle at `<destinationRoot>/<folderName>`.
    /// - When `forceRefresh == false`, skips bundles whose destination already carries `.afterword-complete`.
    /// - Returns `true` if the bundle was mirrored/updated, `false` if skipped.
    @discardableResult
    public static func mirrorParakeetBundle(
        named folderName: String,
        from sourceRoot: URL,
        to destinationRoot: URL,
        forceRefresh: Bool = false,
        fileManager: FileManager = .default
    ) throws -> Bool {
        guard isSafeBundleFolderName(folderName) else {
            throw ExportError.unsafeFolderName(folderName)
        }

        return try mirrorBundle(
            named: folderName,
            from: sourceRoot,
            to: destinationRoot,
            sourceMarkerName: completeMarkerName,
            forceRefresh: forceRefresh,
            fileManager: fileManager
        )
    }

    /// Mirrors Afterword's complete Cohere Nano folder (`sourceRoot/cohere-nano-v1`, carrying its
    /// `.complete` marker) into `destinationRoot` (the shared-speech `models` folder): the same
    /// staged, cloned, atomically swapped copy as Parakeet's, whose `.afterword-complete` holds the
    /// release's checksum. Skips when the destination already holds that release. Returns `true`
    /// if it mirrored.
    @discardableResult
    public static func mirrorCohereNanoBundle(
        from sourceRoot: URL,
        to destinationRoot: URL,
        fileManager: FileManager = .default
    ) throws -> Bool {
        let source = sourceRoot.appendingPathComponent(cohereNanoFolderName, isDirectory: true)
        guard let release = try? Data(contentsOf: source.appendingPathComponent(cohereNanoSourceMarkerName)) else {
            return false
        }
        let mirrored = destinationRoot
            .appendingPathComponent(cohereNanoFolderName, isDirectory: true)
            .appendingPathComponent(completeMarkerName)
        if let existing = try? Data(contentsOf: mirrored), existing == release {
            return false
        }
        return try mirrorBundle(
            named: cohereNanoFolderName,
            from: sourceRoot,
            to: destinationRoot,
            sourceMarkerName: cohereNanoSourceMarkerName,
            forceRefresh: true,
            fileManager: fileManager
        )
    }

    /// Copies `sourceRoot/folderName` (complete when `sourceMarkerName` is inside it) into a
    /// staging folder beside `destinationRoot/folderName`, every entry but `.afterword-complete`
    /// and staging leftovers (APFS copy-on-write clones on the same volume), writes
    /// `.afterword-complete` (the source marker's bytes) last, and swaps it in atomically.
    private static func mirrorBundle(
        named folderName: String,
        from sourceRoot: URL,
        to destinationRoot: URL,
        sourceMarkerName: String,
        forceRefresh: Bool,
        fileManager: FileManager
    ) throws -> Bool {
        let sourceDir = sourceRoot.appendingPathComponent(folderName, isDirectory: true)
        let sourceMarker = sourceDir.appendingPathComponent(sourceMarkerName, isDirectory: false)
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: sourceDir.path, isDirectory: &isDir),
              isDir.boolValue,
              fileManager.fileExists(atPath: sourceMarker.path) else {
            return false
        }

        let destinationDir = destinationRoot.appendingPathComponent(folderName, isDirectory: true)
        let destinationMarker = destinationDir.appendingPathComponent(completeMarkerName, isDirectory: false)
        if !forceRefresh, fileManager.fileExists(atPath: destinationMarker.path) {
            return false
        }

        try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        excludeFromBackup(destinationRoot)

        let stagingDir = destinationRoot.appendingPathComponent(
            "\(folderName).staging-\(UUID().uuidString)",
            isDirectory: true
        )
        var stagingInstalled = false
        defer {
            if !stagingInstalled {
                try? fileManager.removeItem(at: stagingDir)
            }
        }

        try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let children = try fileManager.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: nil,
            options: []
        )
        for child in children {
            let name = child.lastPathComponent
            if name == completeMarkerName || name.contains(".staging-") { continue }
            try fileManager.copyItem(at: child, to: stagingDir.appendingPathComponent(name))
        }

        // Write completion marker last inside staging before atomic swap into destination.
        let markerData = (try? Data(contentsOf: sourceMarker)) ?? Data()
        try markerData.write(to: stagingDir.appendingPathComponent(completeMarkerName), options: [.atomic])

        if fileManager.fileExists(atPath: destinationDir.path) {
            _ = try fileManager.replaceItemAt(destinationDir, withItemAt: stagingDir)
        } else {
            try fileManager.moveItem(at: stagingDir, to: destinationDir)
        }
        stagingInstalled = true
        return true
    }

    /// Mirrors every complete allowlisted Parakeet bundle from `sourceRoot` into `destinationRoot`.
    /// Never deletes unknown complete folders already in `destinationRoot`.
    @discardableResult
    public static func syncAllCompleteParakeetBundles(
        from sourceRoot: URL,
        to destinationRoot: URL,
        allowedFolderNames: Set<String>,
        fileManager: FileManager = .default
    ) -> Int {
        sweepStagingDirectories(in: destinationRoot, fileManager: fileManager)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: sourceRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var mirrored = 0
        for entry in entries {
            let folderName = entry.lastPathComponent
            guard allowedFolderNames.contains(folderName),
                  (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            if (try? mirrorParakeetBundle(
                named: folderName,
                from: sourceRoot,
                to: destinationRoot,
                forceRefresh: false,
                fileManager: fileManager
            )) == true {
                mirrored += 1
            }
        }
        return mirrored
    }

    /// Removes a specific mirrored bundle (a Parakeet variant or `cohere-nano-v1`) from
    /// `destinationRoot` when removed in Afterword.
    public static func removeMirroredParakeetBundle(
        named folderName: String,
        in destinationRoot: URL,
        fileManager: FileManager = .default
    ) throws {
        guard isSafeBundleFolderName(folderName) else {
            throw ExportError.unsafeFolderName(folderName)
        }
        let destinationDir = destinationRoot.appendingPathComponent(folderName, isDirectory: true)
        if fileManager.fileExists(atPath: destinationDir.path) {
            try fileManager.removeItem(at: destinationDir)
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
}

/// `formatting.json` in the shared-speech App Group: the keyboard's dictation style and formatting
/// options, so another app formats its transcripts the way Afterword would
/// (`DictationFormatter.format(raw, style: f.style, vocabulary: vocabulary, options: f.options)`).
/// Afterword rewrites it at launch and whenever the settings change while the app runs. Missing:
/// use `.clean` and `.standard`.
public struct SharedSpeechFormatting: Codable, Equatable, Sendable {
    public static let schemaName = "afterword.shared-speech.formatting"

    public var schema = SharedSpeechFormatting.schemaName
    public var v = 1
    public var style: DictationStyle
    public var options: DictationFormatter.Options
    /// The keyboard's cleanup step after formatting (`DictationCleanupTier` raw value: `rulesOnly`
    /// means none), for reference: the formatter alone doesn't run it.
    public var cleanupTier: String?
    public var updatedAt: Double

    public init(
        style: DictationStyle,
        options: DictationFormatter.Options,
        cleanupTier: String? = nil,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.style = style
        self.options = options
        self.cleanupTier = cleanupTier
        self.updatedAt = updatedAt
    }

    /// What to use when Afterword hasn't written the file.
    public static let fallback = SharedSpeechFormatting(style: .clean, options: .standard, updatedAt: 0)
}
