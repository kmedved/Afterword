import Compression
#if os(macOS)
import Darwin
#endif
import Foundation
import Synchronization
import Testing
@testable import AfterwordCore

private let now = Date(timeIntervalSince1970: 1_765_560_000) // 2025-12-12T17:20:00Z

private func phoneStore(at root: URL) -> TrainingStore {
    let store = TrainingStore(root: root)
    store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone"), { $0.enrolled = true }, now: now)
    return store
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
    private let folder = TemporaryFolder()
    private var root: URL { folder.url.appendingPathComponent("Training", isDirectory: true) }

    @Test("An upload sends only days changed since the last accepted snapshot, and every day still holding audio")
    func incrementalSnapshot() throws {
        let store = phoneStore(at: root)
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
        #expect(store.exportSnapshot(to: incremental, changedSince: cutoff.timeIntervalSince1970))
        #expect(files(in: incremental).contains("\(recentDay)/audio"))
        #expect(!files(in: incremental).contains(oldDay))
        #expect(files(in: incremental).contains(TrainingStore.deviceFileName))

        let full = root.deletingLastPathComponent().appendingPathComponent("snap-\(UUID().uuidString)")
        #expect(store.exportSnapshot(to: full))
        #expect(files(in: full).contains("\(oldDay)/dictations.jsonl"))
    }

    @Test("A Warm Session clip waits staged, then is kept with what the keyboard knows, or dropped")
    func warmStaging() throws {
        let store = phoneStore(at: root)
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

        // The text couldn't be given to the keyboard: nothing is staged and the clip stays the caller's.
        let refused = try wav(in: root)
        #expect(!store.stageWarmDictation(record(at: now.timeIntervalSince1970, source: .iosWarmSession), audio: refused, jobID: job, once: { false }))
        #expect(FileManager.default.fileExists(atPath: refused.path))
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

    @Test("A keyboard that has the text before its clip is staged waits for the clip")
    func warmStagingRace() async throws {
        let store = phoneStore(at: root)
        let job = UUID().uuidString
        let clip = try wav(in: root)
        let (texts, published) = AsyncStream.makeStream(of: Void.self)
        let keyboard = Task.detached { [root] in
            for await _ in texts { break }
            return TrainingStore(root: root).keepStagedWarm(jobID: job) { $0.insertedText = "Sent." }
        }
        #expect(store.stageWarmDictation(record(at: now.timeIntervalSince1970, source: .iosWarmSession), audio: clip, jobID: job, once: {
            published.yield()
            Thread.sleep(forTimeInterval: 0.3)
            return true
        }))
        #expect(await keyboard.value?.insertedText == "Sent.")
    }

    @Test("The hub's endpoint is used only when it names this very device, over HTTPS")
    func endpointBinding() throws {
        let store = phoneStore(at: root)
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
        let audio = root.appendingPathComponent("2025-12-12/audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: root.appendingPathComponent("device.json"))
        try Data(repeating: 1, count: 1_000).write(to: audio.appendingPathComponent("\(UUID().uuidString).wav"))
        let out = folder.url.appendingPathComponent("archive.deflate")
        try TrainingArchive.write(TrainingArchive.entries(in: root), to: out)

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
        let store = phoneStore(at: root)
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

    @Test("While the hub doesn't answer, one handoff and one diagnostics archive wait, however old")
    func waitsWhileTheHubIsAway() throws {
        let store = phoneStore(at: root)
        // A hub that takes connections and never answers.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
                                  sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(bind(listener, $0, length) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &length) == 0)
            }
        }
        let deviceID = try #require(store.device()?.deviceID)
        #expect(store.saveHubEndpoint(TrainingHubEndpoint(url: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))", token: "t", deviceID: deviceID)))
        let uploader = TrainingHubUploader(store: store, configuration: .ephemeral)
        let log = root.appendingPathComponent(TrainingStore.deviceFileName)
        #expect(uploader.sendStore() == .started)
        #expect(uploader.sendDiagnostics([log]) == .started)
        // An hour on (the archives are old, the last diagnostics too), both still wait.
        let folder = try #require(store.uploadFolder())
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3_600)], ofItemAtPath: folder.appendingPathComponent(name).path)
        }
        store.updateUploadStatus { $0.lastDiagnosticsAt = Date().timeIntervalSince1970 - 3_600 }
        #expect(uploader.sendStore() == .busy)
        #expect(uploader.sendDiagnostics([log]) == .busy)
        #expect(uploader.sendStore(force: true) == .started)
    }

    @Test("saveHubEndpoint writes 0600 hub.json and removeHubEndpoint deletes it")
    func saveAndRemoveHubEndpoint() throws {
        let store = phoneStore(at: root)
        let device = try #require(store.device())
        let endpoint = TrainingHubEndpoint(url: "https://hub.tail.ts.net:10000", token: "secret-token", deviceID: device.deviceID)
        #expect(store.saveHubEndpoint(endpoint))
        #expect(store.hubEndpoint() == endpoint)
        let attrs = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(TrainingStore.hubEndpointFileName).path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
        #expect(store.removeHubEndpoint())
        #expect(store.hubEndpoint() == nil)
    }

    @Test("A hub that doesn't answer isn't waited for: the local text goes in at once")
    func silentHub() async throws {
        let client = HubTranscriptionClient()
        // Nothing listens on port 1.
        let endpoint = TrainingHubEndpoint(url: "http://127.0.0.1:1", token: "t", deviceID: "d")
        #expect(!client.isAnswering(endpoint))
        let attempt = await client.transcribe(pcm16kInt16: Data(count: 320), endpoint: endpoint)
        #expect(attempt.missReason == .offline && !client.isAnswering(endpoint))

        let started = ContinuousClock.now
        let raced = try await HubTranscriptionRacer.race(
            hubDeadline: .zero,
            hub: {
                try? await Task.sleep(for: .seconds(5))
                return .miss(reason: .offline, totalMs: 5_000)
            },
            local: { "nano" }
        )
        guard case .local(let text, _) = raced else { Issue.record("Expected the local text"); return }
        #expect(text == "nano" && started.duration(to: .now) < .seconds(2))
    }

    @Test("HubTranscriptionRacer: hub win, fast busy fallback, deadline fallback, and local-error rescue")
    func hubTranscriptionRacerPolicies() async throws {
        // 1. Hub finishes before deadline → Hub wins.
        let win = try await HubTranscriptionRacer.race(
            hubDeadline: .milliseconds(400),
            hub: {
                try? await Task.sleep(for: .milliseconds(20))
                return .hit(text: "from hub 2b", engine: "cohere-2.0", asrMs: 18, totalMs: 20)
            },
            local: {
                try? await Task.sleep(for: .milliseconds(100))
                return "from nano"
            }
        )
        if case .hub(let text, let engine, _, _, _) = win {
            #expect(text == "from hub 2b" && engine == "cohere-2.0")
        } else {
            Issue.record("Expected hub win")
        }

        // 2. Hub returns 503 busy immediately → local wins with zero deadline wait.
        let busyStarted = ContinuousClock.now
        let busyRes = try await HubTranscriptionRacer.race(
            hubDeadline: .seconds(2),
            hub: { .miss(reason: .busy, totalMs: 5, statusCode: 503) },
            local: {
                try? await Task.sleep(for: .milliseconds(25))
                return "local fast"
            }
        )
        #expect(busyStarted.duration(to: .now) < .milliseconds(500))
        if case .local(let value, let hub) = busyRes {
            #expect(value == "local fast" && hub.missReason == .busy)
        } else {
            Issue.record("Expected local fallback on busy")
        }

        // 3. Local finishes fast while hub exceeds deadline → local wins at deadline.
        let slowRes = try await HubTranscriptionRacer.race(
            hubDeadline: .milliseconds(60),
            hub: {
                try? await Task.sleep(for: .seconds(2))
                return .hit(text: "too late", engine: "cohere-2.0", asrMs: 50, totalMs: 2000)
            },
            local: { "local on time" }
        )
        if case .local(let value, let hub) = slowRes {
            #expect(value == "local on time" && hub.missReason == .deadlineExceeded)
        } else {
            Issue.record("Expected local fallback on deadline")
        }

        // 4. Local fails while hub is still in flight → hub rescues.
        struct LocalBoom: Error {}
        let rescue = try await HubTranscriptionRacer.race(
            hubDeadline: .milliseconds(20),
            rescueDeadline: .milliseconds(400),
            hub: {
                try? await Task.sleep(for: .milliseconds(50))
                return .hit(text: "rescued by hub", engine: "cohere-2.0", asrMs: 40, totalMs: 50)
            },
            local: { () async throws -> String in
                throw LocalBoom()
            }
        )
        if case .hub(let text, _, _, _, _) = rescue {
            #expect(text == "rescued by hub")
        } else {
            Issue.record("Expected hub rescue")
        }
    }

    @Test("The phone waits 1 s plus 15 ms per second of audio for the hub, never more than 2 s (CBT-108)")
    func phoneDeadlineScalesWithClip() {
        #expect(HubTranscriptionClient.maxPhoneDeadline == .milliseconds(2_000))
        #expect(HubTranscriptionClient.defaultMacDeadline == .milliseconds(350))
        let expected: [(Double, Int)] = [
            (-3, 1_000), (0, 1_000), (5, 1_075), (10, 1_150), (20, 1_300), (30, 1_450), (60, 1_900), (66.7, 2_000), (300, 2_000),
        ]
        for (seconds, ms) in expected {
            #expect(HubTranscriptionClient.phoneDeadline(audioSeconds: seconds) == .milliseconds(ms), "\(seconds) s")
        }
        // Cellular replies of 473-1,151 ms for 5-60 s clips (Dec 23 Duo logs) now land inside it.
        #expect(HubTranscriptionClient.phoneDeadline(audioSeconds: 5) > .milliseconds(473))
        #expect(HubTranscriptionClient.phoneDeadline(audioSeconds: 60) > .milliseconds(1_151))
    }

    @Test("On cellular the hub's reply inside the clip's deadline wins; refusals still fall back at once")
    func cellularDeadlineAndFastMisses() async throws {
        let cellular = try await HubTranscriptionRacer.race(
            hubDeadline: HubTranscriptionClient.phoneDeadline(audioSeconds: 20),
            hub: {
                try? await Task.sleep(for: .milliseconds(600))
                return .hit(text: "from the hub", engine: "cohere-2.0", asrMs: 300, totalMs: 600)
            },
            local: { "local" }
        )
        guard case .hub(let text, _, _, _, _) = cellular else { Issue.record("Expected the hub's text"); return }
        #expect(text == "from the hub")

        // 503 busy, 503 unavailable, 401 and offline never wait out even the longest deadline.
        let misses: [HubTranscriptionAttempt] = [
            .miss(reason: .busy, totalMs: 5, statusCode: 503),
            .miss(reason: .unavailable, totalMs: 5, statusCode: 503),
            .miss(reason: .unauthorized, totalMs: 5, statusCode: 401),
            .miss(reason: .offline, totalMs: 5),
        ]
        for miss in misses {
            let started = ContinuousClock.now
            let raced = try await HubTranscriptionRacer.race(
                hubDeadline: HubTranscriptionClient.maxPhoneDeadline,
                hub: { miss },
                local: {
                    try? await Task.sleep(for: .milliseconds(25))
                    return "local"
                }
            )
            guard case .local(let value, let hub) = raced else { Issue.record("Expected local for \(miss)"); continue }
            #expect(value == "local" && hub == miss)
            #expect(started.duration(to: .now) < .milliseconds(1_000))
        }

        // A failed local leaves the hub a second past its own deadline, even with a shorter rescueDeadline.
        struct LocalBoom: Error {}
        let rescued = try await HubTranscriptionRacer.race(
            hubDeadline: .milliseconds(100),
            rescueDeadline: .milliseconds(50),
            hub: {
                try? await Task.sleep(for: .milliseconds(400))
                return .hit(text: "rescued", engine: "cohere-2.0", asrMs: 300, totalMs: 400)
            },
            local: { () async throws -> String in throw LocalBoom() }
        )
        guard case .hub(let rescuedText, _, _, _, _) = rescued else { Issue.record("Expected the hub to rescue"); return }
        #expect(rescuedText == "rescued")
    }

    @Test("Keyboard hub uploads go up to 300 s, only with room for the PCM beside the local recognizer")
    func keyboardHubUploadBudget() {
        let mb = 1_048_576
        let pcmBytes = HubTranscriptionClient.pcmBytes(audioSeconds: 300)
        #expect(pcmBytes == 9_600_000)
        #expect(pcmBytes <= HubTranscriptionClient.maxPCMBytes)
        // Five minutes: its PCM, Cohere Nano's one window and the margin.
        let nano = CohereNanoKeyboardPolicy.transcribeHeadroom(audioSeconds: 300)
        let needed = pcmBytes + nano + 8 * mb
        #expect(HubTranscriptionClient.keyboardHasRoomToUpload(audioSeconds: 300, available: needed, localHeadroom: nano))
        #expect(!HubTranscriptionClient.keyboardHasRoomToUpload(audioSeconds: 300, available: needed - 1, localHeadroom: nano))
        #expect(HubTranscriptionClient.keyboardHasRoomToUpload(audioSeconds: 300, available: 0, localHeadroom: nano))
        #expect(HubTranscriptionAttempt.miss(reason: .lowMemory, totalMs: 0).missReason?.rawValue == "low-memory")
    }

    #if os(macOS)
    @Test("HubTranscribeSocketServer handles warm and 16 kHz Int16 PCM round trip")
    func hubTranscribeSocketRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("afterword-hubsock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockURL = dir.appendingPathComponent("hub.sock")
        let warmed = Mutex(false)
        let server = HubTranscribeSocketServer(
            socketURL: sockURL,
            onWarm: { warmed.withLock { $0 = true } },
            onTranscribe: { samples, locale in
                #expect(samples.count == 1600)
                #expect(locale?.identifier == "en_US" || locale?.identifier == "en-US")
                return .ok(text: "socket works", engine: "cohere-2.0", asrMs: 12, audioMs: 100)
            }
        )
        try server.start()
        defer { server.stop() }

        let pcm = HubTranscriptionClient.encodePCM16kInt16(fromFloatSamples: [Float](repeating: 0.25, count: 1600))
        let warmReply = try Self.sendUnixRequest(to: sockURL, header: #"{"v":1,"op":"warm"}"#, payload: Data())
        #expect(warmReply.contains(#""ok":true"#))
        #expect(warmed.withLock { $0 })

        let trReply = try Self.sendUnixRequest(
            to: sockURL,
            header: #"{"v":1,"sampleRate":16000,"bytes":\#(pcm.count),"locale":"en-US"}"#,
            payload: pcm
        )
        #expect(trReply.contains(#""text":"socket works""#))
    }

    static func sendUnixRequest(
        to url: URL, header: String, payload: Data, afterSend: (Int32) -> Void = { _ in }
    ) throws -> String {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        let timeoutSize = socklen_t(MemoryLayout<timeval>.size)
        let receiveTimeoutSet = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeoutSize)
        let sendTimeoutSet = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, timeoutSize)
        try #require(receiveTimeoutSet == 0 && sendTimeoutSet == 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(url.path.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: bytes.count + 1) { dest in
                for (i, b) in bytes.enumerated() { dest[i] = b }
                dest[bytes.count] = 0
            }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connected == 0)
        var req = Data((header + "\n").utf8)
        req.append(payload)
        req.withUnsafeBytes { raw in
            var off = 0
            while off < req.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), req.count - off)
                if n <= 0 { break }
                off += n
            }
        }
        afterSend(fd)
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(contentsOf: buf[..<n])
            if buf[..<n].contains(0x0A) { break }
        }
        return String(decoding: out, as: UTF8.self)
    }
    #endif
}
