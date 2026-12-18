#if os(iOS)
import AfterwordCore
import Darwin
import Foundation

/// Cohere Transcribe 2.0 Nano for keyboard dictation (adapted from anomalyco/hex's
/// `CohereNanoModelStore`, MIT): one pinned release asset from Hex holding the pre-quantized 35 s
/// `int8` Core ML encoder and external-embedding decoder (an Apache-2.0 conversion of
/// CohereLabs/cohere-transcribe-2.0-nano; see THIRD_PARTY_NOTICES.md). Afterword downloads and
/// compiles it into the App Group (`CohereNanoInstaller`, the app only); the keyboard and the
/// app's warm session load only a folder carrying the `.complete` marker, never making a network
/// request or compiling a package themselves.
enum CohereNanoModelStore {
    struct Release: Equatable, Sendable {
        let tag: String
        let asset: String
        let bytes: Int64
        let sha256: String

        var downloadURL: URL {
            URL(string: "https://github.com/anomalyco/hex/releases/download/\(tag)/\(asset)")!
        }

        var compiledEncoderName: String { "CohereNanoEncoder.\(sha256.prefix(16)).mlmodelc" }
        var compiledDecoderName: String { "CohereNanoDecoder.\(sha256.prefix(16)).mlmodelc" }
    }

    static let release = Release(
        tag: "ios-cohere-nano-v1",
        asset: "CohereTranscribe2Nano-v1-int8.zip",
        bytes: 417_967_250,
        sha256: "4bfe3d3d008bb4637cd9124ebf4f4c1548b7bc7c7a83ed23cf5c557ac170ca76"
    )

    static let folderName = "cohere-nano-v1"
    static let encoderPackageName = "CohereNanoEncoder.mlpackage"
    static let decoderPackageName = "CohereNanoDecoder.mlpackage"
    static let embedTokensName = "embed_tokens_16384x1024_i8.bin"
    static let embedScalesName = "embed_scales_16384_f16.bin"
    static let ropeCosName = "dec_rope_cos_256x128_f16.bin"
    static let ropeSinName = "dec_rope_sin_256x128_f16.bin"
    static let melFiltersName = "mel_filters_128x257_f32.bin"
    static let tokenizerName = "tokenizer.json"
    static let metadataName = "metadata.json"
    static let licensesName = "LICENSES.md"
    /// Written last, holding `release.sha256`, so neither the app nor the keyboard loads a
    /// partial folder.
    static let completeMarker = ".complete"

    static let requiredFiles = [
        embedTokensName,
        embedScalesName,
        ropeCosName,
        ropeSinName,
        melFiltersName,
        tokenizerName,
        metadataName,
        licensesName,
    ]

    /// The exact top-level entries the release zip may hold.
    static let archiveEntries = [encoderPackageName, decoderPackageName] + requiredFiles

    /// `models` in the App Group; nil without one (an unsigned Simulator build).
    static var modelsRoot: URL? { SharedSpeechModels.modelsRoot }

    /// `models/cohere-nano-v1` in the App Group.
    static var directory: URL? { SharedSpeechModels.cohereNanoDirectory }

    /// Creates `root`, out of backups (the model downloads again).
    static func prepareRoot(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        excludeFromBackup(root)
    }

    static func excludeFromBackup(_ url: URL) {
        var folder = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    struct Installed: Equatable, Sendable {
        let directory: URL
        let encoder: URL
        let decoder: URL
        let embedTokens: URL
        let embedScales: URL
        let ropeCos: URL
        let ropeSin: URL
        let melFilters: URL
        let tokenizer: URL
    }

    /// The installed model in the App Group, if any.
    static func installed() -> Installed? {
        directory.flatMap { installed(in: $0) }
    }

    static func isInstalled() -> Bool { installed() != nil }

    /// The model in `directory` when the `.complete` marker names `release`, both compiled
    /// `.mlmodelc` folders for it are there, and so is every sidecar file.
    static func installed(in directory: URL, release: Release = release) -> Installed? {
        let fm = FileManager.default
        guard let marker = try? String(contentsOf: directory.appendingPathComponent(completeMarker), encoding: .utf8),
              marker.trimmingCharacters(in: .whitespacesAndNewlines) == release.sha256 else {
            return nil
        }
        let encoder = directory.appendingPathComponent(release.compiledEncoderName, isDirectory: true)
        let decoder = directory.appendingPathComponent(release.compiledDecoderName, isDirectory: true)
        guard isDirectory(encoder, fm), isDirectory(decoder, fm),
              requiredFiles.allSatisfy({ isRegularFile(directory.appendingPathComponent($0), fm) }) else {
            return nil
        }
        return Installed(
            directory: directory,
            encoder: encoder,
            decoder: decoder,
            embedTokens: directory.appendingPathComponent(embedTokensName),
            embedScales: directory.appendingPathComponent(embedScalesName),
            ropeCos: directory.appendingPathComponent(ropeCosName),
            ropeSin: directory.appendingPathComponent(ropeSinName),
            melFilters: directory.appendingPathComponent(melFiltersName),
            tokenizer: directory.appendingPathComponent(tokenizerName)
        )
    }

    /// What this process may still allocate before iOS ends it; 0 where iOS sets no limit.
    static var availableMemory: UInt64 { UInt64(max(0, os_proc_available_memory())) }

    /// The App Group's defaults, where the keyboard's load guard keeps its record.
    static var sharedDefaults: UserDefaults? {
        KeyboardBridge.appGroupIdentifier().flatMap { UserDefaults(suiteName: $0) }
    }

    /// The keyboard's crash-loop guard for loading this model (`KeyboardCohereNano`).
    static func keyboardLoadGuard() -> KeyboardModelLoadGuard? {
        sharedDefaults.map { KeyboardModelLoadGuard(model: "keyboardCohereNano", defaults: $0) }
    }

    /// The keyboard's crash-loop guard for transcribing with this model (Hex #3708), like
    /// Parakeet's. Kept apart from the load guard: a load that finishes clears its own record, so
    /// sharing one would let each reload wipe out the transcription that ended the keyboard before it.
    static func keyboardTranscriptionGuard() -> KeyboardModelLoadGuard? {
        sharedDefaults.map { KeyboardModelLoadGuard(model: "keyboardCohereNano.transcription", defaults: $0) }
    }

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isFolder: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    private static func isRegularFile(_ url: URL, _ fm: FileManager) -> Bool {
        var isFolder: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
    }
}
#endif
