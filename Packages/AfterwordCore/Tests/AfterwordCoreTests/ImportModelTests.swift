import Foundation
import Synchronization
import Testing
@testable import AfterwordCore

/// The v2 manifest exactly as builds before manifest v3 decode it (synthesized `Decodable`, strict `SourceDevice`
/// and `RecordingEndReason`), so these tests prove older Watch/iPhone builds still read v3 manifests.
private struct LegacyV2Manifest: Codable, Equatable {
    let schemaVersion: Int
    let id: UUID
    let createdAt: Date
    let sourceDevice: SourceDevice
    let audioFilename: String
    let durationMs: Int
    let audioByteCount: Int64
    let audioSHA256: String
    let localeIdentifier: String?
    let endReason: RecordingEndReason
    let continuationOf: UUID?
    let title: String?
    let titleModifiedAt: Date?
    let trashedAt: Date?
    let trashedModifiedAt: Date?
    let deletedAt: Date?
}

private struct LegacyTranscript: Codable {
    let schemaVersion: Int
    let recordingId: UUID
    let engine: String
    let model: String?
    let localeIdentifier: String
    let completedAt: Date
    let segments: [TranscriptSegment]
    let speakerNames: [String: String]?
}

@Suite("Import: manifest v3, origin, tags, and testing mark")
struct ImportModelTests {
    static let sha = String(repeating: "ab", count: 32)
    static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    static func importedManifest() -> RecordingManifest {
        RecordingManifest(
            id: UUID(),
            createdAt: t0,
            sourceDevice: .appleWatch,
            audioFilename: "audio.m4a",
            durationMs: 3_960_000,
            audioByteCount: 20_000_000,
            audioSHA256: sha,
            title: "Planning call",
            origin: RecordingOrigin(
                app: .justPressRecord,
                sourceID: "2025-03-03/09-40-12",
                originalFilename: "09-40-12.m4a",
                originalSHA256: sha,
                importBatchID: "import-1",
                importedAt: t0.addingTimeInterval(1_000),
                captureDevice: .appleWatch,
                alsoIn: [.macWhisper],
                alternateTitles: [AttributedTitle(source: .macWhisper, title: "Call")]
            ),
            recordedAt: RecordedAtEvidence(
                date: t0, source: .mvhd, timeZoneIdentifier: "GMT-0500", confidence: .high,
                alternatives: [RecordedAtCandidate(date: t0.addingTimeInterval(-18_000), source: .jprFolder)]
            ),
            tags: ["#Meetings", "work", "meetings"],
            tagsModifiedAt: t0,
            testing: true,
            testingModifiedAt: t0,
            captureGroupID: UUID()
        )
    }

