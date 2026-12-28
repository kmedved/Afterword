#if os(macOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import AVFoundation
import CryptoKit
import Foundation
import Network

/// A dictation spoken into a handheld microphone: the audio comes from `sink`'s other end instead of this Mac's
/// microphone, and what became of it goes back to the device.
@MainActor
final class MacHandheldDictation {
    let deviceName: String
    /// Set as the controller starts it; takes the device's audio in order.
    var sink: DictationForwardingSink?
    /// The press got here as it happened, so what had the cursor then is where it was going.
    var isLive = true
    /// Decided as it ends.
    var delivery = HandheldDelivery.insert
    var wasLocked = false
    private var outcome: HandheldOutcome?
    private var waiting: [CheckedContinuation<HandheldOutcome, Never>] = []
    /// Ended by this Mac, not by the device or by its own text: the device sends it again.
    private(set) var wasInterrupted = false

    init(deviceName: String) { self.deviceName = deviceName }

    /// The first outcome is the one that counts.
    func settle(_ outcome: HandheldOutcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        waiting.forEach { $0.resume(returning: outcome) }
        waiting = []
    }

    func interrupt() {
        guard outcome == nil else { return }
        wasInterrupted = true
        settle(.failed(why: "Interrupted on the Mac"))
    }

    func result() async -> HandheldOutcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiting.append($0) }
    }
}

/// Listens for paired handheld microphones (docs/HANDHELD_MICROPHONE.md). A held button's audio becomes a dictation in
/// `MacDictationController`, as if the hotkey had been held; a clicked one a recording in the library.
///
/// Nothing listens until a device is paired, and only this Mac's hotkey owner does.
@MainActor
final class MacHandheldReceiver {
    /// Saves a finished note's audio under this ID, once however often it is asked. Returns when it is in the library.
    typealias SaveNote = @MainActor (_ audio: URL, _ id: UUID, _ recordedAt: Date) async throws -> Void

    private weak var controller: MacDictationController?
    private let devicesURL: URL
    private let incomingURL: URL
    private let port: NWEndpoint.Port
    private let log: AppLog
    private let saveNote: SaveNote
    private var listener: NWListener?
    private var devices = HandheldDevices()
    private var devicesModified: Date?
    private var didLogFailure = false
    /// The last results, by recording: a device that lost the answer asks again and must not be typed twice.
    private var results: [(id: UUID, outcome: HandheldOutcome)] = []
    /// Being received now; a device that reconnects takes over from its own dead connection.
    private var active: [UUID: HandheldConnection] = [:]

    init(controller: MacDictationController, dictationDirectory: URL, log: AppLog, saveNote: @escaping SaveNote) {
        self.controller = controller
        self.log = log
        self.saveNote = saveNote
        devicesURL = HandheldDevices.fileURL(dictationDirectory: dictationDirectory)
        incomingURL = devicesURL.deletingLastPathComponent().appendingPathComponent("incoming", isDirectory: true)
        var port = HandheldProtocol.port
        #if DEBUG
        // A test copy beside the owner's app can't have its port.
        port = ProcessInfo.processInfo.environment["AFTERWORD_HANDHELD_PORT"].flatMap(UInt16.init) ?? port
        #endif
        self.port = NWEndpoint.Port(rawValue: port)!
    }

