import AfterwordCore
import Foundation
import Testing

@Suite("Afterword CLI and Fluid Speech Pro Catalog")
struct AfterwordCLITests {
    private func makeFixtureLibrary(now: Date) async throws -> (root: URL, olderID: UUID, newerID: UUID, trashedID: UUID) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AfterwordCLITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = FileRecordingRepository(rootURL: root)

        let olderID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let newerID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let trashedID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

        let dummyAudio = root.appendingPathComponent("dummy.aac")
        let audioBytes = Data(repeating: 0xAA, count: 64)
        try audioBytes.write(to: dummyAudio)
        let sha = AudioDigest.sha256Hex(data: audioBytes)

        let older = RecordingManifest(
            id: olderID,
            createdAt: now.addingTimeInterval(-10 * 86_400),
            sourceDevice: .appleWatch,
            audioFilename: "audio.aac",
            durationMs: 45_000,
            audioByteCount: 64,
            audioSHA256: sha,
            localeIdentifier: "en_US",
            title: "Morning Walk"
        )
        _ = try await repo.saveRecording(manifest: older, audioSourceURL: dummyAudio)
        try await repo.saveTranscript(Transcript(
            recordingId: olderID,
            engine: ParakeetModelCatalog.engineID,
            model: ParakeetModelCatalog.fluidSpeechProID,
            localeIdentifier: "auto",
            completedAt: now.addingTimeInterval(-9 * 86_400),
            segments: [
                TranscriptSegment(index: 0, startMs: 1_000, endMs: 4_500, text: "Remember to buy coffee beans.", speaker: "Speaker 1")
            ],
            speakerNames: ["Speaker 1": "Alex"]
        ))

        let newer = RecordingManifest(
            id: newerID,
            createdAt: now.addingTimeInterval(-3_600),
            sourceDevice: .iPhone,
            audioFilename: "audio.aac",
            durationMs: 12_000,
            audioByteCount: 64,
            audioSHA256: sha,
            localeIdentifier: "en_US",
            title: "Architecture Sync"
        )
        _ = try await repo.saveRecording(manifest: newer, audioSourceURL: dummyAudio)
        try await repo.saveTranscript(Transcript(
            recordingId: newerID,
            engine: "apple-speech",
            localeIdentifier: "en_US",
            completedAt: now.addingTimeInterval(-1_800),
            segments: [
                TranscriptSegment(index: 0, startMs: 0, endMs: 3_000, text: "Ship Fluid Speech Pro next.")
            ]
        ))

