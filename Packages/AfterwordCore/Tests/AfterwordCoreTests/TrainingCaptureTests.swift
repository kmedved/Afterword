import Foundation
import Testing
@testable import AfterwordCore

private func temporaryRoot(_ name: String = "TrainingCaptureTests") -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
}

private let day: TimeInterval = 86_400
private let now = Date(timeIntervalSince1970: 1_765_560_000) // 2025-12-12T17:20:00Z

private func enrolledStore(retentionDays: Int = TrainingCapture.defaultRetentionDays) -> (TrainingStore, URL) {
    let root = temporaryRoot()
    let store = TrainingStore(root: root)
    store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), {
        $0.enrolled = true
        $0.consentedAt = now.timeIntervalSince1970
        $0.retentionDays = retentionDays
    }, now: now)
    return (store, root)
}

private func makeWAV(in directory: URL, bytes: Int = 4_000) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("\(UUID().uuidString).wav")
    try Data(repeating: 7, count: bytes).write(to: url)
    return url
}

private func dictation(_ id: String = UUID().uuidString, at time: TimeInterval, text: String = "hello there") -> TrainingDictationRecord {
    var record = TrainingDictationRecord(id: id, capturedAt: time, source: .iosKeyboard, rawText: text)
    record.insertedText = text
    return record
}

@Suite("Training Capture: settings and retention")
struct TrainingCaptureSettingsTests {
    @Test("Defaults are 21 days, 500 approved test cases and a 500 MB phone cap; values clamp to their ranges")
    func defaults() {
        #expect(TrainingCapture.defaultRetentionDays == 21)
        #expect(TrainingCapture.defaultFixtureCap == 500)
        #expect(TrainingCapture.defaultStorageCapBytes == 500 * 1_024 * 1_024)
        #expect(TrainingCapture.retentionDayOptions.contains(21))
        #expect(TrainingCapture.fixtureCapOptions.contains(0) && TrainingCapture.fixtureCapOptions.contains(500))
        #expect(TrainingDeviceInfo(platform: "ios", name: "x").retentionDays == 21)
        #expect(TrainingVaultSettings().retentionDays == 21)
        #expect(TrainingVaultSettings().fixtureCap == 500)
        #expect(TrainingCapture.clampedRetentionDays(0) == 1)
        #expect(TrainingCapture.clampedRetentionDays(365) == 90)
        #expect(TrainingCapture.clampedFixtureCap(-4) == 0)
        #expect(TrainingCapture.clampedFixtureCap(9_999) == 5_000)
        #expect(TrainingCapture.cutoff(now: now, retentionDays: 21) == now.addingTimeInterval(-21 * day))
    }

    @Test("Day folders are UTC dates and only exact YYYY-MM-DD names parse back")
    func dayFolders() {
        #expect(TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: 0)) == "1970-01-01")
        #expect(TrainingCapture.dayFolderName(for: now) == "2025-12-12")
        #expect(TrainingCapture.dayStart(forFolderName: "2025-12-12") == Date(timeIntervalSince1970: 1_765_497_600))
        #expect(TrainingCapture.dayStart(forFolderName: "2025-02-30") == nil)
        #expect(TrainingCapture.dayStart(forFolderName: "audio") == nil)
        #expect(TrainingCapture.dayStart(forFolderName: "2025-1-12") == nil)
        #expect(TrainingCapture.isValidID(UUID().uuidString))
        #expect(!TrainingCapture.isValidID("../etc"))
        #expect(!TrainingCapture.isValidID(""))
    }

    @Test("This package build includes the capture code; distribution builds remove leftovers without following links")
    func buildGating() throws {
        #expect(TrainingCaptureBuild.isCaptureCompiled)
        #expect(TrainingCaptureBuild.appGroupRelativePath == "Library/Application Support/Training")
        let parent = temporaryRoot("TrainingLeftovers")
        defer { try? FileManager.default.removeItem(at: parent) }
        let leftover = parent.appendingPathComponent("Training", isDirectory: true)
        let outside = parent.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover.appendingPathComponent("2025-12-12"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("file"))
        #expect(TrainingCaptureBuild.removeLeftovers(at: leftover))
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(!TrainingCaptureBuild.removeLeftovers(at: leftover))

        try FileManager.default.createSymbolicLink(at: leftover, withDestinationURL: outside)
        #expect(TrainingCaptureBuild.removeLeftovers(at: leftover))
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("file").path))
    }
}