    @Test("v3 manifest round-trips and is schema version 3")
    func v3RoundTrip() throws {
        let manifest = Self.importedManifest()
        #expect(manifest.schemaVersion == 3)
        #expect(manifest.tags == ["meetings", "work"])
        let data = try AfterwordJSONCoding.makeEncoder().encode(manifest)
        let decoded = try AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: data)
        #expect(decoded == manifest)
        #expect(decoded.isBulkImport)
        #expect(decoded.originApp == .justPressRecord)
        #expect(decoded.captureDevice == .appleWatch)
    }

    @Test("Older builds decode a v3 manifest: unknown keys are ignored")
    func legacyDecoderReadsV3() throws {
        let manifest = Self.importedManifest()
        let data = try AfterwordJSONCoding.makeEncoder().encode(manifest)
        let legacy = try AfterwordJSONCoding.makeDecoder().decode(LegacyV2Manifest.self, from: data)
        #expect(legacy.id == manifest.id)
        #expect(legacy.createdAt == manifest.createdAt)
        #expect(legacy.sourceDevice == .appleWatch)
        #expect(legacy.audioSHA256 == manifest.audioSHA256)
        #expect(legacy.title == "Planning call")
        #expect(legacy.schemaVersion == 3)
    }

    @Test("v2 manifests decode into v3 with every new field nil")
    func v2DecodesAsV3() throws {
        let legacy = LegacyV2Manifest(
            schemaVersion: 2, id: UUID(), createdAt: Self.t0, sourceDevice: .iPhone, audioFilename: "audio.aac",
            durationMs: 1_000, audioByteCount: 10, audioSHA256: Self.sha, localeIdentifier: nil, endReason: .userStopped,
            continuationOf: nil, title: nil, titleModifiedAt: nil, trashedAt: nil, trashedModifiedAt: nil, deletedAt: nil
        )
        let data = try AfterwordJSONCoding.makeEncoder().encode(legacy)
        let decoded = try AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: data)
        #expect(decoded.origin == nil && decoded.recordedAt == nil && decoded.tags == nil && decoded.testing == nil)
        #expect(decoded.originApp == .afterword)
        #expect(!decoded.isBulkImport)
        #expect(decoded.captureDevice == .iPhone)
        #expect(!decoded.isMarkedForTesting)
    }

    @Test("Unknown future origin values decode tolerantly instead of failing the manifest")
    func tolerantOriginEnums() throws {
        let manifest = Self.importedManifest()
        var json = String(decoding: try AfterwordJSONCoding.makeEncoder().encode(manifest), as: UTF8.self)
        json = json.replacingOccurrences(of: "\"justPressRecord\"", with: "\"someFutureRecorder\"")
            .replacingOccurrences(of: "\"appleWatch\",\n    \"importBatchID\"", with: "\"vision\",\n    \"importBatchID\"")
            .replacingOccurrences(of: "\"mvhd\"", with: "\"futureEvidence\"")
        let decoded = try AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: Data(json.utf8))
        #expect(decoded.origin?.app == .file)
        #expect(decoded.recordedAt?.source == .fileDate)
    }

    @Test("Tags and testing merge last-writer-wins; ties are order-independent; testing tie stays unmarked")
    func tagsAndTestingMerge() {
        let base = Self.importedManifest()
        let a = base.withTags(["alpha"], modifiedAt: Self.t0.addingTimeInterval(10))
        let b = base.withTags(["beta"], modifiedAt: Self.t0.addingTimeInterval(20))
        #expect(RecordingManifest.merge(local: a, server: b).tags == ["beta"])
        #expect(RecordingManifest.merge(local: b, server: a).tags == ["beta"])

        let tieA = base.withTags(["alpha"], modifiedAt: Self.t0.addingTimeInterval(30))
        let tieB = base.withTags(["beta"], modifiedAt: Self.t0.addingTimeInterval(30))
        #expect(RecordingManifest.merge(local: tieA, server: tieB).tags == RecordingManifest.merge(local: tieB, server: tieA).tags)
        #expect(RecordingManifest.merge(local: tieA, server: tieB).tags == ["alpha", "beta"])

        let marked = base.withTesting(true, modifiedAt: Self.t0.addingTimeInterval(50))
        let unmarked = base.withTesting(false, modifiedAt: Self.t0.addingTimeInterval(60))
        #expect(RecordingManifest.merge(local: marked, server: unmarked).testing == false)
        #expect(RecordingManifest.merge(local: unmarked, server: marked).testing == false)
        let tieMarked = base.withTesting(true, modifiedAt: Self.t0.addingTimeInterval(70))
        let tieUnmarked = base.withTesting(false, modifiedAt: Self.t0.addingTimeInterval(70))
        #expect(RecordingManifest.merge(local: tieMarked, server: tieUnmarked).testing == false)
    }

    @Test("Origin donations are grow-only unions; recordedAt and capture group are write-once")
    func originMerge() {
        let base = Self.importedManifest()
        let local = base.withOriginDonations(alsoIn: [.voiceMemos], alternateTitles: [AttributedTitle(source: .voiceMemos, title: "Memo")])
        let server = base.withOriginDonations(alsoIn: [.file], alternateTitles: [])
        let merged = RecordingManifest.merge(local: local, server: server)
        #expect(merged.origin?.alsoIn == [.file, .macWhisper, .voiceMemos])
        #expect(merged.origin?.alternateTitles?.count == 2)
        #expect(merged.origin?.app == .justPressRecord)
        #expect(merged.recordedAt == base.recordedAt)
        #expect(merged.captureGroupID == base.captureGroupID)
    }

    @Test("Tombstones strip v3 fields and still win every merge")
    func tombstoneStripsV3() {
        let base = Self.importedManifest()
        let tombstone = base.strippedTombstone(deletedAt: Self.t0.addingTimeInterval(99))
        #expect(tombstone.origin == nil && tombstone.tags == nil && tombstone.recordedAt == nil)
        let merged = RecordingManifest.merge(local: base.withTags(["x"], modifiedAt: Self.t0.addingTimeInterval(500)), server: tombstone)
        #expect(merged.isTombstoned)
        #expect(merged.tags == nil)
    }

    @Test("Tag normalization: trimmed, no #, lowercased, collapsed, capped, unique, sorted")
    func tagNormalization() {
        #expect(RecordingTags.normalized(["  #Work ", "work", "Big   Ideas", "", "#"]) == ["big ideas", "work"])
        #expect(RecordingTags.normalize(String(repeating: "x", count: 60))?.count == RecordingTags.maxLength)
    }

    @Test("Imported transcripts keep provenance and stay readable by older decoders")
    func transcriptProvenance() throws {
        let transcript = Transcript(
            recordingId: UUID(), engine: ImportedTranscriptEngine.engineID(source: .macWhisper, engine: "parakeet-v3"),
            model: "nvidia_parakeet-v3", localeIdentifier: "en", completedAt: Self.t0,
            segments: [TranscriptSegment(startMs: 0, endMs: 1_000, text: "x", speaker: "Speaker 1")],
            speakerNames: ["Speaker 1": "Alex"],
            provenance: TranscriptProvenance(importedFrom: .macWhisper, originalEngine: "parakeetKitPro", importBatchID: "b", sourceKey: "macwhisper:session:1")
        )
        #expect(transcript.engine == "imported.macwhisper.parakeet-v3")
        #expect(transcript.isImported)
        let renamed = transcript.renamingSpeaker("Speaker 1", to: "Sam", updatedAt: Self.t0.addingTimeInterval(5))
        #expect(renamed.provenance == transcript.provenance)
        let data = try AfterwordJSONCoding.makeEncoder().encode(transcript)
        #expect(try AfterwordJSONCoding.makeDecoder().decode(Transcript.self, from: data) == transcript)
        let legacy = try AfterwordJSONCoding.makeDecoder().decode(LegacyTranscript.self, from: data)
        #expect(legacy.engine == transcript.engine)
        #expect(ImportedTranscriptEngine.displayName(engineID: transcript.engine, provenance: transcript.provenance) == "MacWhisper · Parakeet v3 (imported)")
        #expect(RecordingStoreLayout.sanitizeEngineKey(transcript.engine) == "imported_macwhisper_parakeet-v3")
        #expect(ImportedTranscriptEngine.isImported(RecordingStoreLayout.sanitizeEngineKey(transcript.engine)))
    }

    @Test("Imported transcripts never satisfy a native engine slot")
    func importedTranscriptDoesNotSatisfyNativeEngine() {
        let manifest = Self.importedManifest()
        let recording = StoredRecording(
            manifest: manifest,
            audioURL: URL(fileURLWithPath: "/tmp/x.m4a"),
            transcriptsByEngine: ["imported.macwhisper.parakeet-v3": Transcript(
                recordingId: manifest.id, engine: "imported.macwhisper.parakeet-v3", localeIdentifier: "en",
                completedAt: Self.t0, segments: []
            )]
        )
        #expect(recording.isReadyForTranscription(engineID: ParakeetModelCatalog.engineID))
    }

    @Test("Archival import extensions are safe filenames; single-file import list is unchanged")
    func archivalExtensions() {
        #expect(AudioCaptureConfiguration.allowedExtensions == ["aac", "caf", "m4a"])
        for ext in ["aiff", "mp3", "m4a"] {
            let m = RecordingManifest(id: UUID(), createdAt: Self.t0, sourceDevice: .mac, audioFilename: "audio.\(ext)",
                                      durationMs: 1, audioByteCount: 1, audioSHA256: Self.sha)
            #expect(m.hasSafeAudioFilename)
        }
    }

    @Test("Saving a manifest that merely lacks v3 fields never clears them in CloudKit")
    func cloudFieldsNotCleared() {
        let t = Self.t0
        let legacy = RecordingManifest(id: UUID(), createdAt: t, sourceDevice: .iPhone, audioFilename: "audio.aac",
                                       durationMs: 1, audioByteCount: 1, audioSHA256: Self.sha)
        let kept = ManifestV3CloudUpdates.updates(for: legacy, storedTagsModifiedAt: t)
        #expect(kept == ManifestV3CloudUpdates())   // every field: keep

        let cleared = legacy.withTags(["a"], modifiedAt: t.addingTimeInterval(10)).withTags([], modifiedAt: t.addingTimeInterval(20))
        #expect(ManifestV3CloudUpdates.updates(for: cleared, storedTagsModifiedAt: t.addingTimeInterval(10)).tags == .clear)
        #expect(ManifestV3CloudUpdates.updates(for: cleared, storedTagsModifiedAt: t.addingTimeInterval(30)).tags == .keep)

        let tagged = legacy.withTags(["work"], modifiedAt: t)
        #expect(ManifestV3CloudUpdates.updates(for: tagged, storedTagsModifiedAt: nil).tags == .set(["work"]))
        let tombstone = ManifestV3CloudUpdates.updates(for: tagged.strippedTombstone(deletedAt: t), storedTagsModifiedAt: t)
        #expect(tombstone.tags == .clear && tombstone.origin == .clear)
    }
}

