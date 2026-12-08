import Foundation
import Testing
@testable import AfterwordCore

@Suite("Cohere Model Catalog, Quality Ranking, and CLI Extensions")
struct CohereAndCLITests {
    @Test("Cohere catalog defines 2B GPU and 2.0 Nano ANE presets and 14 supported languages")
    func catalogPresetsAndLanguages() {
        #expect(CohereModelCatalog.engineID == "cohere")
        #expect(CohereModelCatalog.presets.count == 2)
        #expect(CohereModelCatalog.preset(for: CohereModelCatalog.cohere2BID)?.isNano == false)
        #expect(CohereModelCatalog.preset(for: CohereModelCatalog.cohereNanoID)?.isNano == true)
        #expect(CohereModelCatalog.supportedLanguageCodes.count == 14)

        #expect(CohereModelCatalog.supportsLocale(nil))
        #expect(CohereModelCatalog.supportsLocale(Locale(identifier: "en_US")))
        #expect(CohereModelCatalog.supportsLocale(Locale(identifier: "ja_JP")))
        #expect(CohereModelCatalog.supportsLocale(Locale(identifier: "ar_SA")))
        #expect(!CohereModelCatalog.supportsLocale(Locale(identifier: "sv_SE")))

        #expect(CohereModelCatalog.languageKey(for: nil) == "auto")
        #expect(CohereModelCatalog.languageKey(for: Locale(identifier: "fr_CA")) == "fr")
        #expect(CohereModelCatalog.languageKey(for: Locale(identifier: "sv_SE")) == "auto")
    }

    @Test("SHA256SUMS parser validates digests and rejects path traversal")
    func sha256SumsParser() throws {
        let validDigestA = String(repeating: "a", count: 64)
        let validDigestB = String(repeating: "0123456789abcdef", count: 4)
        let manifest = """
        # comment line
        \(validDigestA)  cohere_v2.json
        \(validDigestB)  CohereEncoder1.mlmodelc/weights/weight.bin
        """
        let entries = try CohereModelCatalog.parseSHA256Sums(manifest)
        #expect(entries.count == 2)
        #expect(entries[0] == .init(sha256: validDigestA, relativePath: "cohere_v2.json"))
        #expect(entries[1] == .init(sha256: validDigestB, relativePath: "CohereEncoder1.mlmodelc/weights/weight.bin"))

        #expect(throws: CohereModelCatalog.ChecksumManifestError.self) {
            _ = try CohereModelCatalog.parseSHA256Sums("\(validDigestA)  ../escape.bin")
        }
        #expect(throws: CohereModelCatalog.ChecksumManifestError.self) {
            _ = try CohereModelCatalog.parseSHA256Sums("\(validDigestA)  /etc/passwd")
        }
        #expect(throws: CohereModelCatalog.ChecksumManifestError.self) {
            _ = try CohereModelCatalog.parseSHA256Sums("not-a-sha256  cohere_v2.json")
        }
        #expect(throws: CohereModelCatalog.ChecksumManifestError.self) {
            _ = try CohereModelCatalog.parseSHA256Sums("   \n# only comment\n")
        }
    }

    @Test("TranscriptModelQuality ranks Cohere 2B above Cohere 2.0 Nano")
    func qualityRanking() {
        let twoB = TranscriptModelQuality.rank(engine: CohereModelCatalog.engineID, model: CohereModelCatalog.cohere2BID)
        let nano = TranscriptModelQuality.rank(engine: CohereModelCatalog.engineID, model: CohereModelCatalog.cohereNanoID)
        #expect(twoB != nil && nano != nil && twoB! > nano!)
        #expect(TranscriptModelQuality.isLower(CohereModelCatalog.cohereNanoID, than: CohereModelCatalog.cohere2BID, engine: CohereModelCatalog.engineID))
    }

    @Test("AfterwordCLI supports --engine cohere and `dictation last`")
    func cliCohereAndDictationLast() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-cli-cohere-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = FileRecordingRepository(rootURL: root)
        let id = UUID()
        let created = Date(timeIntervalSince1970: 1_760_000_000)
        let audioTmp = root.appendingPathComponent("clip.aac")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sampleBytes = Data([0xFF, 0xF1, 0x50, 0x80])
        try sampleBytes.write(to: audioTmp)
        let digest = AudioDigest.sha256Hex(data: sampleBytes)
        let manifest = RecordingManifest(
            id: id,
            createdAt: created,
            sourceDevice: .mac,
            audioFilename: "audio.aac",
            durationMs: 4_000,
            audioByteCount: 4,
            audioSHA256: digest,
            title: "Architecture Chat"
        )
        _ = try await repo.saveRecording(manifest: manifest, audioSourceURL: audioTmp)
        let transcript = Transcript(
            recordingId: id,
            engine: CohereModelCatalog.engineID,
            model: CohereModelCatalog.cohere2BID,
            localeIdentifier: "en_US",
            completedAt: created.addingTimeInterval(5),
            segments: [TranscriptSegment(startMs: 0, endMs: 4_000, text: "Cohere Transcribe two works offline.")]
        )
        try await repo.saveTranscript(transcript)

        let showOut = await AfterwordCLI.run(
            arguments: ["show", "latest", "--engine", "cohere", "--format", "markdown", "--root", root.path]
        )
        #expect(showOut.exitCode == 0)
        #expect(showOut.stdout.contains("Cohere (Transcribe 2 (2B))"))
        #expect(showOut.stdout.contains("Cohere Transcribe two works offline."))

        // Dictation history read-only CLI
        var history = DictationHistory()
        history.add(
            DictationHistoryEntry(
                createdAt: created,
                text: "First dictation",
                rawText: "first dictation",
                engineID: ParakeetModelCatalog.engineID,
                model: ParakeetModelCatalog.fluidSpeechProID,
                style: .clean,
                appBundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                audioDurationMs: 1_200,
                insertion: .accessibility,
                timings: DictationStageTimings()
            ),
            now: created,
            retention: 86_400 * 30
        )
        history.add(
            DictationHistoryEntry(
                createdAt: created.addingTimeInterval(60),
                text: "Run swift test --verbose",
                rawText: "run swift test dash dash verbose",
                engineID: CohereModelCatalog.engineID,
                model: CohereModelCatalog.cohereNanoID,
                style: .clean,
                appBundleID: "com.t3tools.t3code",
                appName: "T3 Code",
                audioDurationMs: 1_800,
                insertion: .paste,
                timings: DictationStageTimings()
            ),
            now: created.addingTimeInterval(60),
            retention: 86_400 * 30
        )
        let historyURL = root.appendingPathComponent("Dictation", isDirectory: true).appendingPathComponent("History.json")
        try history.save(to: historyURL)

        let lastText = await AfterwordCLI.run(arguments: ["dictation", "last", "--root", root.path])
        #expect(lastText.exitCode == 0)
        #expect(lastText.stdout == "Run swift test --verbose\n")

        let lastJSON = await AfterwordCLI.run(arguments: ["dictation", "last", "--json", "--root", root.path])
        #expect(lastJSON.exitCode == 0)
        #expect(lastJSON.stdout.contains("\"engine\" : \"cohere\""))
        #expect(lastJSON.stdout.contains("Run swift test --verbose"))

        let listOut = await AfterwordCLI.run(arguments: ["dictation", "last", "--limit", "2", "--root", root.path])
        #expect(listOut.exitCode == 0)
        #expect(listOut.stdout.contains("Run swift test --verbose"))
        #expect(listOut.stdout.contains("First dictation"))
    }
}