@Suite("Training Capture: store")
struct TrainingStoreTests {
    @Test("Nothing is kept, and no folder is created, until the device is enrolled; pausing stops capture")
    func enrollmentGatesCapture() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TrainingStore(root: root)
        #expect(store.device() == nil)
        #expect(store.appendDictation(dictation(at: now.timeIntervalSince1970), audio: nil) == nil)
        #expect(store.summary(now: now) == TrainingStore.Summary())
        #expect(!FileManager.default.fileExists(atPath: root.path))

        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.enrolled = true }, now: now)
        #expect(store.appendDictation(dictation(at: now.timeIntervalSince1970), audio: nil) != nil)
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.paused = true }, now: now)
        #expect(store.appendDictation(dictation(at: now.timeIntervalSince1970), audio: nil) == nil)
        var typing = TrainingTypingRecord(capturedAt: now.timeIntervalSince1970, kind: "decision")
        typing.typed = "word"
        #expect(!store.appendTyping([typing]))
        #expect(store.summary(now: now).dictations == 1)
    }

    @Test("Personal builds enroll a new device by default; turning it off, pausing or Delete Everything is never overridden")
    func enrollByDefault() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TrainingStore(root: root)
        func initial() -> TrainingDeviceInfo { TrainingDeviceInfo(platform: "ios", name: "iPhone", retentionDays: 14) }
        let device = try #require(store.enrollByDefault(initial(), now: now))
        #expect(device.isCapturing && device.includeTyping && device.retentionDays == 14)
        #expect(device.consentedAt == now.timeIntervalSince1970)
        #expect(store.appendDictation(dictation(at: now.timeIntervalSince1970), audio: nil) != nil)
        #expect(store.enrollByDefault(initial(), now: now.addingTimeInterval(60)) == device)

        // Turned off: it stays off, and nothing is kept.
        store.updateDevice(creating: initial(), { $0.enrolled = false }, now: now)
        #expect(store.enrollByDefault(initial(), now: now)?.enrolled == false)
        #expect(store.appendDictation(dictation(at: now.timeIntervalSince1970), audio: nil) == nil)
        // Paused: it stays paused, through Delete Everything too.
        store.updateDevice(creating: initial(), { $0.enrolled = true; $0.paused = true }, now: now)
        #expect(store.deleteEverything(now: now))
        let after = try #require(store.enrollByDefault(initial(), now: now))
        #expect(after.enrolled && after.paused && !after.isCapturing && after.generation == 2)
        // An unreadable device.json is never replaced by a default.
        let file = root.appendingPathComponent(TrainingStore.deviceFileName)
        try Data("{".utf8).write(to: file)
        #expect(store.enrollByDefault(initial(), now: now) == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "{")
    }

    @Test("A kept dictation's WAV is moved (not copied) into its UTC day folder and stamped with the generation")
    func adoptsAudio() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = try makeWAV(in: root.deletingLastPathComponent().appendingPathComponent("capture-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: wav.deletingLastPathComponent()) }
        let kept = try #require(store.appendDictation(dictation("A1", at: now.timeIntervalSince1970), audio: wav))
        #expect(kept.generation == 1)
        #expect(kept.audioFile == "audio/A1.wav")
        #expect(!FileManager.default.fileExists(atPath: wav.path))
        let dayFolder = root.appendingPathComponent("2025-12-12")
        #expect(FileManager.default.fileExists(atPath: dayFolder.appendingPathComponent("audio/A1.wav").path))
        let line = try String(contentsOf: dayFolder.appendingPathComponent("dictations.jsonl"), encoding: .utf8)
        #expect(line.hasSuffix("\n"))
        #expect(line.contains(#""schema":"afterword.training.dictation""#))
        #expect(line.contains(#""source":"ios-keyboard""#))

        let summary = store.summary(now: now)
        #expect(summary.dictations == 1)
        #expect(summary.audioFiles == 1)
        #expect(summary.lastDictationID == "A1")
        #expect(summary.nextExpiry == now.addingTimeInterval(21 * day))
    }

    @Test("Outcomes land in the dictation's capture-day folder, only while that dictation is kept")
    func outcomes() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let captured = now.addingTimeInterval(-2 * day).timeIntervalSince1970
        store.appendDictation(dictation("B1", at: captured), audio: nil)
        var outcome = TrainingOutcomeRecord(id: "B1", capturedAt: captured, observedAt: now.timeIntervalSince1970, outcome: .edited)
        outcome.finalText = "hello their"
        #expect(store.appendOutcome(outcome, now: now))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("2025-12-10/outcomes.jsonl").path))
        #expect(!store.appendOutcome(TrainingOutcomeRecord(id: "missing", capturedAt: captured, observedAt: 0, outcome: .unchanged), now: now))
        store.forget(id: "B1", now: now)
        #expect(!store.appendOutcome(outcome, now: now))
        #expect(store.summary(now: now).outcomes == 0)
    }

    @Test("Forget removes the line, its outcomes and audio, and leaves a content-free tombstone")
    func forget() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = try makeWAV(in: root.appendingPathComponent("incoming"))
        store.appendDictation(dictation("C1", at: now.timeIntervalSince1970 - 60, text: "first"), audio: wav)
        store.appendDictation(dictation("C2", at: now.timeIntervalSince1970, text: "second secret"), audio: nil)
        #expect(store.appendOutcome(TrainingOutcomeRecord(id: "C2", capturedAt: now.timeIntervalSince1970, observedAt: 1, outcome: .unchanged), now: now))
        #expect(store.forgetLastDictation(now: now) == "C2")
        #expect(store.forget(id: "C1", now: now))
        #expect(!store.forget(id: "C1", now: now))
        let summary = store.summary(now: now)
        #expect(summary.dictations == 0 && summary.outcomes == 0 && summary.audioFiles == 0)
        let tombstones = try String(contentsOf: root.appendingPathComponent("tombstones.jsonl"), encoding: .utf8)
        #expect(tombstones.contains(#""id":"C2""#))
        #expect(!tombstones.contains("secret"))
    }

    @Test("Delete Everything removes every day, bumps the generation and writes an all tombstone, keeping enrollment")
    func deleteEverything() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        store.appendDictation(dictation(at: now.timeIntervalSince1970), audio: nil)
        store.deleteEverything(now: now)
        let device = try #require(store.device())
        #expect(device.generation == 2)
        #expect(device.enrolled)
        #expect(store.summary(now: now).dictations == 0)
        let tombstones = try String(contentsOf: root.appendingPathComponent("tombstones.jsonl"), encoding: .utf8)
        #expect(tombstones.contains(#""all":true"#) && tombstones.contains(#""generation":1"#))
        #expect(store.appendDictation(dictation(at: now.timeIntervalSince1970), audio: nil) == nil)  // captured before it
        #expect(store.appendDictation(dictation(at: now.timeIntervalSince1970 + 1), audio: nil)?.generation == 2)
    }

    @Test("Sweep deletes whole expired days and expired lines of a straddling day (default 21 days)")
    func sweepExpires() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = now.addingTimeInterval(-30 * day).timeIntervalSince1970
        let straddleExpired = now.addingTimeInterval(-21 * day - 60).timeIntervalSince1970
        let straddleKept = now.addingTimeInterval(-21 * day + 60).timeIntervalSince1970
        let wav = try makeWAV(in: root.appendingPathComponent("incoming"))
        store.appendDictation(dictation("OLD", at: old), audio: nil)
        store.appendDictation(dictation("EXP", at: straddleExpired), audio: wav)
        store.appendDictation(dictation("KEEP", at: straddleKept), audio: nil)
        var typing = TrainingTypingRecord(capturedAt: straddleExpired, kind: "decision")
        typing.typed = "teh"
        store.appendTyping([typing])
        // Already past the window: its outcome is refused.
        #expect(!store.appendOutcome(TrainingOutcomeRecord(id: "EXP", capturedAt: straddleExpired, observedAt: 0, outcome: .unchanged), now: now))

        let result = store.sweep(now: now)
        #expect(result.removedDays == 1)
        #expect(result.removedLines == 2)
        let summary = store.summary(now: now)
        #expect(summary.dictations == 1 && summary.lastDictationID == "KEEP")
        #expect(summary.audioFiles == 0 && summary.typing == 0 && summary.outcomes == 0)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: old))).path))
    }

    @Test("A shorter configured window, or a shorter Studio window from the receipt, expires sooner")
    func configurableRetention() throws {
        let (store, root) = enrolledStore(retentionDays: 7)
        defer { try? FileManager.default.removeItem(at: root) }
        store.appendDictation(dictation("D8", at: now.addingTimeInterval(-8 * day).timeIntervalSince1970), audio: nil)
        store.appendDictation(dictation("D5", at: now.addingTimeInterval(-5 * day).timeIntervalSince1970), audio: nil)
        store.sweep(now: now)
        #expect(store.summary(now: now).dictations == 1)

        let device = try #require(store.device())
        store.updateDevice(creating: device, { $0.retentionDays = 30 }, now: now)
        let receipt = TrainingCollectionReceipt(collectedAt: now.timeIntervalSince1970, deviceID: device.deviceID,
                                                generation: device.generation, audioIDs: [], studioRetentionDays: 3)
        try TrainingStore.encoder.encode(receipt).write(to: root.appendingPathComponent("collected.json"))
        store.sweep(now: now)
        #expect(store.summary(now: now).dictations == 0)
    }

    @Test("Collected audio is reclaimed early, only for the same device and generation; purgeBefore deletes older records")
    func receipt() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let incoming = root.appendingPathComponent("incoming")
        store.appendDictation(dictation("E1", at: now.timeIntervalSince1970 - 3_600), audio: try makeWAV(in: incoming))
        store.appendDictation(dictation("E2", at: now.timeIntervalSince1970 - 60), audio: try makeWAV(in: incoming))
        let device = try #require(store.device())
        let url = root.appendingPathComponent("collected.json")

        let otherDevice = TrainingCollectionReceipt(collectedAt: 1, deviceID: "other", generation: device.generation, audioIDs: ["E1"])
        try TrainingStore.encoder.encode(otherDevice).write(to: url)
        #expect(store.sweep(now: now).collectedAudio == 0)

        let stale = TrainingCollectionReceipt(collectedAt: 1, deviceID: device.deviceID, generation: device.generation - 1, audioIDs: ["E1"])
        try TrainingStore.encoder.encode(stale).write(to: url)
        #expect(store.sweep(now: now).collectedAudio == 0)

        let good = TrainingCollectionReceipt(collectedAt: now.timeIntervalSince1970, deviceID: device.deviceID, generation: device.generation, audioIDs: ["E1"])
        try TrainingStore.encoder.encode(good).write(to: url)
        #expect(store.sweep(now: now).collectedAudio == 1)
        #expect(store.summary(now: now).audioFiles == 1)
        #expect(store.summary(now: now).dictations == 2)
        #expect(store.summary(now: now).lastCollectedAt == now)

        var purge = good
        purge.purgeBefore = now.timeIntervalSince1970 - 600
        try TrainingStore.encoder.encode(purge).write(to: url)
        store.sweep(now: now)
        #expect(store.summary(now: now).dictations == 1)
        #expect(store.summary(now: now).lastDictationID == "E2")
    }

    @Test("Past the storage cap, the oldest audio goes first, then the oldest days")
    func storageCap() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let incoming = root.appendingPathComponent("incoming")
        store.appendDictation(dictation("F1", at: now.addingTimeInterval(-2 * day).timeIntervalSince1970), audio: try makeWAV(in: incoming, bytes: 50_000))
        store.appendDictation(dictation("F2", at: now.timeIntervalSince1970), audio: try makeWAV(in: incoming, bytes: 50_000))
        try? FileManager.default.removeItem(at: incoming)
        store.sweep(now: now, storageCapBytes: 60_000)
        let summary = store.summary(now: now)
        #expect(summary.audioFiles == 1)
        #expect(summary.dictations == 2)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("2025-12-12/audio/F2.wav").path))
        store.sweep(now: now, storageCapBytes: 100)
        #expect(store.summary(now: now).dictations == 0)
    }

    @Test("After Delete Everything, nothing captured before it is kept, even when written later (a buffered batch)")
    func deleteEverythingFencesLateWrites() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let before = now.timeIntervalSince1970 - 60
        #expect(store.deleteEverything(now: now))
        #expect(store.appendDictation(dictation("H1", at: before), audio: nil) == nil)
        store.appendTyping([TrainingTypingRecord(capturedAt: before, kind: "decision")])
        #expect(store.summary(now: now).typing == 0)
        #expect(store.appendDictation(dictation("H2", at: now.timeIntervalSince1970 + 1), audio: nil) != nil)
        store.appendTyping([TrainingTypingRecord(capturedAt: now.timeIntervalSince1970 + 1, kind: "decision")])
        #expect(store.summary(now: now).typing == 1)
    }

    @Test("Outcomes are written only while capturing (not paused) and before the dictation expires")
    func outcomesRespectPauseAndExpiry() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let captured = now.addingTimeInterval(-2 * day).timeIntervalSince1970
        store.appendDictation(dictation("O1", at: captured), audio: nil)
        let outcome = TrainingOutcomeRecord(id: "O1", capturedAt: captured, observedAt: now.timeIntervalSince1970, outcome: .unchanged)
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.paused = true }, now: now)
        #expect(!store.appendOutcome(outcome, now: now))
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.paused = false }, now: now)
        #expect(!store.appendOutcome(outcome, now: now.addingTimeInterval(20 * day)))
        #expect(store.appendOutcome(outcome, now: now))
    }

    @Test("Sweep finishes a Delete Everything cut short and removes audio with no dictation")
    func sweepReconciles() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let incoming = root.appendingPathComponent("incoming")
        store.appendDictation(dictation("R1", at: now.timeIntervalSince1970 - 60), audio: try makeWAV(in: incoming))
        store.appendTyping([TrainingTypingRecord(capturedAt: now.timeIntervalSince1970 - 60, kind: "decision")])
        // The tombstone and new generation were written; the process died before the days went.
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.generation += 1 }, now: now)
        let orphan = root.appendingPathComponent("2025-12-12/audio/\(UUID().uuidString).wav")
        try Data(repeating: 1, count: 100).write(to: orphan)
        let result = store.sweep(now: now)
        #expect(result.removedAudio >= 1)
        let summary = store.summary(now: now)
        #expect(summary.dictations == 0 && summary.typing == 0 && summary.audioFiles == 0)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }

    @Test("A torn last line is skipped on read and ended before the next append")
    func tornLines() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        store.appendDictation(dictation("G1", at: now.timeIntervalSince1970), audio: nil)
        let url = root.appendingPathComponent("2025-12-12/dictations.jsonl")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"schema":"afterword.training.dictation","id":"TORN"#.utf8))
        try handle.close()
        #expect(store.summary(now: now).dictations == 1)
        store.appendDictation(dictation("G2", at: now.timeIntervalSince1970 + 1), audio: nil)
        let records: [TrainingDictationRecord] = store.readLines(url)
        #expect(records.map(\.id) == ["G1", "G2"])
    }
}