        let trashed = RecordingManifest(
            id: trashedID,
            createdAt: now.addingTimeInterval(-600),
            sourceDevice: .mac,
            audioFilename: "audio.aac",
            durationMs: 5_000,
            audioByteCount: 64,
            audioSHA256: sha,
            localeIdentifier: "en_US",
            title: "Scratch Test",
            trashedAt: now.addingTimeInterval(-300)
        )
        _ = try await repo.saveRecording(manifest: trashed, audioSourceURL: dummyAudio)
        try? FileManager.default.removeItem(at: dummyAudio)
        return (root, olderID, newerID, trashedID)
    }

    @Test("Fluid Speech Pro preset is registered with top Parakeet quality rank")
    func fluidSpeechProCatalogAndRank() {
        let preset = ParakeetModelCatalog.preset(for: ParakeetModelCatalog.fluidSpeechProID)
        #expect(preset != nil)
        #expect(preset?.shortName == "Fluid Pro")
        #expect(preset?.isMultilingual == true)
        #expect(ParakeetModelCatalog.supportsLocale(Locale(identifier: "fr_FR"), for: ParakeetModelCatalog.fluidSpeechProID))
        #expect(ParakeetModelCatalog.supportsLocale(nil, for: ParakeetModelCatalog.fluidSpeechProID))

        let fluidRank = TranscriptModelQuality.rank(engine: ParakeetModelCatalog.engineID, model: ParakeetModelCatalog.fluidSpeechProID)
        let ultraRank = TranscriptModelQuality.rank(engine: ParakeetModelCatalog.engineID, model: "parakeet-ultra")
        let v3Rank = TranscriptModelQuality.rank(engine: ParakeetModelCatalog.engineID, model: "parakeet-tdt-v3")
        #expect(fluidRank != nil && ultraRank != nil && v3Rank != nil)
        #expect(fluidRank! > ultraRank!)
        #expect(TranscriptModelQuality.isLower("parakeet-tdt-v3", than: ParakeetModelCatalog.fluidSpeechProID, engine: ParakeetModelCatalog.engineID))
    }

    @Test("CLI list filters by --since, --device, --include-trash, and emits JSON")
    func cliListAndFilters() async throws {
        let now = Date(timeIntervalSince1970: 1_796_220_000)
        let fixture = try await makeFixtureLibrary(now: now)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let liveAll = await AfterwordCLI.run(arguments: ["list", "--root", fixture.root.path], now: now)
        #expect(liveAll.exitCode == 0)
        #expect(liveAll.stdout.contains("Architecture Sync"))
        #expect(liveAll.stdout.contains("Morning Walk"))
        #expect(!liveAll.stdout.contains("Scratch Test"))

        let recentOnly = await AfterwordCLI.run(arguments: ["list", "--since", "2d", "--root", fixture.root.path], now: now)
        #expect(recentOnly.exitCode == 0)
        #expect(recentOnly.stdout.contains("Architecture Sync"))
        #expect(!recentOnly.stdout.contains("Morning Walk"))

        let watchOnly = await AfterwordCLI.run(arguments: ["list", "--device", "watch", "--root", fixture.root.path], now: now)
        #expect(watchOnly.exitCode == 0)
        #expect(watchOnly.stdout.contains("Morning Walk"))
        #expect(!watchOnly.stdout.contains("Architecture Sync"))

        let withTrash = await AfterwordCLI.run(arguments: ["list", "--include-trash", "--json", "--root", fixture.root.path], now: now)
        #expect(withTrash.exitCode == 0)
        #expect(withTrash.stdout.contains("Scratch Test"))
        #expect(withTrash.stdout.contains(fixture.trashedID.uuidString))
    }

    @Test("CLI show resolves latest, UUID prefix, and all export formats")
    func cliShowFormats() async throws {
        let now = Date(timeIntervalSince1970: 1_796_220_000)
        let fixture = try await makeFixtureLibrary(now: now)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let latestText = await AfterwordCLI.run(arguments: ["show", "latest", "--format", "text", "--root", fixture.root.path], now: now)
        #expect(latestText.exitCode == 0)
        #expect(latestText.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "Ship Fluid Speech Pro next.")

        let prefixMD = await AfterwordCLI.run(arguments: ["show", "11111111", "--format", "markdown", "--root", fixture.root.path], now: now)
        #expect(prefixMD.exitCode == 0)
        #expect(prefixMD.stdout.contains("# Morning Walk"))
        #expect(prefixMD.stdout.contains("Parakeet (Fluid Pro)"))
        #expect(prefixMD.stdout.contains("**Alex:** Remember to buy coffee beans."))

        let srt = await AfterwordCLI.run(arguments: ["show", "11111111", "--format", "srt", "--root", fixture.root.path], now: now)
        #expect(srt.exitCode == 0)
        #expect(srt.stdout.contains("00:00:01,000 --> 00:00:04,500"))

        let vtt = await AfterwordCLI.run(arguments: ["show", "11111111", "--format", "vtt", "--root", fixture.root.path], now: now)
        #expect(vtt.exitCode == 0)
        #expect(vtt.stdout.hasPrefix("WEBVTT"))

        let json = await AfterwordCLI.run(arguments: ["show", "11111111", "--format", "json", "--root", fixture.root.path], now: now)
        #expect(json.exitCode == 0)
        #expect(json.stdout.contains("\"Alex\""))
    }

    @Test("CLI search matches transcript text and renamed speakers, and status never creates missing directories")
    func cliSearchAndReadOnlyStatus() async throws {
        let now = Date(timeIntervalSince1970: 1_796_220_000)
        let fixture = try await makeFixtureLibrary(now: now)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let bySpeaker = await AfterwordCLI.run(arguments: ["search", "alex", "--root", fixture.root.path], now: now)
        #expect(bySpeaker.exitCode == 0)
        #expect(bySpeaker.stdout.contains("Morning Walk"))
        #expect(bySpeaker.stdout.contains("Remember to buy coffee beans."))

        let byText = await AfterwordCLI.run(arguments: ["search", "fluid speech", "--json", "--root", fixture.root.path], now: now)
        #expect(byText.exitCode == 0)
        #expect(byText.stdout.contains("Architecture Sync"))

        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AfterwordCLIMissing-\(UUID().uuidString)", isDirectory: true)
        let status = await AfterwordCLI.run(arguments: ["status", "--root", missingDir.path], now: now)
        #expect(status.exitCode == 0)
        #expect(!FileManager.default.fileExists(atPath: missingDir.path))
    }
}
