#if canImport(AVFoundation)
import AVFoundation
import Foundation
import Testing
@testable import AfterwordCore

@Suite("Import: media inspection and acoustic fingerprints")
struct ImportFingerprintTests {
    @Test("Fingerprints: re-encodes and trims match, a second microphone is the same event, unrelated audio and silence never match")
    func acousticClasses() throws {
        let dir = ImportFixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let speech = ImportFixtures.speechLike(seconds: 90, seed: 7)
        let a = try AudioAnalyzer.analyze(try ImportFixtures.writeM4A(speech, to: dir.appendingPathComponent("a.m4a")))
        func analyze(_ samples: [Float], _ name: String, bitRate: Int = 32_000) throws -> AudioAnalysis {
            try AudioAnalyzer.analyze(try ImportFixtures.writeM4A(samples, to: dir.appendingPathComponent(name), bitRate: bitRate))
        }
        let reencoded = try #require(AcousticMatcher.compare(a.features, try analyze(speech, "b.m4a", bitRate: 24_000).features))
        #expect(reencoded.isSameAudio)
        #expect(abs(reencoded.offsetSeconds) < 0.1 && reencoded.coverageA > 0.98 && reencoded.coverageB > 0.98)

        let trimmed = try #require(AcousticMatcher.compare(a.features, try analyze(Array(speech[(16_000 * 30)...]), "c.m4a").features))
        #expect(trimmed.isSameAudio)
        #expect(abs(trimmed.offsetSeconds - 30) < 0.2)
        #expect(trimmed.coverageA < 0.7 && trimmed.coverageB > 0.98)

        let other = AcousticMatcher.compare(a.features, try analyze(ImportFixtures.speechLike(seconds: 90, seed: 99), "d.m4a").features)
        #expect(other.map { !$0.isSameAudio && !$0.isSameEvent } ?? true)

        let mic = try #require(AcousticMatcher.compare(a.features, try analyze(ImportFixtures.otherMicrophone(speech, delaySamples: 3_700, seed: 5), "e.m4a").features))
        #expect(!mic.isSameAudio)
        #expect(mic.isSameEvent)

        let silence = try analyze([Float](repeating: 0, count: 16_000 * 60), "s.m4a")
        #expect(silence.isNearSilent)
        #expect(AcousticMatcher.compare(a.features, silence.features) == nil)
        let roomTone = try analyze(ImportFixtures.noise(seconds: 60, seed: 3, level: 0.0015), "r.m4a")
        #expect(roomTone.isNearSilent)
        // A quiet but real recording (speech around -50 dBFS over a -70 dBFS floor) is not silence.
        let quiet = try analyze(speech.map { $0 * 0.01 }, "q.m4a")
        #expect(!quiet.isNearSilent)
        #expect(AcousticMatcher.compare(a.features, quiet.features)?.isSameAudio == true)
    }

    @Test("Decoded-PCM hash is stable for the same coded audio and the analysis caches by SHA-256")
    func pcmHashAndCache() throws {
        let dir = ImportFixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try ImportFixtures.writeM4A(ImportFixtures.speechLike(seconds: 20, seed: 21), to: dir.appendingPathComponent("a.m4a"))
        let rewrapped = dir.appendingPathComponent("b.m4a")
        try ImportFixtures.rewrap(original, to: rewrapped, creationTime: Date(timeIntervalSince1970: 1_700_000_000), jprJSON: ["_root": ["srcwatch": true]])
        let a = try AudioAnalyzer.analyze(original)
        let b = try AudioAnalyzer.analyze(rewrapped)
        #expect(a.fileSHA256 != b.fileSHA256)
        #expect(a.payloadSHA256 != nil && a.payloadSHA256 == b.payloadSHA256)
        #expect(a.pcmSHA256 == b.pcmSHA256)
        #expect(abs(a.durationMs - 20_000) < 100)
        #expect(b.mvhdCreationTime == Date(timeIntervalSince1970: 1_700_000_000))

        let cache = dir.appendingPathComponent("cache")
        let first = try AudioAnalyzer.analyze(original, sha256: a.fileSHA256, cacheDirectory: cache)
        #expect(FileManager.default.fileExists(atPath: cache.appendingPathComponent("\(a.fileSHA256).analysis.json").path))
        let second = try AudioAnalyzer.analyze(original, sha256: a.fileSHA256, cacheDirectory: cache)
        #expect(first == second)
    }