@Suite("Training Capture: keystrokes (DEC-22)")
struct TrainingKeystrokeStoreTests {
    private func stretch(_ id: String = UUID().uuidString, at time: TimeInterval, text: String = "hello wrold") -> TrainingKeystrokeRecord {
        var record = TrainingKeystrokeRecord(
            id: id, capturedAt: time, endedAt: time + 3, session: "S", segment: 0, endedBy: "return",
            events: [
                .object(["kind": .string("touch"), "phase": .string("began"), "x": .number(12.5), "y": .number(30.25), "dt": .number(0)]),
                .object(["kind": .string("edit"), "op": .string("insert"), "inserted": .string("h"), "dt": .number(80)]),
            ]
        )
        record.start = TrainingFieldText(before: "", after: "")
        record.end = TrainingFieldText(before: text, after: "")
        return record
    }

    @Test("Stretches of keystrokes are kept with every event and the field's text, round-trip, and count in the summary")
    func keepsAndReads() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = stretch("K1", at: now.timeIntervalSince1970 - 60, text: "my password is hunter2")
        #expect(store.appendKeystrokes([record]))
        let live = store.liveKeystrokes(now: now)
        #expect(live.count == 1)
        #expect(live.first?.end?.before == "my password is hunter2")
        #expect(live.first?.events.first?["x"]?.number == 12.5)
        #expect(live.first?.generation == 1)
        #expect(store.summary(now: now).keystrokes == 1)
    }

    @Test("Keystrokes follow typing's switch, pause, expiry, Delete Everything and the hub snapshot")
    func followsTheRules() throws {
        let (store, root) = enrolledStore(retentionDays: 7)
        defer { try? FileManager.default.removeItem(at: root) }
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.includeTyping = false }, now: now)
        #expect(!store.appendKeystrokes([stretch(at: now.timeIntervalSince1970)]))
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.includeTyping = true }, now: now)
        #expect(store.appendKeystrokes([stretch("OLD", at: now.timeIntervalSince1970 - 8 * day), stretch("NEW", at: now.timeIntervalSince1970 - day)]))
        store.sweep(now: now)
        #expect(store.liveKeystrokes(now: now).map(\.id) == ["NEW"])
        // Kept byte for byte through a sweep that rewrote the day's file.
        let snapshot = root.appendingPathComponent("snapshot")
        #expect(store.exportSnapshot(to: snapshot))
        let day = TrainingCapture.dayFolderName(for: now.addingTimeInterval(-day))
        #expect(FileManager.default.fileExists(atPath: snapshot.appendingPathComponent("\(day)/\(TrainingStore.keystrokesFileName)").path))
        let before = now.timeIntervalSince1970 - 30
        #expect(store.deleteEverything(now: now))
        #expect(store.summary(now: now).keystrokes == 0)
        store.appendKeystrokes([stretch(at: before)])
        #expect(store.summary(now: now).keystrokes == 0)
        store.appendKeystrokes([stretch(at: now.timeIntervalSince1970 + 1)])
        #expect(store.liveKeystrokes(now: now.addingTimeInterval(2)).first?.generation == 2)
    }

    @Test("Any JSON value round-trips, and Swift values convert without turning numbers into bools")
    func jsonValues() throws {
        let value = TrainingJSONValue(any: ["n": 1, "b": true, "d": 2.5, "s": "x", "a": [1, "y"], "z": NSNull()] as [String: Any])
        #expect(value["n"] == .number(1))
        #expect(value["b"] == .bool(true))
        #expect(value["a"] == .array([.number(1), .string("y")]))
        #expect(value["z"] == .null)
        let data = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(TrainingJSONValue.self, from: data) == value)
        let parsed = try JSONSerialization.jsonObject(with: Data(#"{"zero":0,"one":1,"yes":true}"#.utf8))
        let fromJSON = TrainingJSONValue(any: parsed)
        #expect(fromJSON["zero"] == .number(0) && fromJSON["one"] == .number(1) && fromJSON["yes"] == .bool(true))
    }

    @Test("A sweep with nothing to expire leaves the keystrokes file as it was; a torn line goes")
    func sweepStreams() throws {
        let (store, root) = enrolledStore()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(store.appendKeystrokes([stretch("A", at: now.timeIntervalSince1970 - 60), stretch("B", at: now.timeIntervalSince1970 - 30)]))
        let file = root.appendingPathComponent("\(TrainingCapture.dayFolderName(for: now))/\(TrainingStore.keystrokesFileName)")
        let before = try Data(contentsOf: file)
        store.sweep(now: now)
        #expect(try Data(contentsOf: file) == before)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"schema":"afterword.training.keystrokes","capturedAt":"#.utf8))
        try handle.close()
        store.sweep(now: now)
        #expect(try Data(contentsOf: file) == before)
        #expect(store.liveKeystrokes(now: now).map(\.id) == ["A", "B"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).filter { $0.hasSuffix(".sweep") }
        #expect(leftovers.isEmpty)
    }
}

