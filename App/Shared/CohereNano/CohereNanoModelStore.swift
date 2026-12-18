#if os(iOS)
import AfterwordCore
import Darwin
import Foundation

/// Where the iPhone keeps Cohere Transcribe 2.0 Nano (`CohereNanoModel` in AfterwordCore holds
/// the release and the folder's layout): `models/cohere-nano-v1` in the App Group. Afterword
/// downloads and compiles it there (`CohereNanoInstaller`, the app only); the keyboard and the
/// app's warm session load only a folder carrying the `.complete` marker, never making a network
/// request or compiling a package themselves. The app mirrors it into the shared-speech group for
/// other apps (`SharedSpeechModels`, an APFS clone).
enum CohereNanoModelStore {
    typealias Release = CohereNanoModel.Release
    typealias Installed = CohereNanoModel.Installed

    static var release: Release { CohereNanoModel.release }
    static var folderName: String { CohereNanoModel.folderName }
    static var encoderPackageName: String { CohereNanoModel.encoderPackageName }
    static var decoderPackageName: String { CohereNanoModel.decoderPackageName }
    static var completeMarker: String { CohereNanoModel.completeMarker }
    static var requiredFiles: [String] { CohereNanoModel.requiredFiles }
    static var archiveEntries: [String] { CohereNanoModel.archiveEntries }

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

    /// The installed model in the App Group, if any.
    static func installed() -> Installed? {
        directory.flatMap { installed(in: $0) }
    }

    static func isInstalled() -> Bool { installed() != nil }

    static func installed(in directory: URL, release: Release = release) -> Installed? {
        CohereNanoModel.installed(in: directory, release: release)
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
}
#endif
