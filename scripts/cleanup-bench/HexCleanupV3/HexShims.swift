import Foundation

// Bench-only shims for the Hex app types that `CleanupV3*` references. Hex's real model store
// downloads and pins the archive; the bench points at an already-verified local folder instead.

enum DictationEngine: Sendable, Equatable {
    case undecided, appleSpeech, onDeviceRecognizer, parakeetV2, parakeetUltra, cohereNano
}

enum DictationStyle: Sendable, Equatable {
    case polished, casual, verbatim
}

enum CleanupV3ModelStore {
    static let tokenizerName = "tokenizer.json"
    static let runtimeName = "runtime.json"
    static let precompiledName = "CleanupTaggerV3.mlmodelc"

    static var defaultDirectory: URL {
        if let dir = ProcessInfo.processInfo.environment["HEX_CLEANUP_MODEL_DIR"] {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/afterword-hex-cleanup-tagger/model/cleanup-v3", isDirectory: true)
    }
    static var modelsDirectory: URL { defaultDirectory }
    static let usesDefaultDirectory = false
    static let defaultMayDownload: @Sendable () async -> Bool = { false }

    static func isInstalled(in folder: URL, requirePin: Bool) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: folder.appendingPathComponent(tokenizerName).path)
            && fm.fileExists(atPath: folder.appendingPathComponent(runtimeName).path)
            && fm.fileExists(atPath: folder.appendingPathComponent(precompiledName).path)
    }

    static func startInstall(modelsDir: URL, mayDownload: @escaping @Sendable () async -> Bool, completion: @escaping @Sendable () -> Void) {}

    static func resolveCompiledModelURL(in folder: URL) throws -> URL {
        folder.appendingPathComponent(precompiledName, isDirectory: true)
    }
}
