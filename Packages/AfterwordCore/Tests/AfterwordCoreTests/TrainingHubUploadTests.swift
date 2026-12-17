import Compression
import Foundation
import Testing
@testable import AfterwordCore

private let now = Date(timeIntervalSince1970: 1_765_560_000) // 2025-12-12T17:20:00Z

private func phoneStore() -> (TrainingStore, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("TrainingHubUpload-\(UUID().uuidString)", isDirectory: true)
    let store = TrainingStore(root: root)
    store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.enrolled = true }, now: now)
    return (store, root)
}

private func wav(in root: URL) throws -> URL {
    let folder = root.deletingLastPathComponent().appendingPathComponent("incoming-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("clip.wav")
    try Data(repeating: 7, count: 3_000).write(to: url)
    return url
}

private func record(at time: TimeInterval, source: TrainingSource = .iosKeyboard) -> TrainingDictationRecord {
    TrainingDictationRecord(capturedAt: time, source: source, rawText: "send it to the hub")
}

private func files(in folder: URL) -> [String] {
    (FileManager.default.subpaths(atPath: folder.path) ?? []).sorted()
}

@Suite("Training Capture: sending to the hub over the tailnet (DEC-44)")
struct TrainingHubUploadTests {
    @Test("An upload sends only days changed since the last accepted snapshot, and every day still holding audio")
    func incrementalSnapshot() throws {
        let (store, root) = phoneStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = now.timeIntervalSince1970 - 3 * 86_400
        let recent = now.timeIntervalSince1970 - 60
        let oldRecord = try #require(store.appendDictation(record(at: old), audio: nil))
        _ = try #require(store.appendDictation(record(at: recent), audio: try wav(in: root)))
        let oldDay = TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: oldRecord.capturedAt))
        let recentDay = TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: recent))
        let cutoff = Date().addingTimeInterval(-600)
        try FileManager.default.setAttributes([.modificationDate: cutoff.addingTimeInterval(-60)],
                                              ofItemAtPath: root.appendingPathComponent("\(oldDay)/dictations.jsonl").path)

        let incremental = root.deletingLastPathComponent().appendingPathComponent("snap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: incremental) }
        #expect(store.exportSnapshot(to: incremental, changedSince: cutoff.timeIntervalSince1970))
        #expect(files(in: incremental).contains("\(recentDay)/audio"))
        #expect(!files(in: incremental).contains(oldDay))
        #expect(files(in: incremental).contains(TrainingStore.deviceFileName))

        let full = root.deletingLastPathComponent().appendingPathComponent("snap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: full) }
        #expect(store.exportSnapshot(to: full))
        #expect(files(in: full).contains("\(oldDay)/dictations.jsonl"))
    }

    @Test("A Warm Session clip waits staged, then is kept with what the keyboard knows, or dropped")
    func warmStaging() throws {
        let (store, root) = phoneStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let job = UUID().uuidString
        let clip = try wav(in: root)
        #expect(store.stageWarmDictation(record(at: now.timeIntervalSince1970, source: .iosWarmSession), audio: clip, jobID: job))
        #expect(!FileManager.default.fileExists(atPath: clip.path))  // moved, not copied
        #expect(store.summary(now: now).dictations == 0)
        let kept = try #require(store.keepStagedWarm(jobID: job) { $0.insertedText = "Send it to the hub." })
        #expect(kept.source == .iosWarmSession && kept.insertedText == "Send it to the hub." && kept.audioFile != nil)
        #expect(store.summary(now: now).audioFiles == 1)
        #expect(store.keepStagedWarm(jobID: job) { _ in } == nil)  // once only

        let dropped = UUID().uuidString
        #expect(store.stageWarmDictation(record(at: now.timeIntervalSince1970, source: .iosWarmSession), audio: try wav(in: root), jobID: dropped))
        store.discardStagedWarm(jobID: dropped)
        #expect(files(in: root.appendingPathComponent(".warm")).isEmpty)

        // Paused: nothing is staged and the clip stays the caller's.
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.paused = true }, now: now)
        let paused = try wav(in: root)
        #expect(!store.stageWarmDictation(record(at: now.timeIntervalSince1970, source: .iosWarmSession), audio: paused, jobID: UUID().uuidString))
        #expect(FileManager.default.fileExists(atPath: paused.path))

        // Delete Everything takes staged clips and archives on their way with it.
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.paused = false }, now: now)
        #expect(store.stageWarmDictation(record(at: now.timeIntervalSince1970, source: .iosWarmSession), audio: try wav(in: root), jobID: UUID().uuidString))
        _ = try #require(store.uploadFolder())
        #expect(store.deleteEverything(now: now))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".warm").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".upload").path))
    }

    @Test("The hub's endpoint is used only when it names this very device, over HTTPS")
    func endpointBinding() throws {
        let (store, root) = phoneStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try #require(store.device())
        func write(_ endpoint: TrainingHubEndpoint) throws {
            try JSONEncoder().encode(endpoint).write(to: root.appendingPathComponent(TrainingStore.hubEndpointFileName))
        }
        try write(TrainingHubEndpoint(url: "https://hub.example.ts.net:10000", token: "t", deviceID: UUID().uuidString))
        #expect(store.hubEndpoint() == nil)
        try write(TrainingHubEndpoint(url: "http://hub.example.ts.net:10000", token: "t", deviceID: device.deviceID))
        #expect(store.hubEndpoint() == nil)
        try write(TrainingHubEndpoint(url: "https://hub.example.ts.net:10000", token: "t", deviceID: device.deviceID, hubName: "M5 Hub"))
        #expect(store.hubEndpoint()?.hubName == "M5 Hub")
    }

    @Test("The archive is a raw-deflated ustar: names, sizes, checksums and the end marker")
    func archive() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TrainingArchive-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("2025-12-12/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: folder.appendingPathComponent("device.json"))
        try Data(repeating: 1, count: 1_000).write(to: audio.appendingPathComponent("\(UUID().uuidString).wav"))
        let out = folder.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).deflate")
        defer { try? FileManager.default.removeItem(at: out) }
        try TrainingArchive.write(TrainingArchive.entries(in: folder), to: out)

        var tar = Data()
        var input = try Data(contentsOf: out)
        let inflate = try InputFilter<Data>(.decompress, using: .zlib) { (count: Int) -> Data? in
            let chunk = input.prefix(count)
            input.removeFirst(chunk.count)
            return chunk.isEmpty ? nil : Data(chunk)
        }
        while let page = try inflate.readData(ofLength: 65_536), !page.isEmpty { tar.append(page) }

        var offset = 0
        var names: [String] = []
        while offset + 512 <= tar.count {
            let header = [UInt8](tar[offset..<(offset + 512)])
            if header.allSatisfy({ $0 == 0 }) { break }
            let name = String(decoding: header[0..<100].prefix { $0 != 0 }, as: UTF8.self)
            let size = Int(String(decoding: header[124..<135], as: UTF8.self), radix: 8) ?? -1
            let stored = Int(String(decoding: header[148..<154], as: UTF8.self), radix: 8)
            var blank = header
            blank.replaceSubrange(148..<156, with: [UInt8](repeating: 0x20, count: 8))
            #expect(stored == blank.reduce(0) { $0 + Int($1) })
            #expect(String(decoding: header[257..<262], as: UTF8.self) == "ustar")
            names.append(name)
            offset += 512 + (size + 511) / 512 * 512
        }
        #expect(names.first == "2025-12-12/")
        #expect(names.contains("device.json") && names.contains { $0.hasPrefix("2025-12-12/audio/") && $0.hasSuffix(".wav") })
        #expect(tar.count == offset + 1_024 && tar.suffix(1_024).allSatisfy { $0 == 0 })
    }

    @Test("The hub's receipt is kept and reclaims the clips it lists; a refusal only records why")
    func receiptAnswer() throws {
        let (store, root) = phoneStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = try #require(store.appendDictation(record(at: Date().timeIntervalSince1970 - 60), audio: try wav(in: root)))
        let device = try #require(store.device())
        let uploader = TrainingHubUploader(store: store, configuration: .ephemeral)
        let info = TrainingHubUploader.TaskInfo(kind: .handoff, file: "handoff-x.deflate", snapshotAt: 1_000, hubURL: "https://hub:10000", bytes: 42)

        uploader.finish(info, code: 401, body: Data(#"{"ok":false,"error":"not authorized"}"#.utf8), error: nil)
        #expect(store.uploadStatus().lastError?.contains("pairs again") == true)
        #expect(store.summary().audioFiles == 1)

        let receipt = TrainingCollectionReceipt(collectedAt: Date().timeIntervalSince1970, deviceID: device.deviceID, generation: device.generation,
                                                audioIDs: [kept.id], collectorName: "M5 Hub")
        let body = try JSONSerialization.data(withJSONObject: ["ok": true, "receipt": try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt))])
        uploader.finish(info, code: 200, body: body, error: nil)
        let status = store.uploadStatus()
        #expect(status.lastError == nil && status.lastSnapshotAt == 1_000 && status.hubURL == "https://hub:10000" && status.lastCollectedAudio == 1)
        #expect(store.summary().audioFiles == 0 && store.summary().dictations == 1)
    }
}