@Suite("Import: when an MP4 says it was made")
struct MediaInspectorTests {
    private let folder = TemporaryFolder()

    private static func bigEndian(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func box(_ type: String, _ payload: Data, longSize: Bool = false) -> Data {
        longSize
            ? bigEndian(UInt32(1)) + Data(type.utf8) + bigEndian(UInt64(payload.count + 16)) + payload
            : bigEndian(UInt32(payload.count + 8)) + Data(type.utf8) + payload
    }

    /// `created`: seconds since 1904, in the 32-bit (version 0) or 64-bit (version 1) `mvhd` layout.
    private static func moov(created: UInt64, version: UInt8 = 0) -> Data {
        let time = version == 1 ? bigEndian(created) : bigEndian(UInt32(created))
        let mvhd = box("mvhd", Data([version, 0, 0, 0]) + time + Data(repeating: 0, count: 88))
        return box("moov", box("udta", Data(repeating: 0, count: 12)) + mvhd)
    }

    private func write(_ data: Data) throws -> URL {
        let url = folder.url.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return url
    }

    @Test("The mvhd time is read before or after the audio, in both layouts; zero, missing or cut short is no date")
    func creationTime() throws {
        let when = Date(timeIntervalSince1970: 1_760_000_000)
        let created = UInt64(1_760_000_000 + MediaInspector.quickTimeEpochOffset)
        let ftyp = Self.box("ftyp", Data("M4A \0\0\0\0".utf8)), audio = Data(repeating: 0xA5, count: 5_000)
        let dated = [
            ftyp + Self.moov(created: created) + Self.box("mdat", audio),
            ftyp + Self.box("mdat", audio, longSize: true) + Self.moov(created: created, version: 1),
        ]
        for file in dated {
            let url = try write(file)
            #expect(MediaInspector.isMP4Family(url))
            #expect(try MediaInspector.mp4CreationTime(url) == when)
        }
        let undated = [
            ftyp + Self.moov(created: 0) + Self.box("mdat", audio),
            ftyp + Self.box("mdat", audio),
            (ftyp + Self.box("mdat", audio) + Self.moov(created: created)).dropLast(20),
        ]
        for file in undated {
            #expect(try MediaInspector.mp4CreationTime(write(file)) == nil)
        }
        #expect(!MediaInspector.isMP4Family(try write(audio)))
        #expect(!MediaInspector.isMP4Family(folder.url.appendingPathComponent("missing.m4a")))
    }
}

@Suite("Library organization: sources, tags, testing, months, paired rows, structured search")
struct LibraryOrganizationTests {
    static func manifest(
        _ app: RecordingOriginApp? = nil, via: RecordingOriginApp? = nil, also: [RecordingOriginApp]? = nil,
        device: CaptureDevice = .unknown, date: Date, tags: [String]? = nil, testing: Bool? = nil,
        group: UUID? = nil, duration: Int = 60_000, trashed: Bool = false
    ) -> RecordingManifest {
        RecordingManifest(
            id: UUID(), createdAt: date, sourceDevice: .mac, audioFilename: "audio.m4a", durationMs: duration,
            audioByteCount: 1, audioSHA256: ImportModelTests.sha, trashedAt: trashed ? date : nil,
            origin: app.map { RecordingOrigin(app: $0, via: via, importBatchID: "b", captureDevice: device, alsoIn: also) },
            tags: tags, tagsModifiedAt: tags == nil ? nil : date, testing: testing, captureGroupID: group
        )
    }

