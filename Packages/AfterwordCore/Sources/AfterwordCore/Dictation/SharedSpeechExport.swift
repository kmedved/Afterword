import Foundation

/// Narrow, allowlisted shared-speech export for cross-app local dictation (e.g. T3 Tabs).
///
/// On iOS, writes **only** two artifacts into the dedicated `group.com.kmedved.afterword.shared-speech`
/// App Group container while leaving Afterword's private keyboard App Group (`group.com.kmedved.afterword`)
/// completely isolated:
/// - `Library/Application Support/models/parakeet/<variant>/` (only complete Parakeet bundles carrying
///   `.afterword-complete`, staged and swapped atomically; never `.staging-*` or partial downloads)
/// - `Library/Application Support/vocabulary.json` (plain `DictationVocabulary` JSON)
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

        let sourceDir = sourceRoot.appendingPathComponent(folderName, isDirectory: true)
        let sourceMarker = sourceDir.appendingPathComponent(completeMarkerName, isDirectory: false)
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

    /// Removes a specific mirrored Parakeet bundle from `destinationRoot` when removed in Afterword.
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
