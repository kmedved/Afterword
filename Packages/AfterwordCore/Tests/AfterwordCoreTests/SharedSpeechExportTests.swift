import Foundation
import Testing
@testable import AfterwordCore

@Suite("SharedSpeechExport (Narrow Shared-Speech Contract)")
struct SharedSpeechExportTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-shared-speech-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Contract paths and DictationVocabulary JSON round-trip match Option A byte-for-byte")
    func vocabularyMirrorRoundTripAndIdempotence() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let iosContainer = root.appendingPathComponent("ios-group", isDirectory: true)
        let parakeetDir = SharedSpeechExport.parakeetModelsDirectory(in: iosContainer)
        let iosVocabURL = SharedSpeechExport.vocabularyFileURL(in: iosContainer)
        #expect(parakeetDir.path.hasSuffix("/Library/Application Support/models/parakeet"))
        #expect(iosVocabURL.path.hasSuffix("/Library/Application Support/vocabulary.json"))

        let macRoot = root.appendingPathComponent("mac-support", isDirectory: true)
        let macVocabURL = SharedSpeechExport.macVocabularyFileURL(appSupportRoot: macRoot)
        #expect(macVocabURL.path.hasSuffix("/shared-speech/vocabulary.json"))

        let repID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let vocab = DictationVocabulary(
            terms: ["Afterword", "Parakeet", "T3 Tabs"],
            replacements: [DictationReplacement(id: repID, from: "after word", to: "Afterword")]
        )

        // First write creates vocabulary.json; identical rewrite is an idempotent no-op.
        #expect(try SharedSpeechExport.writeVocabulary(vocab, to: iosVocabURL) == true)
        #expect(try SharedSpeechExport.writeVocabulary(vocab, to: iosVocabURL) == false)

        // Verify exact JSON shape (only `terms` and `replacements` keys, no extra metadata).
        let raw = try Data(contentsOf: iosVocabURL)
        let obj = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
        #expect(Set(obj.keys) == ["terms", "replacements"])
        #expect(SharedSpeechExport.readVocabulary(from: iosVocabURL) == vocab)

        // Mac mirror sets 0600 permissions and only creates shared-speech/vocabulary.json.
        #expect(try SharedSpeechExport.writeVocabulary(vocab, to: macVocabURL, restrictPermissions: true) == true)
        #expect(SharedSpeechExport.readVocabulary(from: macVocabURL) == vocab)
        let attrs = try FileManager.default.attributesOfItem(atPath: macVocabURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)

        let macSharedFiles = try FileManager.default.contentsOfDirectory(atPath: macVocabURL.deletingLastPathComponent().path)
        #expect(macSharedFiles == ["vocabulary.json"])
    }

    @Test("Parakeet bundle mirror refuses incomplete folders and unsafe names, mirrors complete bundles atomically")
    func parakeetMirrorSafetyAndAtomicity() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("private-parakeet", isDirectory: true)
        let dest = root.appendingPathComponent("shared-parakeet", isDirectory: true)
        let fm = FileManager.default

        // Incomplete bundle (no `.afterword-complete`) must never be mirrored.
        let incomplete = source.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml", isDirectory: true)
        try fm.createDirectory(at: incomplete, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: incomplete.appendingPathComponent("Encoder.bin"))
        #expect(try SharedSpeechExport.mirrorParakeetBundle(
            named: "parakeet-tdt-0.6b-v2-coreml",
            from: source,
            to: dest
        ) == false)
        #expect(!fm.fileExists(atPath: dest.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml").path))

        // Unsafe folder names throw.
        for bad in ["", "../escape", "nested/path", ".hidden", "model.staging-123"] {
            #expect(throws: SharedSpeechExport.ExportError.unsafeFolderName(bad)) {
                try SharedSpeechExport.mirrorParakeetBundle(named: bad, from: source, to: dest)
            }
        }

        // Complete bundle mirrors cleanly with `.afterword-complete` and excludes any nested staging junk.
        try Data().write(to: incomplete.appendingPathComponent(SharedSpeechExport.completeMarkerName))
        try Data("junk".utf8).write(to: incomplete.appendingPathComponent("tmp.staging-old"))
        #expect(try SharedSpeechExport.mirrorParakeetBundle(
            named: "parakeet-tdt-0.6b-v2-coreml",
            from: source,
            to: dest
        ) == true)

        let mirrored = dest.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml", isDirectory: true)
        #expect(fm.fileExists(atPath: mirrored.appendingPathComponent(SharedSpeechExport.completeMarkerName).path))
        #expect(try String(contentsOf: mirrored.appendingPathComponent("Encoder.bin"), encoding: .utf8) == "partial")
        #expect(!fm.fileExists(atPath: mirrored.appendingPathComponent("tmp.staging-old").path))

        // Idempotent skip when `forceRefresh == false`; updates atomically when `forceRefresh == true`.
        try Data("v2-updated".utf8).write(to: incomplete.appendingPathComponent("Encoder.bin"))
        #expect(try SharedSpeechExport.mirrorParakeetBundle(
            named: "parakeet-tdt-0.6b-v2-coreml",
            from: source,
            to: dest,
            forceRefresh: false
        ) == false)
        #expect(try SharedSpeechExport.mirrorParakeetBundle(
            named: "parakeet-tdt-0.6b-v2-coreml",
            from: source,
            to: dest,
            forceRefresh: true
        ) == true)
        #expect(try String(contentsOf: mirrored.appendingPathComponent("Encoder.bin"), encoding: .utf8) == "v2-updated")

        // Explicit removal deletes only that mirrored variant.
        try SharedSpeechExport.removeMirroredParakeetBundle(named: "parakeet-tdt-0.6b-v2-coreml", in: dest)
        #expect(!fm.fileExists(atPath: mirrored.path))
    }

    @Test("syncAllCompleteParakeetBundles enforces allowlist, sweeps staging, and preserves T3-owned bundles")
    func allowlistIsolationAndStagingSweep() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("source", isDirectory: true)
        let dest = root.appendingPathComponent("dest", isDirectory: true)
        let fm = FileManager.default

        // Seed source with one allowlisted Parakeet bundle and two non-Parakeet directories carrying markers.
        let allowed = source.appendingPathComponent("fluid-speech-pro-coreml", isDirectory: true)
        let cohere = source.appendingPathComponent("cohere-nano-v1", isDirectory: true)
        let bridge = source.appendingPathComponent("KeyboardBridge", isDirectory: true)
        for dir in [allowed, cohere, bridge] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("data".utf8).write(to: dir.appendingPathComponent("weights.bin"))
            try Data().write(to: dir.appendingPathComponent(SharedSpeechExport.completeMarkerName))
        }

        // Seed dest with a leftover staging remnant AND an already-present bundle (e.g. T3-owned).
        let staleStaging = dest.appendingPathComponent("fluid-speech-pro-coreml.staging-old", isDirectory: true)
        let existingOther = dest.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml", isDirectory: true)
        for dir in [staleStaging, existingOther] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent(SharedSpeechExport.completeMarkerName))
        }

        let count = SharedSpeechExport.syncAllCompleteParakeetBundles(
            from: source,
            to: dest,
            allowedFolderNames: ["fluid-speech-pro-coreml", "parakeet-tdt-0.6b-v2-coreml"]
        )
        #expect(count == 1)

        let destNames = Set(try fm.contentsOfDirectory(atPath: dest.path))
        #expect(destNames == ["fluid-speech-pro-coreml", "parakeet-tdt-0.6b-v3-coreml"])
        #expect(!destNames.contains("cohere-nano-v1"))
        #expect(!destNames.contains("KeyboardBridge"))
        #expect(!destNames.contains("fluid-speech-pro-coreml.staging-old"))
    }
}