    @Test("Structured search parses source:, tag:, #tag, is:testing, device:, and free text")
    func parse() {
        let search = LibrarySearch.parse("source:jpr tag:Meetings #ideas is:testing device:watch budget review source:nope")
        #expect(search.sources == [.source(.justPressRecord)])
        #expect(search.tags == ["meetings", "ideas"])
        #expect(search.testingOnly)
        #expect(search.captureDevice == .appleWatch)
        #expect(search.text == "budget review source:nope")
    }

    @Test("Metadata matching: sources OR, tags AND, macwhisper matches via and also-in")
    func matching() {
        let d = Date(timeIntervalSince1970: 1_790_000_000)
        let jpr = Self.manifest(.justPressRecord, also: [.macWhisper], device: .appleWatch, date: d, tags: ["work", "meetings"], testing: true)
        let memo = Self.manifest(.voiceMemos, via: .macWhisper, date: d)
        let native = Self.manifest(date: d)
        #expect(LibrarySearch.parse("source:jpr").matchesMetadata(jpr))
        #expect(!LibrarySearch.parse("source:jpr").matchesMetadata(memo))
        #expect(LibrarySearch.parse("source:macwhisper").matchesMetadata(jpr))
        #expect(LibrarySearch.parse("source:macwhisper").matchesMetadata(memo))
        #expect(!LibrarySearch.parse("source:macwhisper").matchesMetadata(native))
        #expect(LibrarySearch.parse("source:afterword").matchesMetadata(native))
        #expect(LibrarySearch.parse("source:jpr source:vm").matchesMetadata(memo))
        #expect(LibrarySearch.parse("tag:work tag:meetings").matchesMetadata(jpr))
        #expect(!LibrarySearch.parse("tag:work tag:ideas").matchesMetadata(jpr))
        #expect(LibrarySearch.parse("is:testing").matchesMetadata(jpr))
        #expect(!LibrarySearch.parse("is:testing").matchesMetadata(memo))
        #expect(LibraryScope.source(.voiceMemos).includes(memo))
        #expect(LibraryScope.source(.afterword).includes(native))
        #expect(LibraryScope.tag("work").includes(jpr))
        #expect(LibraryScope.testing.includes(jpr))
    }