    /// Called every couple of seconds: follows pairings, and starts or stops listening.
    func refresh(mayListen: Bool) {
        let modified = (try? FileManager.default.attributesOfItem(atPath: devicesURL.path))?[.modificationDate] as? Date
        if modified != devicesModified {
            devicesModified = modified
            devices = HandheldDevices.load(from: devicesURL)
            log.info("Handheld microphones paired: \(devices.devices.count)")
        }
        if mayListen, !devices.devices.isEmpty {
            if listener == nil { listen() }
        } else {
            stop()
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        active.values.forEach { $0.drop() }
    }

    private func listen() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // A device that walked out of range mid-sentence is noticed in about five seconds.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        do {
            let listener = try NWListener(using: parameters, on: port)
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { self?.accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.didLogFailure = false
                        self.log.info("Handheld microphone receiver listening on port \(self.port)")
                    case .failed(let error):
                        // The next `refresh` tries again.
                        if !self.didLogFailure { self.log.warning("Handheld microphone receiver stopped: \(error)") }
                        self.didLogFailure = true
                        listener.cancel()
                        self.listener = nil
                    default: break
                    }
                }
            }
            self.listener = listener
            listener.start(queue: .main)
        } catch {
            if !didLogFailure { log.warning("Handheld microphone receiver could not start: \(error)") }
            didLogFailure = true
        }
    }

    private func accept(_ connection: NWConnection) {
        guard Self.isAllowed(connection.endpoint) else { return connection.cancel() }
        let handheld = HandheldConnection(connection)
        Task { await serve(handheld) }
    }

    private static func isAllowed(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        return switch host {
        case .ipv4(let address): HandheldPeer.isAllowed(ipv4: Array(address.rawValue))
        case .ipv6(let address): HandheldPeer.isAllowed(ipv6: Array(address.rawValue))
        default: false
        }
    }

    // MARK: - One connection

    private func serve(_ connection: HandheldConnection) async {
        defer { connection.close() }
        do {
            // The Mac's own opening line has a few seconds to arrive; after that the audio sets the pace.
            guard case .begin(let recording)? = try await connection.next(within: .seconds(20)) else { return }
            guard let device = devices.device(token: recording.token) else {
                log.warning("Handheld microphone refused: unknown token")
                return await connection.send(.unauthorized)
            }
            // The same recording again means its earlier connection is dead. If it got as far as its text, that is
            // about to be the answer.
            while let stale = active[recording.id] {
                stale.drop()
                await stale.finished()
            }
            if let known = results.first(where: { $0.id == recording.id }) {
                return await connection.send(.result(known.outcome))
            }
            active[recording.id] = connection
            defer {
                if active[recording.id] === connection { active[recording.id] = nil }
                connection.markFinished()
            }
            switch recording.kind {
            case .dictation: try await dictate(recording, from: device, over: connection)
            case .note: try await receiveNote(recording, from: device, over: connection)
            }
        } catch is HandheldStreamParser.Failure {
            log.warning("Handheld microphone sent something unreadable")
            await connection.send(.protocolError)
        } catch {
            // The device went away; it still has the recording and sends it again.
        }
    }

    private func finish(_ id: UUID, _ outcome: HandheldOutcome, over connection: HandheldConnection) async {
        if case .failed = outcome {} else { results = (results + [(id, outcome)]).suffix(100) }
        await connection.send(.result(outcome))
    }

    // MARK: - Dictation

    private func dictate(
        _ recording: HandheldRecording, from device: HandheldDevices.Device, over connection: HandheldConnection
    ) async throws {
        let dictation = MacHandheldDictation(deviceName: device.name)
        dictation.isLive = recording.ageMs <= HandheldDelivery.onTime * 1_000
        guard let controller, controller.startHandheld(dictation, pressed: recording.ageMs / 1_000), let sink = dictation.sink else {
            return await connection.send(.busy)
        }
        var hasEnded = false
        // Cut off before the end: nothing is typed, and the device sends the whole of it again.
        defer { if !hasEnded { controller.cancelHandheld(dictation) } }
        let ready = ContinuousClock.now
        await connection.send(.ready(received: 0))
        var received = 0
        while let event = try await connection.next() {
            switch event {
            case .begin: throw HandheldStreamParser.Failure.invalidLine
            case .audio(let pcm):
                received += pcm.count
                let samples = HandheldAudio.samples(pcm)
                sink.append(samples)
                controller.showHandheldLevel(HandheldAudio.level(samples), of: dictation)
                if dictation.wasInterrupted { return await connection.send(.busy) }
            case .end(let end):
                guard end.bytes == received else { throw HandheldStreamParser.Failure.invalidLine }
                hasEnded = true
                controller.finishHandheld(
                    dictation, released: Self.since(ready, end), durationMs: received * 1_000 / HandheldProtocol.bytesPerSecond
                )
                let outcome = await dictation.result()
                if dictation.wasInterrupted { return await connection.send(.busy) }
                return await finish(recording.id, outcome, over: connection)
            }
        }
    }

    // MARK: - Notes

    /// The audio goes to a raw file as it arrives, so a dropped connection resumes where it stopped, and into the
    /// library once all of it is here and its SHA-256 matches. The device keeps its own copy until then.
    private func receiveNote(
        _ recording: HandheldRecording, from device: HandheldDevices.Device, over connection: HandheldConnection
    ) async throws {
        let partial = incomingURL.appendingPathComponent("\(recording.id.uuidString).pcm")
        let file: FileHandle
        var received: Int
        do {
            try FileManager.default.createDirectory(
                at: incomingURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            if !FileManager.default.fileExists(atPath: partial.path) {
                FileManager.default.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            file = try FileHandle(forUpdating: partial)
            received = Int(try file.seekToEnd()) & ~1
            try file.truncate(atOffset: UInt64(received))
        } catch {
            return await finish(recording.id, .failed(why: error.localizedDescription), over: connection)
        }
        defer { try? file.close() }
        let ready = ContinuousClock.now
        await connection.send(.ready(received: received))
        while let event = try await connection.next() {
            switch event {
            case .begin: throw HandheldStreamParser.Failure.invalidLine
            case .audio(let pcm):
                do {
                    try file.write(contentsOf: pcm)
                } catch {
                    return await finish(recording.id, .failed(why: error.localizedDescription), over: connection)
                }
                received += pcm.count
            case .end(let end):
                guard received > 0 else {
                    try? FileManager.default.removeItem(at: partial)
                    return await finish(recording.id, .empty, over: connection)
                }
                // Off the main thread, where the hotkey's event tap runs: an hour is over 100 MB.
                let digest = await Task.detached { try? AudioDigest.sha256Hex(fileURL: partial) }.value
                guard end.bytes == received, digest == end.sha256.lowercased() else {
                    // What is here isn't what was recorded: start this one again from nothing.
                    try? FileManager.default.removeItem(at: partial)
                    log.warning("Handheld note \(recording.id) didn't match its checksum; asking for it again")
                    return await connection.send(.busy)
                }
                let duration = Double(received) / Double(HandheldProtocol.bytesPerSecond)
                // By this Mac's clock, whatever the device's says.
                let recordedAt = Date(timeIntervalSinceNow: -(Self.since(ready, end) + duration))
                let outcome = await save(partial, id: recording.id, recordedAt: recordedAt)
                if outcome == .saved {
                    try? FileManager.default.removeItem(at: partial)
                    log.info("Handheld note from \(device.name) saved: \(received / HandheldProtocol.bytesPerSecond) s")
                }
                return await finish(recording.id, outcome, over: connection)
            }
        }
    }

    /// Seconds since the button was let go: at least as long as it really is.
    private static func since(_ ready: ContinuousClock.Instant, _ end: HandheldEnd) -> TimeInterval {
        max(0, (ContinuousClock.now - ready) / .seconds(1) - end.afterReadyMs / 1_000)
    }

    private func save(_ pcm: URL, id: UUID, recordedAt: Date) async -> HandheldOutcome {
        // Lossless: the device's own samples in a container the library keeps as it is.
        let audio = pcm.deletingPathExtension().appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: audio) }
        do {
            try await Task.detached(priority: .userInitiated) { try Self.writeCAF(from: pcm, to: audio) }.value
            try await saveNote(audio, id, recordedAt)
            return .saved
        } catch {
            log.error("Handheld note \(id) could not be saved: \(error)")
            return .failed(why: error.localizedDescription)
        }
    }

    nonisolated private static func writeCAF(from pcm: URL, to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        let source = try FileHandle(forReadingFrom: pcm)
        defer { try? source.close() }
        let file = try AVAudioFile(
            forWriting: destination, settings: AudioCaptureConfiguration.voiceDefault.avAudioRecorderConstantBitrateCAFSettings(),
            commonFormat: .pcmFormatInt16, interleaved: true
        )
        while try autoreleasepool(invoking: {
            guard let data = try source.read(upToCount: 1 << 18), !data.isEmpty else { return false }
            let frames = AVAudioFrameCount(data.count / 2)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
                  let channel = buffer.int16ChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
            data.withUnsafeBytes { UnsafeMutableRawPointer(channel).copyMemory(from: $0.baseAddress!, byteCount: Int(frames) * 2) }
            buffer.frameLength = frames
            try file.write(from: buffer)
            return true
        }) {}
        file.close()
    }
}

/// One device's connection as a sequence of events, read only as fast as they are used.
@MainActor
private final class HandheldConnection {
    private let connection: NWConnection
    private var parser = HandheldStreamParser()
    private var events: [HandheldStreamParser.Event] = []
    private var isFinished = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: .main)
    }

    /// nil once the device has closed its side.
    func next(within limit: Duration? = nil) async throws -> HandheldStreamParser.Event? {
        let timeout = limit.map { limit in
            Task { [connection] in
                if (try? await Task.sleep(for: limit)) != nil { connection.cancel() }
            }
        }
        defer { timeout?.cancel() }
        while events.isEmpty {
            guard let data = try await receive() else { return nil }
            events = try parser.feed(data)
        }
        return events.removeFirst()
    }

    private func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 17) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: isComplete ? nil : Data())
                }
            }
        }
    }

    func send(_ reply: HandheldReply) async {
        await withCheckedContinuation { continuation in
            connection.send(content: reply.encodeLine(), completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    /// What was sent still goes out first.
    func close() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }

    /// The other end is gone; nothing left to say to it.
    func drop() { connection.cancel() }

    func markFinished() {
        isFinished = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func finished() async {
        if !isFinished { await withCheckedContinuation { waiting.append($0) } }
    }
}
#endif