@Suite("Training Capture: Mac vault")
struct TrainingVaultTests {
    @Test("Approved test cases keep the newest under the cap (default 500; 0 keeps none) and are deletable")
    func fixtureCap() throws {
        let root = temporaryRoot("TrainingVault")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = TrainingVault(root: root)
        #expect(vault.settings().fixtureCap == 500)
        for index in 0..<505 {
            vault.addFixture(TrainingFixture(id: "f\(index)", approvedAt: Double(index), source: "ios-keyboard", rawText: "r", expectedText: "e"))
        }
        #expect(vault.fixtures().count == 500)
        #expect(vault.fixtures().first?.id == "f504")
        #expect(!vault.fixtures().contains { $0.id == "f4" })
        vault.removeFixture(id: "f504")
        #expect(vault.fixtures().first?.id == "f503")
        vault.updateSettings { $0.fixtureCap = 100 }
        #expect(vault.fixtures().count == 100)
        vault.updateSettings { $0.fixtureCap = 0 }
        #expect(vault.fixtures().isEmpty)
        #expect(!vault.addFixture(TrainingFixture(approvedAt: 1, source: "mac-ptt", rawText: "r", expectedText: "e")))
    }

    @Test("Vault sweep expires every device under the shorter window; Delete Everything purges and refuses older captures")
    func vaultSweepAndDelete() throws {
        let root = temporaryRoot("TrainingVault")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = TrainingVault(root: root)
        vault.updateSettings { $0.retentionDays = 14 }
        let local = vault.localStore()
        local.updateDevice(creating: TrainingDeviceInfo(platform: "macos", name: "Mac"), { $0.enrolled = true; $0.retentionDays = 30 }, now: now)
        local.appendDictation(dictation("M20", at: now.addingTimeInterval(-20 * day).timeIntervalSince1970), audio: nil)
        local.appendDictation(dictation("M1", at: now.addingTimeInterval(-1 * day).timeIntervalSince1970), audio: nil)
        vault.sweep(now: now)
        #expect(local.summary(now: now).dictations == 1)
        #expect(vault.deviceSummaries(now: now).first?.isLocal == true)

        vault.deleteEverything(now: now)
        #expect(vault.settings().purgeBefore == now.timeIntervalSince1970)
        #expect(local.summary(now: now).dictations == 0)
        let device = try #require(local.device())
        #expect(device.enrolled && device.generation == 2)
        #expect(vault.settings().localDeviceID == device.deviceID || vault.settings().localDeviceID != nil)

        // The Mac's own capture, paused, is deleted in place: its device.json is never removed, so
        // the pause survives Delete Everything and the next launch's default.
        local.updateDevice(creating: TrainingDeviceInfo(platform: "macos", name: "Mac"), { $0.paused = true }, now: now)
        let phone = vault.store(deviceID: UUID().uuidString)
        phone.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.enrolled = true }, now: now)
        vault.deleteEverything(now: now.addingTimeInterval(60))
        #expect(!FileManager.default.fileExists(atPath: phone.root.path))
        let paused = try #require(local.enrollByDefault(TrainingDeviceInfo(platform: "macos", name: "Mac"), now: now))
        #expect(paused.enrolled && paused.paused && paused.generation == 3)
        #expect(local.summary(now: now).dictations == 0)
    }

    @Test("A phone's folder in the vault keeps its audio although it holds the Studio's own receipt")
    func vaultKeepsCollectedAudio() throws {
        let root = temporaryRoot("TrainingVault")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = TrainingVault(root: root)
        let phone = vault.store(deviceID: UUID().uuidString)
        phone.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.enrolled = true }, now: now)
        phone.appendDictation(dictation("P1", at: now.timeIntervalSince1970 - 60), audio: try makeWAV(in: root.appendingPathComponent("incoming")))
        let device = try #require(phone.device())
        let receipt = TrainingCollectionReceipt(collectedAt: now.timeIntervalSince1970, deviceID: device.deviceID, generation: device.generation, audioIDs: ["P1"])
        try TrainingStore.encoder.encode(receipt).write(to: phone.root.appendingPathComponent(TrainingStore.receiptFileName))
        vault.sweep(now: now)
        #expect(phone.summary(now: now).audioFiles == 1)
        #expect(phone.sweep(now: now).collectedAudio == 1)  // the phone's own sweep does reclaim it
    }

    @Test("Delete Everything also removes a pull's leftover copy")
    func deleteEverythingRemovesStaging() throws {
        let root = temporaryRoot("TrainingVault")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = TrainingVault(root: root)
        let staging = root.appendingPathComponent(".staging/tmp1/Training", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: staging.appendingPathComponent("a.wav"))
        vault.deleteEverything(now: now)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".staging").path))
        #expect(vault.settings().purgeBefore == now.timeIntervalSince1970)
    }

    @Test("Pull log lines from the pull tool decode, and unknown fields are ignored")
    func pulls() throws {
        let root = temporaryRoot("TrainingVault")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lines = """
        {"at": 10.5, "ok": true, "deviceID": "D", "transport": "localNetwork", "counts": {"dictation": 2}}
        {"at": 11, "ok": false, "device": "iPhone", "error": "locked"}

        """
        try Data(lines.utf8).write(to: root.appendingPathComponent("pulls.jsonl"))
        let pulls = TrainingVault(root: root).pulls()
        #expect(pulls.count == 2)
        #expect(pulls[0].ok && pulls[0].deviceID == "D")
        #expect(pulls[1].error == "locked")
    }
}