    @Test("A quoted tag may contain spaces, also with curly quotes or the closing one still missing", arguments: [
        #"tag:"team sync" budget"#, #"#"Team Sync" budget"#, "TAG:“team sync” budget", #"budget tag:"team sync"#,
    ])
    func quotedTag(query: String) {
        let search = LibrarySearch.parse(query)
        #expect(search.tags == ["team sync"])
        #expect(search.text == "budget")
    }

    @Test("Folded text finds what a case-insensitive search of the original finds")
    func foldedSearch() {
        let texts = ["The Quarterly PLANNING call", "Cafe\u{301} crème at 10:30", "Straße in München", "МОСКВА встреча", "会议 记录 Meeting", ""]
        for text in texts {
            for needle in ["quarterly", "PLAN", "café", "cafe", "CRÈME", "strasse", "straße", "москва", "会议", "meeting", "10:30", "zz", ""] {
                #expect(SearchText(text).contains(SearchText(needle)) == text.localizedCaseInsensitiveContains(needle), "\(text) | \(needle)")
            }
        }
    }

    @Test("A search is reused until the query or the library changes, and is never stale")
    func searchResultReuse() {
        var library = ["Budget review", "Standup"]
        var scans = 0
        var result = LibrarySearchResult<String>()
        func matches(_ query: String) -> [String] {
            result.items(for: query) {
                scans += 1
                return library.filter { $0.localizedCaseInsensitiveContains(query) }
            }
        }
        // Redraws with the same query and library share one scan, also when nothing matched.
        #expect(matches("budget") == ["Budget review"])
        #expect(matches("budget") == ["Budget review"])
        #expect(scans == 1)
        #expect(matches("offsite").isEmpty && matches("offsite").isEmpty)
        #expect(scans == 2)
        #expect(matches("standup") == ["Standup"])
        #expect(scans == 3)

        library = ["Budget review", "Standup", "Standup with Sam"]
        result.invalidate()
        #expect(matches("standup") == ["Standup", "Standup with Sam"])
        #expect(scans == 4)
    }