    @Test("Simultaneous captures: originals on different (or unknown) devices overlapping in time; copies and same-device never")
    func simultaneousCaptureRule() {
        let descriptor = ImportSourceDescriptor(kind: .justPressRecord, path: "/x")
        let t = Date(timeIntervalSince1970: 1_790_000_000)
        func c(_ app: RecordingOriginApp, via: RecordingOriginApp? = nil, _ device: CaptureDevice, start: Date) -> ImportCandidate {
            ImportCandidate(sourceApp: app, via: via, sourceID: UUID().uuidString, descriptor: descriptor, stagedAudioPath: nil,
                            captureDevice: device, dateCandidates: [RecordedAtCandidate(date: start, source: .mvhd)])
        }
        let watch = c(.justPressRecord, .appleWatch, start: t)
        #expect(ImportPlanner.isSimultaneousCapture(watch, 600, c(.justPressRecord, .iPhone, start: t.addingTimeInterval(5)), 600))
        #expect(ImportPlanner.isSimultaneousCapture(watch, 600, c(.voiceMemos, via: .macWhisper, .unknown, start: t.addingTimeInterval(60)), 500))
        #expect(!ImportPlanner.isSimultaneousCapture(watch, 600, c(.justPressRecord, .appleWatch, start: t), 600))
        #expect(!ImportPlanner.isSimultaneousCapture(watch, 600, c(.macWhisper, .unknown, start: t), 600))
        #expect(!ImportPlanner.isSimultaneousCapture(watch, 600, c(.justPressRecord, .iPhone, start: t.addingTimeInterval(500)), 600))
    }

    @Test("A damaged file fails analysis instead of importing a truncated prefix")
    func damagedFileFails() throws {
        let dir = ImportFixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("junk.m4a")
        try Data(repeating: 0x42, count: 10_000).write(to: url)
        #expect(throws: AudioAnalyzerError.self) { _ = try AudioAnalyzer.analyze(url) }
    }

    @Test("MP4 inspection: boxes, mvhd, JPR2 user data, and trailing JSON")
    func mp4Inspection() throws {
        let dir = ImportFixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = try ImportFixtures.writeM4A(ImportFixtures.speechLike(seconds: 5, seed: 2), to: dir.appendingPathComponent("raw.m4a"))
        let jpr = dir.appendingPathComponent("jpr.m4a")
        let when = Date(timeIntervalSince1970: 1_760_000_000)
        try ImportFixtures.rewrap(raw, to: jpr, creationTime: when, jprJSON: ["_root": ["_class": "JPRAudioFileUserData", "srcwatch": false, "len": "5.0"]])
        let summary = try MediaInspector.inspectMP4(jpr)
        #expect(summary.boxes.map(\.type).contains("mdat"))
        #expect(summary.boxes.last?.type == "JPR2")
        #expect(summary.creationTime == when)
        #expect(summary.trailingByteCount == 0)
        let userData = try #require(summary.jprUserData.flatMap(JustPressRecordUserData.parse))
        #expect(userData.recordedOnWatch == false && userData.lengthSeconds == 5 && !userData.hasTranscript)

        // Older layout: JSON appended after the box list instead of inside a box.
        var trailing = try Data(contentsOf: raw)
        trailing.append(try JSONSerialization.data(withJSONObject: ["_root": ["srcwatch": true]]))
        let tail = dir.appendingPathComponent("tail.m4a")
        try trailing.write(to: tail)
        let tailSummary = try MediaInspector.inspectMP4(tail)
        #expect(tailSummary.trailingByteCount > 0)
        #expect(tailSummary.jprUserData.flatMap(JustPressRecordUserData.parse)?.recordedOnWatch == true)
    }

    @Test("ID3: podcast episodes are recognized; a bare MP3 is not")
    func id3() throws {
        let dir = ImportFixtures.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        func tag(_ frames: [(String, String)]) throws -> MediaInspector.ID3Summary? {
            var body = Data()
            for (id, text) in frames {
                let payload = Data([0]) + Data(text.utf8)
                var size = UInt32(payload.count).bigEndian
                body.append(Data(id.utf8))
                withUnsafeBytes(of: &size) { body.append(contentsOf: $0) }
                body.append(contentsOf: [0, 0])
                body.append(payload)
            }
            let n = body.count
            var data = Data("ID3".utf8) + Data([3, 0, 0])
            data.append(contentsOf: [UInt8((n >> 21) & 0x7F), UInt8((n >> 14) & 0x7F), UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)])
            let url = dir.appendingPathComponent("\(UUID().uuidString).mp3")
            try (data + body).write(to: url)
            return MediaInspector.inspectID3(url)
        }
        #expect(try tag([("TIT2", "e"), ("TALB", "s"), ("APIC", "x"), ("TYER", "2026")])?.looksLikePodcastEpisode == true)
        #expect(try tag([("TCON", "Podcast")])?.looksLikePodcastEpisode == true)
        #expect(try tag([("TIT2", "note")])?.looksLikePodcastEpisode == false)
        let bare = dir.appendingPathComponent("bare.mp3")
        try Data(repeating: 0xFF, count: 64).write(to: bare)
        #expect(MediaInspector.inspectID3(bare) == nil)
    }
}
#endif