@Suite("Training Capture: handing a Mac's dictations to the hub")
struct TrainingHandoffTests {
    /// A Mac's vault whose own folder is named for its device id, as `MacTrainingCapture` makes it.
    private func macVault() -> (TrainingVault, TrainingStore, URL) {
        let root = temporaryRoot("TrainingHandoff")
        let vault = TrainingVault(root: root)
        let local = vault.localStore()
        local.updateDevice(
            creating: TrainingDeviceInfo(deviceID: local.root.lastPathComponent, platform: "macos", name: "Mac Studio"),
            { $0.enrolled = true },
            now: now
        )
        return (vault, local, root)
    }

    private func macDictation(_ id: String, at time: TimeInterval) -> TrainingDictationRecord {
        TrainingDictationRecord(id: id, capturedAt: time, source: .macPushToTalk, rawText: "hand off \(id)")
    }

    @Test("The snapshot holds the records, tombstones and audio the hub collects, never derived files, the receipt or the lock")
    func snapshot() throws {
        let (_, local, root) = macVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let at = now.timeIntervalSince1970 - 60
        local.appendDictation(macDictation("A1", at: at), audio: try makeWAV(in: root.appendingPathComponent("incoming")))
        local.appendDictation(macDictation("A2", at: at), audio: nil)
        local.forget(id: "A2", now: now)
        let device = try #require(local.device())
        #expect(local.writeDerived(["x": 1], id: "A1", capturedAt: at, generation: device.generation, suffix: "asr.json", now: now))
        #expect(local.saveReceipt(TrainingCollectionReceipt(collectedAt: at, deviceID: device.deviceID, generation: 1, audioIDs: [])))

        let snapshot = root.appendingPathComponent("out/Training", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(local.exportSnapshot(to: snapshot))
        let day = TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: at))
        let files = try #require(FileManager.default.subpaths(atPath: snapshot.path)).sorted()
        #expect(files == [
            day, "\(day)/audio", "\(day)/audio/A1.wav", "\(day)/dictations.jsonl",
            TrainingStore.deviceFileName, TrainingStore.tombstonesFileName,
        ].sorted())
        #expect(!local.exportSnapshot(to: snapshot))  // never over an existing folder
    }

    @Test("A Mac deletes its audio only once the hub's receipt lists it (same device and generation, not its own vault)")
    func receiptGatesAudioDeletion() throws {
        let (vault, local, root) = macVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let at = now.timeIntervalSince1970 - 60
        for id in ["A1", "A2"] {
            local.appendDictation(macDictation(id, at: at), audio: try makeWAV(in: root.appendingPathComponent("incoming")))
        }
        let device = try #require(local.device())
        vault.sweep(now: now)
        #expect(local.summary(now: now).audioFiles == 2)  // no receipt yet: everything stays

        // Another device's receipt is refused outright.
        #expect(!local.saveReceipt(TrainingCollectionReceipt(collectedAt: now.timeIntervalSince1970, deviceID: UUID().uuidString, generation: 1, audioIDs: ["A1", "A2"])))
        // A receipt naming this vault itself as the collector never deletes audio.
        #expect(local.saveReceipt(TrainingCollectionReceipt(
            collectedAt: now.timeIntervalSince1970, deviceID: device.deviceID, generation: device.generation,
            audioIDs: ["A1", "A2"], collectorID: device.deviceID, collectorName: "Mac Studio"
        )))
        vault.sweep(now: now)
        #expect(local.summary(now: now).audioFiles == 2)
        // A receipt from an older generation (a Delete Everything since) deletes nothing either.
        #expect(local.saveReceipt(TrainingCollectionReceipt(
            collectedAt: now.timeIntervalSince1970, deviceID: device.deviceID, generation: device.generation - 1,
            audioIDs: ["A1"], collectorID: UUID().uuidString, collectorName: "M5 Hub"
        )))
        vault.sweep(now: now)
        #expect(local.summary(now: now).audioFiles == 2)
        // The hub's receipt for A1: A1's audio goes, A2's stays, and both texts stay until they expire.
        #expect(local.saveReceipt(TrainingCollectionReceipt(
            collectedAt: now.timeIntervalSince1970, deviceID: device.deviceID.lowercased(), generation: device.generation,
            audioIDs: ["A1"], studioRetentionDays: 7, collectorID: UUID().uuidString, collectorName: "M5 Hub"
        )))
        vault.sweep(now: now)
        let summary = local.summary(now: now)
        #expect(summary.audioFiles == 1 && summary.dictations == 2)
        #expect(local.receipt()?.collectorName == "M5 Hub")
        #expect(local.retentionDays(override: vault.settings().retentionDays) == 7)  // the hub's shorter window applies here
    }

    @Test("A hub's purge in the receipt deletes everything captured before it on the Mac")
    func receiptPurge() throws {
        let (vault, local, root) = macVault()
        defer { try? FileManager.default.removeItem(at: root) }
        local.appendDictation(macDictation("OLD", at: now.timeIntervalSince1970 - 3_600), audio: nil)
        local.appendDictation(macDictation("NEW", at: now.timeIntervalSince1970 - 60), audio: nil)
        let device = try #require(local.device())
        #expect(local.saveReceipt(TrainingCollectionReceipt(
            collectedAt: now.timeIntervalSince1970, deviceID: device.deviceID, generation: device.generation,
            audioIDs: [], purgeBefore: now.timeIntervalSince1970 - 600, collectorID: UUID().uuidString
        )))
        vault.sweep(now: now)
        #expect(local.liveDictations(now: now).map(\.record.id) == ["NEW"])
    }

    @Test("An older build's Mac folder is renamed to its device id, once, and only when that name is free")
    func alignsLocalFolder() throws {
        let root = temporaryRoot("TrainingHandoff")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = TrainingVault(root: root)
        let local = vault.localStore()
        let folderID = local.root.lastPathComponent
        local.updateDevice(creating: TrainingDeviceInfo(platform: "macos", name: "Mac"), { $0.enrolled = true }, now: now)
        local.appendDictation(macDictation("K1", at: now.timeIntervalSince1970 - 60), audio: nil)
        let deviceID = try #require(local.device()?.deviceID)
        #expect(deviceID != folderID)

        // Never waits for a pull holding the vault's lock (the app aligns on the main thread).
        let held = open(root.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
        #expect(flock(held, LOCK_EX) == 0)
        #expect(!vault.alignLocalStore())
        #expect(vault.settings().localDeviceID == folderID)
        flock(held, LOCK_UN)
        close(held)

        #expect(vault.alignLocalStore())
        #expect(vault.settings().localDeviceID == deviceID)
        #expect(vault.deviceIDs() == [deviceID])
        #expect(vault.localStore().summary(now: now).dictations == 1)
        #expect(!vault.alignLocalStore())  // already aligned
    }

    @Test("Sweep empties a pull's leftover copy and handoffs cut short over an hour ago, never one under way")
    func sweepCleansLandingFolders() throws {
        let (vault, _, root) = macVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appendingPathComponent(".staging/tmp1", isDirectory: true)
        let stale = root.appendingPathComponent(".handoff/old", isDirectory: true)
        let fresh = root.appendingPathComponent(".handoff/new", isDirectory: true)
        for folder in [staging, stale, fresh] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: folder.appendingPathComponent("a.wav"))
        }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 3_600)], ofItemAtPath: stale.path)
        vault.sweep()
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        vault.deleteEverything()
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".handoff").path))

        // A `.staging` that is a symlink is never followed.
        let outside = temporaryRoot("TrainingOutside")
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".staging"), withDestinationURL: outside)
        vault.sweep()
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("file").path))
    }

    @Test("Delete Everything that can't write its tombstone still deletes, and keeps the owner's setting")
    func deleteEverythingFallbackKeepsSetting() throws {
        let (vault, local, root) = macVault()
        defer { try? FileManager.default.removeItem(at: root) }
        local.updateDevice(creating: TrainingDeviceInfo(platform: "macos", name: "Mac"), { $0.paused = true }, now: now)
        let tombstones = local.root.appendingPathComponent("tombstones.jsonl")
        try? FileManager.default.removeItem(at: tombstones)
        try FileManager.default.createDirectory(at: tombstones, withIntermediateDirectories: true)
        let day = local.root.appendingPathComponent("2026-12-12/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        vault.deleteEverything()
        let left = try FileManager.default.contentsOfDirectory(atPath: local.root.path).filter { $0 != ".lock" }
        #expect(left == ["device.json"])
        #expect(local.device()?.paused == true)
    }

    @Test("Disconnecting drops the hub's receipt, so its window stops applying")
    func removeReceipt() throws {
        let (_, local, root) = macVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let deviceID = try #require(local.device()?.deviceID)
        #expect(local.saveReceipt(TrainingCollectionReceipt(collectedAt: now.timeIntervalSince1970, deviceID: deviceID, generation: 0,
                                                            audioIDs: [], studioRetentionDays: 7)))
        #expect(local.receipt() != nil)
        #expect(local.removeReceipt())
        #expect(local.receipt() == nil)
        #expect(local.removeReceipt())  // nothing left is fine
    }

    @Test("Receipts decode with or without the collector, and the hub setting round-trips")
    func formats() throws {
        let old = #"{"schema":"afterword.training.receipt","v":1,"collectedAt":5,"deviceID":"D","generation":1,"audioIDs":["A"]}"#
        let decoded = try JSONDecoder().decode(TrainingCollectionReceipt.self, from: Data(old.utf8))
        #expect(decoded.collectorID == nil && decoded.collectorName == nil)
        let new = #"{"schema":"afterword.training.receipt","v":1,"collectedAt":5,"deviceID":"D","generation":1,"audioIDs":[],"collectorID":"H","collectorName":"M5 Hub","purgeBefore":null,"studioRetentionDays":21}"#
        #expect(try JSONDecoder().decode(TrainingCollectionReceipt.self, from: Data(new.utf8)).collectorName == "M5 Hub")

        let root = temporaryRoot("TrainingHandoff")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = TrainingVault(root: root)
        #expect(vault.settings().hubHost == nil)
        vault.updateSettings { $0.hubHost = "m5max" }
        #expect(TrainingVault(root: root).settings().hubHost == "m5max")
        let legacy = #"{"schema":"afterword.training.vault-settings","v":1,"retentionDays":14,"fixtureCap":500,"updatedAt":1}"#
        try Data(legacy.utf8).write(to: root.appendingPathComponent(TrainingVault.settingsFileName))
        #expect(vault.settings().retentionDays == 14 && vault.settings().hubHost == nil)
    }

    @Test("Reports list every device and flag one the hub hasn't collected for two days")
    func reportDevices() {
        let generated = now.timeIntervalSince1970
        let report = TrainingReportBuilder.build(
            kind: "daily", now: now, period: (generated - day)...generated,
            dictations: [], typing: [], candidates: [], trend: [], expiry: { _ in nil }, notes: [],
            devices: [
                TrainingReportDevice(deviceID: "H", name: "M5 Hub", platform: "macos", isLocal: true, lastCollectedAt: nil),
                TrainingReportDevice(deviceID: "S", name: "Mac Studio", platform: "macos", isLocal: false, lastCollectedAt: generated - 3_600),
                TrainingReportDevice(deviceID: "A", name: "MacBook Air", platform: "macos", isLocal: false, lastCollectedAt: generated - 3 * day),
                TrainingReportDevice(deviceID: "P", name: "iPhone", platform: "ios", isLocal: false, lastCollectedAt: nil),
            ]
        )
        let markdown = TrainingReportBuilder.markdown(report)
        #expect(markdown.contains("## Devices"))
        #expect(markdown.contains("- M5 Hub (macos): this hub's own dictations"))
        #expect(markdown.contains("- Mac Studio (macos): last collected") && !markdown.contains("Mac Studio (macos): last collected 2025-12-12 16:20 (**"))
        #expect(markdown.contains("(**not collected for 72 hours**)"))
        #expect(markdown.contains("- iPhone (ios): **never collected**"))
        #expect(report.devices?.count == 4)
        let empty = TrainingReportBuilder.build(
            kind: "daily", now: now, period: (generated - day)...generated,
            dictations: [], typing: [], candidates: [], trend: [], expiry: { _ in nil }, notes: []
        )
        #expect(empty.devices == nil && !TrainingReportBuilder.markdown(empty).contains("## Devices"))
    }
}