    @Test("Months newest first by recording date; paired captures fold into one row")
    func grouping() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let nov = Date(timeIntervalSince1970: 1_794_000_000)   // 2026-11
        let mar = Date(timeIntervalSince1970: 1_741_000_000)   // 2025-03
        let group = UUID()
        let watch = Self.manifest(.justPressRecord, device: .appleWatch, date: nov, group: group, duration: 100)
        let phone = Self.manifest(.justPressRecord, device: .iPhone, date: nov.addingTimeInterval(5), group: group, duration: 90)
        let older = Self.manifest(.justPressRecord, date: mar)
        let sections = LibraryGrouping.byMonth([older, watch, phone], calendar: calendar) { $0 }
        #expect(sections.map(\.id) == ["2026-11", "2025-03"])
        #expect(sections[0].rows.count == 1)
        #expect(sections[0].rows[0].primary.id == watch.id)
        #expect(sections[0].rows[0].paired.map(\.id) == [phone.id])
    }

    @Test("Origin line reads like the mockup")
    func originLine() {
        let d = Date()
        #expect(LibraryOriginDescription.line(for: Self.manifest(.voiceMemos, via: .macWhisper, device: .appleWatch, date: d)) == "Voice Memos, via MacWhisper · Apple Watch")
        #expect(LibraryOriginDescription.line(for: Self.manifest(.justPressRecord, also: [.macWhisper], date: d)) == "Just Press Record · also in MacWhisper")
        #expect(LibraryOriginDescription.line(for: Self.manifest(.justPressRecord, date: d)) == "Just Press Record · device unknown")
        let native = RecordingManifest(id: UUID(), createdAt: d, sourceDevice: .appleWatch, audioFilename: "audio.aac",
                                       durationMs: 1, audioByteCount: 1, audioSHA256: ImportModelTests.sha)
        #expect(LibraryOriginDescription.line(for: native) == "Afterword · Apple Watch")
    }

    @Test("Sidebar counts: live only, Afterword always visible, tags sorted")
    func counts() {
        let d = Date()
        let counts = LibraryCounts(manifests: [
            Self.manifest(.justPressRecord, date: d, tags: ["b", "a"], testing: true),
            Self.manifest(.voiceMemos, via: .macWhisper, date: d, tags: ["a"]),
            Self.manifest(.justPressRecord, date: d, trashed: true)
        ])
        #expect(counts.all == 2 && counts.testing == 1)
        #expect(counts.visibleSources == [.afterword, .voiceMemos, .justPressRecord])
        #expect(counts.tags == ["a", "b"] && counts.byTag["a"] == 2)
    }

    @Test("Bulk actions only touch the visible part of a selection")
    func actionableSelection() {
        let a = UUID(), b = UUID(), hidden = UUID()
        #expect(LibrarySelection.actionable([a, b, hidden], visible: [b, a]) == [a, b])
        #expect(LibrarySelection.actionable([hidden], visible: [a]).isEmpty)
    }

    @Test("A paired capture is reachable from its partner")
    func pairedCapturesReachable() {
        let group = UUID(), t = Date()
        let watch = Self.manifest(.justPressRecord, device: .appleWatch, date: t, group: group)
        let phone = Self.manifest(.justPressRecord, device: .iPhone, date: t, group: group)
        let other = Self.manifest(.justPressRecord, device: .iPhone, date: t)
        let paired = LibraryGrouping.pairedCaptures(of: phone, in: [watch, phone, other]) { $0 }
        #expect(paired.map(\.id) == [watch.id])
        #expect(LibraryGrouping.pairedCaptures(of: other, in: [watch, phone, other]) { $0 }.isEmpty)
    }
}

@Suite("Import safety: queue lanes and upload gate (release gate 3)")
struct ImportQueueAndUploadTests {
    static func stored(_ manifest: RecordingManifest) -> StoredRecording {
        StoredRecording(manifest: manifest, audioURL: URL(fileURLWithPath: "/tmp/\(manifest.id).m4a"))
    }

    static func manifest(imported: Bool, date: Date) -> RecordingManifest {
        RecordingManifest(
            id: UUID(), createdAt: date, sourceDevice: .appleWatch, audioFilename: "audio.m4a", durationMs: 1_000,
            audioByteCount: 1_000, audioSHA256: ImportModelTests.sha,
            origin: imported ? RecordingOrigin(app: .justPressRecord, importBatchID: "batch-1", captureDevice: .appleWatch) : nil
        )
    }

    @Test("Imports never enter the automatic lane; backfill is opt-in, newest first, and yields to new recordings")
    func queueLanes() async throws {
        let old = Self.manifest(imported: true, date: Date(timeIntervalSince1970: 1_500_000_000))
        let newerImport = Self.manifest(imported: true, date: Date(timeIntervalSince1970: 1_700_000_000))
        let native = Self.manifest(imported: false, date: Date(timeIntervalSince1970: 1_800_000_000))

        let planner = try TranscriptionQueuePlanner()
        #expect(try await planner.nextAttempt(from: [old, newerImport].map(Self.stored), defaultEngineID: "parakeet") == nil)

        let withNative = try await planner.nextAttempt(from: [old, newerImport, native].map(Self.stored), defaultEngineID: "parakeet",
                                                       importBackfill: ImportBackfillPolicy(enabled: true))
        #expect(withNative?.key.recordingId == native.id)
        _ = try await planner.markCompleted(attemptId: withNative!.attemptId)

        let backfill = try await planner.nextAttempt(from: [old, newerImport].map(Self.stored), defaultEngineID: "parakeet",
                                                     importBackfill: ImportBackfillPolicy(enabled: true))
        #expect(backfill?.key.recordingId == newerImport.id)
        _ = try await planner.markCompleted(attemptId: backfill!.attemptId)

        let paused = try await planner.nextAttempt(from: [old].map(Self.stored), defaultEngineID: "parakeet",
                                                   importBackfill: ImportBackfillPolicy(enabled: true, paused: true))
        #expect(paused == nil)
        let offAuto = try await planner.nextAttempt(from: [old].map(Self.stored), defaultEngineID: "parakeet", includeAutomatic: false,
                                                    importBackfill: ImportBackfillPolicy(enabled: true))
        #expect(offAuto == nil)
    }

    @Test("Upload gate: unapproved imports are held; natives, tombstones flow; approved audio is paced")
    func uploadGate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let imported = Self.manifest(imported: true, date: now)
        let native = Self.manifest(imported: false, date: now)
        let none = ImportUploadApprovals()
        let pacer = ImportUploadPacer(minimumInterval: 60, maxBytesPerHour: 3_000)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .recording, approvals: none, pacer: pacer, now: now) == .holdUnapproved)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .audio(bytes: 1_000), approvals: none, pacer: pacer, now: now) == .holdUnapproved)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .transcript(nil), approvals: none, pacer: pacer, now: now) == .holdUnapproved)
        #expect(ImportUploadGate.decide(manifest: native, kind: .audio(bytes: 10_000_000), approvals: none, pacer: pacer, now: now) == .allow)
        let donated = TranscriptProvenance(importedFrom: .macWhisper, importBatchID: "batch-1")
        #expect(ImportUploadGate.decide(manifest: native, kind: .transcript(donated), approvals: none, pacer: pacer, now: now) == .holdUnapproved)
        #expect(ImportUploadGate.decide(manifest: imported.strippedTombstone(deletedAt: now), kind: .recording, approvals: none, pacer: pacer, now: now) == .allow)

        let approved = ImportUploadApprovals(approvedBatches: ["batch-1": now])
        #expect(ImportUploadGate.decide(manifest: imported, kind: .recording, approvals: approved, pacer: pacer, now: now) == .allow)
        var used = pacer
        #expect(ImportUploadGate.decide(manifest: imported, kind: .audio(bytes: 2_000), approvals: approved, pacer: used, now: now) == .allow)
        used.record(bytes: 2_000, now: now)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .audio(bytes: 500), approvals: approved, pacer: used, now: now.addingTimeInterval(30)) == .holdPaced)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .audio(bytes: 2_000), approvals: approved, pacer: used, now: now.addingTimeInterval(120)) == .holdPaced)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .audio(bytes: 500), approvals: approved, pacer: used, now: now.addingTimeInterval(120)) == .allow)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .audio(bytes: 2_000), approvals: approved, pacer: used, now: now.addingTimeInterval(3_700)) == .allow)
        // Once CloudKit has the record (another device approved it), edits flow from any device; imported audio
        // still only ever goes up from the approving hub.
        #expect(ImportUploadGate.decide(manifest: imported, kind: .recording, approvals: none, pacer: pacer, recordInCloud: true, now: now) == .allow)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .transcript(donated), approvals: none, pacer: pacer, recordInCloud: true, now: now) == .allow)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .transcript(nil), approvals: none, pacer: pacer, parentInCloud: true, now: now) == .allow)
        #expect(ImportUploadGate.decide(manifest: native, kind: .transcript(donated), approvals: none, pacer: pacer, parentInCloud: true, now: now) == .holdUnapproved)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .audio(bytes: 1), approvals: none, pacer: pacer, parentInCloud: true, now: now) == .holdUnapproved)
        var quota = approved
        quota.pausedUntil = now.addingTimeInterval(900)
        #expect(ImportUploadGate.decide(manifest: imported, kind: .audio(bytes: 1), approvals: quota, pacer: pacer, now: now) == .holdPaced)
    }

    @Test("Approvals persist under Imports/ and fail closed when unreadable")
    func approvalsPersistence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("approvals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(ImportUploadApprovals.load(libraryRoot: root).approvedBatches.isEmpty)
        try ImportUploadApprovals(approvedBatches: ["b": Date()]).save(libraryRoot: root)
        #expect(ImportUploadApprovals.load(libraryRoot: root).isApproved("b"))
        try Data("garbage".utf8).write(to: ImportUploadApprovals.url(libraryRoot: root))
        #expect(!ImportUploadApprovals.load(libraryRoot: root).isApproved("b"))
    }

    @Test("The iPhone fetch scope is the Library zone only, so organizing imports never downloads audio")
    func iPhoneFetchScope() {
        #expect(CloudZone.fetched(byPhone: true).map(\.rawValue) == ["Library", "Private"])
        #expect(CloudZone.fetched(byPhone: false).map(\.rawValue) == ["Library", "Audio", "Private", "PrivateAssets"])

        let allCreated = Set(CloudZone.allCases.map(\.rawValue))
        // What Sync Now reads by itself as well.
        #expect(CloudZone.fetched(byPhone: true, createdZones: allCreated, privatePaused: false) == [.library, .privateItems])
        #expect(CloudZone.fetched(byPhone: true, createdZones: allCreated, privatePaused: true) == [.library])
        #expect(CloudZone.fetched(byPhone: true, createdZones: [], privatePaused: false) == [.library])
        #expect(CloudZone.fetched(byPhone: false, createdZones: allCreated, privatePaused: false) == CloudZone.allCases)
        #expect(CloudZone.fetched(byPhone: false, createdZones: allCreated, privatePaused: true) == [.library, .audio])
        #expect(CloudZone.excludedFromFetch(byPhone: true, createdZones: allCreated, privatePaused: false).map(\.rawValue) == ["Audio", "PrivateAssets"])
        #expect(CloudZone.excludedFromFetch(byPhone: true, createdZones: ["Library"], privatePaused: false).map(\.rawValue) == ["Audio", "Private", "PrivateAssets"])
        #expect(CloudZone.excludedFromFetch(byPhone: true, createdZones: allCreated, privatePaused: true).map(\.rawValue) == ["Audio", "Private", "PrivateAssets"])
        #expect(CloudZone.excludedFromFetch(byPhone: false, createdZones: allCreated, privatePaused: false).isEmpty)
        #expect(CloudZone.excludedFromFetch(byPhone: false, createdZones: ["Library", "Audio"], privatePaused: false).map(\.rawValue) == ["Private", "PrivateAssets"])
        #expect(CloudZone.excludedFromFetch(byPhone: false, createdZones: allCreated, privatePaused: true).map(\.rawValue) == ["Private", "PrivateAssets"])
    }

    @Test("A library change posted by another copy of the app reaches the running one, once")
    func changeSignal() async throws {
        let folder = TemporaryFolder()
        let fired = Mutex(0)
        let watcher = ImportLibraryChangeWatcher(libraryRoot: folder.url) { fired.withLock { $0 += 1 } }
        watcher.start()
        defer { watcher.stop() }
        let token = try ImportLibraryChangeSignal.post(libraryRoot: folder.url, reason: "recording")
        #expect(ImportLibraryChangeSignal.token(libraryRoot: folder.url) == token)
        let deadline = Date().addingTimeInterval(5)
        while fired.withLock({ $0 }) == 0 && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(fired.withLock { $0 } == 1)
    }
}
