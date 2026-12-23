import AfterwordCore
import Foundation
import Synchronization
import Testing
#if os(macOS)
import Darwin
#endif

private extension SharedSpeechIPCStreamParser {
    /// `[Float]` as the little-endian IEEE-754 bytes a client sends.
    static func encodeFloat32LE(_ samples: [Float]) -> Data {
        samples.reduce(into: Data()) { data, sample in
            withUnsafeBytes(of: sample.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
    }
}

@Suite("Shared-Speech IPC Protocol & Lock")
struct SharedSpeechIPCProtocolTests {
    @Test("Stream parser handles 1-byte splits across NDJSON and raw Float32LE audio")
    func incrementalByteByByteFraming() throws {
        var parser = SharedSpeechIPCStreamParser()
        let samples: [Float] = [0.0, 0.25, -0.5, 1.0, -1.0, 0.125]
        let pcm = SharedSpeechIPCStreamParser.encodeFloat32LE(samples)

        var wire = Data()
        wire.append(Data(#"{"type":"hello","v":1,"client":"t3-tabs","clientVersion":"2.5.0"}"#.utf8))
        wire.append(0x0A)
        wire.append(Data(#"{"type":"begin","id":"req-1","sampleRate":16000,"locale":null,"appBundleId":"local.t3tabs.desktop","hints":["Afterword","CBT-109"],"draftContext":{"textBefore":"Check the","textAfter":"now"},"runPipeline":true,"captureHistory":true}"#.utf8))
        wire.append(0x0A)
        wire.append(Data("{\"type\":\"audio\",\"id\":\"req-1\",\"bytes\":\(pcm.count)}\n".utf8))
        wire.append(pcm)
        wire.append(Data(#"{"type":"finish","id":"req-1"}"#.utf8))
        wire.append(0x0A)

        var events: [SharedSpeechIPCStreamEvent] = []
        for byte in wire {
            events.append(contentsOf: try parser.feed(Data([byte])))
        }
        #expect(events.count == 4)
        #expect(events[0] == .message(.hello(v: 1, client: "t3-tabs", clientVersion: "2.5.0")))
        #expect(events[1] == .message(.begin(SharedSpeechIPCBeginRequest(
            id: "req-1",
            sampleRate: 16_000,
            locale: nil,
            appBundleId: "local.t3tabs.desktop",
            hints: ["Afterword", "CBT-109"],
            draftContext: SharedSpeechIPCDraftContext(textBefore: "Check the", textAfter: "now"),
            runPipeline: true,
            captureHistory: true
        ))))
        #expect(events[2] == .audioChunk(id: "req-1", samples: samples))
        #expect(events[3] == .message(.finish(id: "req-1")))
    }

    @Test("Float32LE decoder sanitizes NaN and Inf samples to zero")
    func float32SanitizesNonFinite() {
        let rawSamples: [Float] = [0.5, .nan, .infinity, -.infinity, -0.25]
        let data = SharedSpeechIPCStreamParser.encodeFloat32LE(rawSamples)
        let decoded = SharedSpeechIPCStreamParser.decodeFloat32LE(data)
        #expect(decoded == [0.5, 0.0, 0.0, 0.0, -0.25])
    }

    @Test("Stream parser rejects oversized lines and invalid audio byte counts")
    func parserValidationErrors() {
        var lineParser = SharedSpeechIPCStreamParser(maxLineBytes: 128)
        let longLine = Data(repeating: UInt8(ascii: "a"), count: 140) + Data([0x0A])
        #expect(throws: SharedSpeechIPCParseError.lineTooLong) {
            _ = try lineParser.feed(longLine)
        }

        var unalignedParser = SharedSpeechIPCStreamParser()
        #expect(throws: SharedSpeechIPCParseError.invalidAudioByteCount(6)) {
            _ = try unalignedParser.feed(Data(#"{"type":"audio","id":"s1","bytes":6}"#.utf8) + Data([0x0A]))
        }

        var oversizedAudioParser = SharedSpeechIPCStreamParser(maxAudioChunkBytes: 16)
        #expect(throws: SharedSpeechIPCParseError.invalidAudioByteCount(20)) {
            _ = try oversizedAudioParser.feed(Data(#"{"type":"audio","id":"s1","bytes":20}"#.utf8) + Data([0x0A]))
        }
    }

    @Test("Applied stages report exact pipeline actions and local.t3tabs.desktop uses prompt profile")
    func appliedStagesAndPromptProfile() async {
        #expect(SharedSpeechIPCAppliedStage.appliedStages(runPipeline: false, style: .clean, cleanupOutcome: .skipped) == [])
        #expect(SharedSpeechIPCAppliedStage.appliedStages(runPipeline: true, style: .verbatim, cleanupOutcome: .skipped) == ["vocab"])
        #expect(SharedSpeechIPCAppliedStage.appliedStages(runPipeline: true, style: .clean, cleanupOutcome: .skipped) == ["vocab", "fillers", "punctuation"])
        #expect(SharedSpeechIPCAppliedStage.appliedStages(runPipeline: true, style: .clean, cleanupOutcome: .applied) == ["vocab", "fillers", "punctuation", "cleanup"])

        #expect(DictationAppProfiles.builtInDefaults["local.t3tabs.desktop"] == .prompt)

        var prefs = MacDictationPreferences()
        prefs.vocabulary = DictationVocabulary(terms: ["Afterword"])
        let output = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "Um, check the afterword server logs.",
                appBundleID: "local.t3tabs.desktop",
                textBefore: "Please",
                textAfter: nil,
                preferences: prefs,
                isWord: { word in ["check", "the", "server", "logs"].contains(word) }
            )
        )
        let trimmed = output.insertionText.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(trimmed == "check the Afterword server logs")
        #expect(output.cleanup == .skipped)
    }

    @Test("SharedSessionLock coordinates mutual exclusion between hotkey and IPC without preemption")
    func sessionLockMutualExclusion() {
        let lock = SharedSpeechSessionLock()
        #expect(lock.currentOwner == nil)

        // IPC holds lock -> second IPC and hotkey both fail cleanly.
        let ipcToken = lock.tryAcquire(.ipc(sessionID: "s1"))
        #expect(ipcToken != nil)
        #expect(lock.currentOwner == .ipc(sessionID: "s1"))
        #expect(lock.tryAcquire(.ipc(sessionID: "s2")) == nil)
        #expect(lock.acquireOrReplaceHotkey() == nil)

        // Release frees lock.
        #expect(lock.release(ipcToken!) == true)
        #expect(lock.release(ipcToken!) == false)
        #expect(lock.currentOwner == nil)

        // Hotkey holds lock -> IPC gets busy; hotkey may chain; stale hotkey token cannot release new one.
        let hk1 = lock.acquireOrReplaceHotkey()
        #expect(hk1 != nil)
        #expect(lock.tryAcquire(.ipc(sessionID: "s3")) == nil)
        let hk2 = lock.acquireOrReplaceHotkey()
        #expect(hk2 != nil)
        #expect(lock.release(hk1!) == false)
        #expect(lock.currentOwner == .hotkey)
        #expect(lock.release(hk2!) == true)
        #expect(lock.currentOwner == nil)
    }
}

#if os(macOS)
@Suite("Shared-Speech IPC Loopback Server E2E")
struct SharedSpeechIPCServerTests {
    // MARK: - Test Doubles

    private struct StubAuthorizer: SharedSpeechPeerAuthorizer {
        let result: Result<SharedSpeechPeerIdentity, SharedSpeechPeerAuthError>
        func authorize(fileDescriptor: Int32) -> Result<SharedSpeechPeerIdentity, SharedSpeechPeerAuthError> {
            result
        }
    }

    private final class MockBackend: SharedSpeechIPCBackend, @unchecked Sendable {
        struct RecordedHistory: Equatable, Sendable {
            let sessionID: String
            let text: String
            let sampleCount: Int
        }

        private struct State {
            var histories: [RecordedHistory] = []
            var cancelledIDs: [String] = []
            var beginCount = 0
            var receivedSamples: [String: [Float]] = [:]
        }

        let sessionLock: SharedSpeechSessionLock
        let finishStarted: (@Sendable () -> Void)?
        let blockFinishUntilCancelled: Bool
        let partialText: String?
        let cleanupOutcome: DictationCleanupOutcome
        let beginDelayGate: (@Sendable () async -> Void)?
        let finishReleaseGate: (@Sendable () async -> Void)?
        let onEmitPartialClosure: (@Sendable (@escaping @Sendable (String) -> Void) -> Void)?
        private let state = Mutex(State())

        init(
            sessionLock: SharedSpeechSessionLock = SharedSpeechSessionLock(),
            finishStarted: (@Sendable () -> Void)? = nil,
            blockFinishUntilCancelled: Bool = false,
            beginDelayGate: (@Sendable () async -> Void)? = nil,
            finishReleaseGate: (@Sendable () async -> Void)? = nil,
            onEmitPartialClosure: (@Sendable (@escaping @Sendable (String) -> Void) -> Void)? = nil,
            partialText: String? = "hello wor",
            cleanupOutcome: DictationCleanupOutcome = .skipped
        ) {
            self.sessionLock = sessionLock
            self.finishStarted = finishStarted
            self.blockFinishUntilCancelled = blockFinishUntilCancelled
            self.beginDelayGate = beginDelayGate
            self.finishReleaseGate = finishReleaseGate
            self.onEmitPartialClosure = onEmitPartialClosure
            self.partialText = partialText
            self.cleanupOutcome = cleanupOutcome
        }

        var histories: [RecordedHistory] { state.withLock { $0.histories } }
        var cancelledIDs: [String] { state.withLock { $0.cancelledIDs } }
        var beginCount: Int { state.withLock { $0.beginCount } }
        func samples(for id: String) -> [Float] { state.withLock { $0.receivedSamples[id] ?? [] } }

        func engineInfo() async -> SharedSpeechIPCEngineInfo {
            SharedSpeechIPCEngineInfo(
                engine: "cohere-2.0",
                engineID: "cohere",
                engineDisplayName: "Cohere 2.0 (2B)",
                ready: true,
                capabilities: ["partials", "pipeline", "training_capture"]
            )
        }

        func beginSession(
            request: SharedSpeechIPCBeginRequest,
            peer: SharedSpeechPeerIdentity,
            onPartial: @escaping @Sendable (String) -> Void
        ) async throws -> any SharedSpeechIPCSessionHandle {
            if let beginDelayGate {
                await beginDelayGate()
            }
            guard let token = sessionLock.tryAcquire(.ipc(sessionID: request.id)) else {
                throw SharedSpeechIPCBackendError.busy("Afterword dictation is busy")
            }
            state.withLock { $0.beginCount += 1 }
            onEmitPartialClosure?(onPartial)
            return MockHandle(
                request: request,
                token: token,
                backend: self,
                onPartial: onPartial
            )
        }

        fileprivate func recordAudio(id: String, samples: [Float]) {
            state.withLock { $0.receivedSamples[id, default: []].append(contentsOf: samples) }
        }

        fileprivate func recordCancel(id: String) {
            state.withLock { $0.cancelledIDs.append(id) }
        }

        fileprivate func recordHistory(_ entry: RecordedHistory) {
            state.withLock { $0.histories.append(entry) }
        }

        private final class MockHandle: SharedSpeechIPCSessionHandle, @unchecked Sendable {
            private struct HandleState {
                var cancelled = false
                var emittedPartial = false
                var token: SharedSpeechSessionLock.Token?
                var count = 0
                var pendingHistory: RecordedHistory?
            }

            let engine = "cohere-2.0"
            let engineID = "cohere"
            private let request: SharedSpeechIPCBeginRequest
            private let backend: MockBackend
            private let onPartial: @Sendable (String) -> Void
            private let state: Mutex<HandleState>

            init(
                request: SharedSpeechIPCBeginRequest,
                token: SharedSpeechSessionLock.Token,
                backend: MockBackend,
                onPartial: @escaping @Sendable (String) -> Void
            ) {
                self.request = request
                self.backend = backend
                self.onPartial = onPartial
                self.state = Mutex(HandleState(token: token))
            }

            func appendAudio(_ samples: [Float]) {
                let emit: Bool = state.withLock { s in
                    guard !s.cancelled else { return false }
                    s.count += samples.count
                    let shouldEmit = !s.emittedPartial
                    if shouldEmit { s.emittedPartial = true }
                    return shouldEmit
                }
                backend.recordAudio(id: request.id, samples: samples)
                if emit, let partial = backend.partialText {
                    onPartial(partial)
                }
            }

            func finish() async throws -> SharedSpeechIPCFinalPayload {
                defer { releaseLock() }
                backend.finishStarted?()
                if backend.blockFinishUntilCancelled {
                    // Suspend deterministically until cancelled (bounded safety timeout).
                    try await Task.sleep(for: .seconds(10))
                }
                if let finishReleaseGate = backend.finishReleaseGate {
                    await finishReleaseGate()
                }
                let snapshot = state.withLock { ($0.cancelled, $0.count) }
                guard !snapshot.0, !Task.isCancelled else {
                    throw CancellationError()
                }
                let raw = "Um, hello world."
                let applied = SharedSpeechIPCAppliedStage.appliedStages(
                    runPipeline: request.runPipeline,
                    style: .clean,
                    cleanupOutcome: backend.cleanupOutcome
                )
                let text = request.runPipeline ? "Hello world" : raw
                if request.captureHistory && !text.isEmpty {
                    state.withLock { s in
                        if !s.cancelled {
                            s.pendingHistory = RecordedHistory(sessionID: request.id, text: text, sampleCount: snapshot.1)
                        }
                    }
                }
                return SharedSpeechIPCFinalPayload(
                    text: text,
                    rawText: raw,
                    engine: engine,
                    engineID: engineID,
                    applied: applied,
                    audioDurationMs: Int((Double(snapshot.1) / 16.0).rounded()),
                    asrMs: 12,
                    pipelineMs: request.runPipeline ? 2 : 0
                )
            }

            func commitDeliveredResult() async {
                let pending = state.withLock { s -> RecordedHistory? in
                    guard !s.cancelled else {
                        s.pendingHistory = nil
                        return nil
                    }
                    let out = s.pendingHistory
                    s.pendingHistory = nil
                    return out
                }
                if let pending {
                    backend.recordHistory(pending)
                }
            }

            func cancel() async {
                let first = state.withLock { s -> Bool in
                    let was = s.cancelled
                    s.cancelled = true
                    s.pendingHistory = nil
                    return !was
                }
                releaseLock()
                if first {
                    backend.recordCancel(id: request.id)
                }
            }

            private func releaseLock() {
                if let token = state.withLock({ s -> SharedSpeechSessionLock.Token? in
                    let t = s.token
                    s.token = nil
                    return t
                }) {
                    backend.sessionLock.release(token)
                }
            }
        }
    }

    // MARK: - Socket Client Test Helper

    private final class TestUnixClient {
        private(set) var fd: Int32
        private var readBuffer = Data()

        init(socketURL: URL) throws {
            let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard sock >= 0 else { throw POSIXError(.EIO) }
            var noSigPipe: Int32 = 1
            _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(socketURL.path.utf8)
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                buf.initializeMemory(as: UInt8.self, repeating: 0)
                for (i, b) in bytes.enumerated() { buf[i] = b }
            }
            let res = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard res == 0 else {
                let err = errno
                Darwin.close(sock)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
            self.fd = sock
        }

        deinit { close() }

        func close() {
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }

        func sendRaw(_ data: Data) throws {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < data.count {
                    let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                    if n > 0 { sent += n }
                    else if errno == EINTR { continue }
                    else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                }
            }
        }

        func sendJSON(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            data.append(0x0A)
            try sendRaw(data)
        }

        func sendAudio(id: String, samples: [Float]) throws {
            let pcm = SharedSpeechIPCStreamParser.encodeFloat32LE(samples)
            try sendJSON(["type": "audio", "id": id, "bytes": pcm.count])
            try sendRaw(pcm)
        }

        func readJSONLine(timeoutMs: Int32 = 3_000) throws -> [String: Any]? {
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000.0)
            while true {
                if let nl = readBuffer.firstIndex(of: 0x0A) {
                    let line = Data(readBuffer[readBuffer.startIndex..<nl])
                    readBuffer.removeSubrange(readBuffer.startIndex...nl)
                    let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                    return obj
                }
                let remaining = max(1, Int32(deadline.timeIntervalSinceNow * 1_000))
                if Date() >= deadline { return nil }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, remaining)
                if ready == 0 { return nil }
                if ready < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                var chunk = [UInt8](repeating: 0, count: 4_096)
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n <= 0 { return nil }
                readBuffer.append(contentsOf: chunk[0..<n])
            }
        }
    }

    private func makeShortTempDir() throws -> URL {
        // Keep path well under macOS 104-byte sun_path limit.
        let dir = URL(fileURLWithPath: "/tmp/aw-ipc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var allowedPeer: SharedSpeechPeerIdentity {
        SharedSpeechPeerIdentity(
            pid: getpid(),
            signingIdentifier: "local.t3tabs.desktop"
        )
    }

    // MARK: - Tests

    @Test("Real LOCAL_PEERTOKEN returns current process EUID and PID")
    func realPeerAuditToken() {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer {
            Darwin.close(fds[0])
            Darwin.close(fds[1])
        }
        let peer = MacSharedSpeechPeerAuthorizer.peerAuditToken(for: fds[0])
        #expect(peer != nil)
        #expect(peer?.euid == geteuid())
        #expect(peer?.pid == getpid())
    }

    @Test("Socket enforces 0700 dir, 0600 socket, refuses symlinks, and enforces single-owner lock")
    func socketSecurityAndSingleOwner() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Symlink directory refused.
        let realTarget = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let symDir = root.appendingPathComponent("symdir", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: realTarget)
        let symServer = SharedSpeechIPCServer(
            configuration: .init(socketURL: symDir.appendingPathComponent("engine.sock")),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: MockBackend()
        )
        #expect(throws: SharedSpeechIPCServerError.unsafeDirectory(symDir.path)) {
            try symServer.start()
        }

        // 2. Non-socket file at engine.sock refused.
        let regularDir = root.appendingPathComponent("reg", isDirectory: true)
        try FileManager.default.createDirectory(at: regularDir, withIntermediateDirectories: true)
        let bogusFile = regularDir.appendingPathComponent("engine.sock")
        try Data("not a socket".utf8).write(to: bogusFile)
        let bogusServer = SharedSpeechIPCServer(
            configuration: .init(socketURL: bogusFile),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: MockBackend()
        )
        #expect(throws: SharedSpeechIPCServerError.unsafeExistingPath(bogusFile.path)) {
            try bogusServer.start()
        }

        // 3. Clean start creates 0700 dir and 0600 socket; second server gets alreadyOwnedByAnotherProcess.
        let liveDir = root.appendingPathComponent("live", isDirectory: true)
        let socketURL = liveDir.appendingPathComponent("engine.sock")
        let server1 = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: MockBackend()
        )
        try server1.start()
        defer { server1.stop() }

        var dirSt = stat()
        #expect(stat(liveDir.path, &dirSt) == 0)
        #expect((dirSt.st_mode & 0o777) == 0o700)
        var sockSt = stat()
        #expect(lstat(socketURL.path, &sockSt) == 0)
        #expect((sockSt.st_mode & S_IFMT) == S_IFSOCK)
        #expect((sockSt.st_mode & 0o777) == 0o600)

        let server2 = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: MockBackend()
        )
        #expect(throws: SharedSpeechIPCServerError.alreadyOwnedByAnotherProcess) {
            try server2.start()
        }

        // 4. Stop unlinks socket cleanly.
        server1.stop()
        #expect(!FileManager.default.fileExists(atPath: socketURL.path))

        // 5. Stale dead Unix socket left behind by a crashed process is replaced atomically.
        let staleFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(staleFD >= 0)
        var staleAddr = sockaddr_un()
        staleAddr.sun_family = sa_family_t(AF_UNIX)
        let staleBytes = Array(socketURL.path.utf8)
        withUnsafeMutableBytes(of: &staleAddr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in staleBytes.enumerated() { buf[i] = b }
        }
        let bindRes = withUnsafePointer(to: &staleAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(staleFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRes == 0)
        Darwin.close(staleFD)
        #expect(FileManager.default.fileExists(atPath: socketURL.path))

        let server3 = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: MockBackend()
        )
        try server3.start()
        defer { server3.stop() }
        let probe = try TestUnixClient(socketURL: socketURL)
        try probe.sendJSON(["type": "hello", "v": 1])
        #expect(try probe.readJSONLine()?["type"] as? String == "hello_ok")
    }

    @Test("Unauthorized peer receives fatal unauthorized error and never touches backend")
    func unauthorizedPeerRejected() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let backend = MockBackend()
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .failure(.bundleIdentifierNotAllowed("com.evil.app"))),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        let client = try TestUnixClient(socketURL: socketURL)
        let msg = try client.readJSONLine()
        #expect(msg?["type"] as? String == "error")
        #expect(msg?["code"] as? String == "unauthorized")
        #expect(msg?["fatal"] as? Bool == true)
        #expect(backend.beginCount == 0)
    }

    @Test("Full loopback E2E: hello, begin, binary audio, partial, finish, final applied & history")
    func fullLoopbackSessionE2E() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let backend = MockBackend(cleanupOutcome: .applied)
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        let client = try TestUnixClient(socketURL: socketURL)
        try client.sendJSON(["type": "hello", "v": 1, "client": "t3-tabs"])
        let helloOK = try client.readJSONLine()
        #expect(helloOK?["type"] as? String == "hello_ok")
        #expect(helloOK?["v"] as? Int == 1)
        #expect(helloOK?["engine"] as? String == "cohere-2.0")
        #expect(helloOK?["ready"] as? Bool == true)

        try client.sendJSON([
            "type": "begin",
            "id": "req-42",
            "sampleRate": 16_000,
            "locale": "en-US",
            "appBundleId": "local.t3tabs.desktop",
            "hints": ["Afterword"],
            "runPipeline": true,
            "captureHistory": true,
        ])
        let beginOK = try client.readJSONLine()
        #expect(beginOK?["type"] as? String == "begin_ok")
        #expect(beginOK?["id"] as? String == "req-42")

        let chunk1: [Float] = [0.1, -0.2, 0.3, -0.4]
        let chunk2: [Float] = [0.5, -0.6, 0.7, -0.8]
        try client.sendAudio(id: "req-42", samples: chunk1)
        try client.sendAudio(id: "req-42", samples: chunk2)

        let partial = try client.readJSONLine()
        #expect(partial?["type"] as? String == "partial")
        #expect(partial?["id"] as? String == "req-42")
        #expect(partial?["text"] as? String == "hello wor")

        try client.sendJSON(["type": "finish", "id": "req-42"])
        let finalMsg = try client.readJSONLine()
        // Immediately close after receiving `final` (T3 Tabs's one-connection-per-session flow):
        // history must STILL commit cleanly.
        client.close()
        #expect(finalMsg?["type"] as? String == "final")
        #expect(finalMsg?["id"] as? String == "req-42")
        #expect(finalMsg?["text"] as? String == "Hello world")
        #expect(finalMsg?["rawText"] as? String == "Um, hello world.")
        #expect(finalMsg?["engine"] as? String == "cohere-2.0")
        #expect(finalMsg?["applied"] as? [String] == ["vocab", "fillers", "punctuation", "cleanup"])

        for _ in 0..<200 where backend.histories.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(backend.samples(for: "req-42") == chunk1 + chunk2)
        #expect(backend.histories.count == 1)
        #expect(backend.histories.first?.sessionID == "req-42")
        #expect(backend.sessionLock.currentOwner == nil)
    }

    @Test("Unsupported version and begin-before-hello return fatal protocol errors")
    func unsupportedVersionAndHandshakeEnforcement() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: MockBackend()
        )
        try server.start()
        defer { server.stop() }

        let client1 = try TestUnixClient(socketURL: socketURL)
        try client1.sendJSON(["type": "hello", "v": 2])
        let err1 = try client1.readJSONLine()
        #expect(err1?["type"] as? String == "error")
        #expect(err1?["code"] as? String == "unsupported_version")
        #expect(err1?["fatal"] as? Bool == true)

        let client2 = try TestUnixClient(socketURL: socketURL)
        try client2.sendJSON(["type": "begin", "id": "too-early"])
        let err2 = try client2.readJSONLine()
        #expect(err2?["type"] as? String == "error")
        #expect(err2?["code"] as? String == "protocol_error")
        #expect(err2?["fatal"] as? Bool == true)
    }

    @Test("Busy lock rejects IPC when hotkey or another IPC client holds the session")
    func busyConcurrencyLock() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let lock = SharedSpeechSessionLock()
        let backend = MockBackend(sessionLock: lock, partialText: nil)
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        // Hold lock as global hotkey.
        let hotkeyToken = try #require(lock.acquireOrReplaceHotkey())
        let clientA = try TestUnixClient(socketURL: socketURL)
        try clientA.sendJSON(["type": "hello", "v": 1])
        #expect(try clientA.readJSONLine()?["type"] as? String == "hello_ok")

        try clientA.sendJSON(["type": "begin", "id": "while-hotkey"])
        let busy1 = try clientA.readJSONLine()
        #expect(busy1?["type"] as? String == "error")
        #expect(busy1?["code"] as? String == "busy")
        #expect(busy1?["fatal"] as? Bool == false)

        // Release hotkey -> clientA can begin cleanly on the same connection.
        #expect(lock.release(hotkeyToken))
        try clientA.sendJSON(["type": "begin", "id": "ipc-1"])
        #expect(try clientA.readJSONLine()?["type"] as? String == "begin_ok")

        // Second IPC client gets busy while clientA is active.
        let clientB = try TestUnixClient(socketURL: socketURL)
        try clientB.sendJSON(["type": "hello", "v": 1])
        #expect(try clientB.readJSONLine()?["type"] as? String == "hello_ok")
        try clientB.sendJSON(["type": "begin", "id": "ipc-2"])
        let busy2 = try clientB.readJSONLine()
        #expect(busy2?["type"] as? String == "error")
        #expect(busy2?["code"] as? String == "busy")

        // Hotkey also cannot preempt clientA.
        #expect(lock.acquireOrReplaceHotkey() == nil)
    }

    @Test("Explicit cancel and socket EOF (mid-stream and mid-finish) release lock and write zero history")
    func cancelAndEOFZeroHistory() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let lock = SharedSpeechSessionLock()
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let backend = MockBackend(
            sessionLock: lock,
            finishStarted: { enteredContinuation.yield(()) },
            blockFinishUntilCancelled: true,
            partialText: nil
        )
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        // 1. Explicit cancel mid-stream.
        let client1 = try TestUnixClient(socketURL: socketURL)
        try client1.sendJSON(["type": "hello", "v": 1])
        _ = try client1.readJSONLine()
        try client1.sendJSON(["type": "begin", "id": "cancel-me", "captureHistory": true])
        #expect(try client1.readJSONLine()?["type"] as? String == "begin_ok")
        try client1.sendAudio(id: "cancel-me", samples: [0.1, 0.2, 0.3, 0.4])
        try client1.sendJSON(["type": "cancel", "id": "cancel-me"])
        let ack = try client1.readJSONLine()
        #expect(ack?["type"] as? String == "cancelled")
        #expect(ack?["id"] as? String == "cancel-me")
        #expect(lock.currentOwner == nil)

        // 2. Abrupt EOF mid-stream (before finish).
        let client2 = try TestUnixClient(socketURL: socketURL)
        try client2.sendJSON(["type": "hello", "v": 1])
        _ = try client2.readJSONLine()
        try client2.sendJSON(["type": "begin", "id": "eof-mid-stream", "captureHistory": true])
        #expect(try client2.readJSONLine()?["type"] as? String == "begin_ok")
        try client2.sendAudio(id: "eof-mid-stream", samples: [0.1, 0.2, 0.3, 0.4])
        client2.close()
        for _ in 0..<200 where lock.currentOwner != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(lock.currentOwner == nil)

        // 3. Immediate follow-up begin on client1, then abrupt EOF deterministically while inside finish().
        try client1.sendJSON(["type": "begin", "id": "eof-mid-finish", "captureHistory": true])
        #expect(try client1.readJSONLine()?["type"] as? String == "begin_ok")
        try client1.sendAudio(id: "eof-mid-finish", samples: [0.2, 0.3, 0.4, 0.5])
        try client1.sendJSON(["type": "finish", "id": "eof-mid-finish"])

        var enteredIterator = enteredStream.makeAsyncIterator()
        _ = await enteredIterator.next()
        client1.close()

        for _ in 0..<200 where lock.currentOwner != nil || !backend.cancelledIDs.contains("eof-mid-finish") {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(lock.currentOwner == nil)
        #expect(backend.histories.isEmpty)
        #expect(backend.cancelledIDs.contains("cancel-me"))
        #expect(backend.cancelledIDs.contains("eof-mid-stream"))
        #expect(backend.cancelledIDs.contains("eof-mid-finish"))
    }

    @Test("Audio limit exceeded aborts session with zero history")
    func limitExceededZeroHistory() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let lock = SharedSpeechSessionLock()
        let backend = MockBackend(sessionLock: lock, partialText: nil)
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL, maxSessionSamples: 8),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        let client = try TestUnixClient(socketURL: socketURL)
        try client.sendJSON(["type": "hello", "v": 1])
        _ = try client.readJSONLine()
        try client.sendJSON(["type": "begin", "id": "too-long", "captureHistory": true])
        #expect(try client.readJSONLine()?["type"] as? String == "begin_ok")
        try client.sendAudio(id: "too-long", samples: [Float](repeating: 0.1, count: 12))
        let err = try client.readJSONLine()
        #expect(err?["type"] as? String == "error")
        #expect(err?["code"] as? String == "limit_exceeded")
        #expect(err?["id"] as? String == "too-long")
        #expect(lock.currentOwner == nil)
        #expect(backend.histories.isEmpty)
        #expect(backend.cancelledIDs.contains("too-long"))
    }

    @Test("Rapid packed begin+cancel never leaks active session or lock")
    func rapidPackedBeginAndCancel() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let lock = SharedSpeechSessionLock()
        let backend = MockBackend(sessionLock: lock, partialText: nil)
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        let client = try TestUnixClient(socketURL: socketURL)
        try client.sendJSON(["type": "hello", "v": 1])
        #expect(try client.readJSONLine()?["type"] as? String == "hello_ok")

        // Send begin + cancel in a SINGLE write() call so readQueue parses both before the worker
        // consumes `begin`.
        var combined = try JSONSerialization.data(
            withJSONObject: ["type": "begin", "id": "fast-cancel", "sampleRate": 16_000, "captureHistory": true],
            options: [.sortedKeys]
        )
        combined.append(0x0A)
        combined.append(try JSONSerialization.data(
            withJSONObject: ["type": "cancel", "id": "fast-cancel"],
            options: [.sortedKeys]
        ))
        combined.append(0x0A)
        try client.sendRaw(combined)

        let reply = try client.readJSONLine()
        #expect(reply?["type"] as? String == "cancelled")
        #expect(reply?["id"] as? String == "fast-cancel")
        #expect(lock.currentOwner == nil)
        #expect(backend.beginCount == 0)

        // Immediately begin another session (even reusing the same ID) — must NOT hit busy.
        try client.sendJSON(["type": "begin", "id": "fast-cancel", "sampleRate": 16_000])
        #expect(try client.readJSONLine()?["type"] as? String == "begin_ok")
        try client.sendJSON(["type": "cancel", "id": "fast-cancel"])
        #expect(try client.readJSONLine()?["type"] as? String == "cancelled")
        #expect(lock.currentOwner == nil)
        #expect(backend.histories.isEmpty)
    }

    @Test("Disconnected clients close server file descriptors without leaking")
    func disconnectedClientsDoNotLeakFDs() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: MockBackend(partialText: nil)
        )
        try server.start()
        defer { server.stop() }

        func openFDCount() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        }

        // Warm up once so Dispatch queues / Swift concurrency pools settle.
        for _ in 0..<2 {
            let warm = try TestUnixClient(socketURL: socketURL)
            try warm.sendJSON(["type": "hello", "v": 1])
            _ = try warm.readJSONLine()
            warm.close()
        }
        try await Task.sleep(for: .milliseconds(100))
        let baseline = openFDCount()

        for _ in 0..<30 {
            let client = try TestUnixClient(socketURL: socketURL)
            try client.sendJSON(["type": "hello", "v": 1])
            #expect(try client.readJSONLine()?["type"] as? String == "hello_ok")
            client.close()
        }

        // Wait for async GCD cancel handlers to close every server-side client FD.
        var after = openFDCount()
        for _ in 0..<100 where after > baseline + 4 {
            try await Task.sleep(for: .milliseconds(20))
            after = openFDCount()
        }
        #expect(after <= baseline + 4, "Expected no FD leak across 30 disconnects (baseline=\(baseline), after=\(after))")
    }

    @Test("Partials emitted concurrently after finish or cancel never reach the wire")
    func noPartialsAfterFinalOrCancel() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let capturedPartial = Mutex<(@Sendable (String) -> Void)?>(nil)
        let backend = MockBackend(
            onEmitPartialClosure: { callback in
                capturedPartial.withLock { $0 = callback }
            },
            partialText: nil
        )
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        let client = try TestUnixClient(socketURL: socketURL)
        try client.sendJSON(["type": "hello", "v": 1])
        _ = try client.readJSONLine()
        try client.sendJSON(["type": "begin", "id": "p-1"])
        #expect(try client.readJSONLine()?["type"] as? String == "begin_ok")
        try client.sendJSON(["type": "finish", "id": "p-1"])
        #expect(try client.readJSONLine()?["type"] as? String == "final")

        // Attempt to emit stale partials after `final`: must be suppressed completely.
        capturedPartial.withLock { $0 }?("stale-after-final")
        try client.sendJSON(["type": "begin", "id": "p-2"])
        let nextMsg = try client.readJSONLine()
        #expect(nextMsg?["type"] as? String == "begin_ok")
        #expect(nextMsg?["id"] as? String == "p-2")

        // Same after `cancel`.
        try client.sendJSON(["type": "cancel", "id": "p-2"])
        #expect(try client.readJSONLine()?["type"] as? String == "cancelled")
        capturedPartial.withLock { $0 }?("stale-after-cancel")
        try client.sendJSON(["type": "begin", "id": "p-3"])
        let nextMsg2 = try client.readJSONLine()
        #expect(nextMsg2?["type"] as? String == "begin_ok")
        #expect(nextMsg2?["id"] as? String == "p-3")
    }

    @Test("Oversized audio pipelined while begin is stalled stays bounded and returns limit_exceeded")
    func boundedAudioBufferingWhenStalled() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let lock = SharedSpeechSessionLock()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        let backend = MockBackend(
            sessionLock: lock,
            beginDelayGate: {
                var it = releaseStream.makeAsyncIterator()
                _ = await it.next()
            },
            partialText: nil
        )
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL, maxSessionSamples: 16),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        let client = try TestUnixClient(socketURL: socketURL)
        try client.sendJSON(["type": "hello", "v": 1])
        _ = try client.readJSONLine()
        try client.sendJSON(["type": "begin", "id": "bounded", "captureHistory": true])

        // Pipeline 8 chunks of 8 samples (64 total > max 16) while beginSession is blocked.
        for _ in 0..<8 {
            try client.sendAudio(id: "bounded", samples: [Float](repeating: 0.25, count: 8))
        }
        releaseCont.yield(())

        let first = try client.readJSONLine()
        #expect(first?["type"] as? String == "begin_ok")
        let err = try client.readJSONLine()
        #expect(err?["type"] as? String == "error")
        #expect(err?["code"] as? String == "limit_exceeded")
        #expect(err?["id"] as? String == "bounded")
        #expect(backend.samples(for: "bounded").count <= 16)
        #expect(backend.histories.isEmpty)
        #expect(lock.currentOwner == nil)
    }

    @Test("Valid socket path near macOS 104-byte sun_path limit binds cleanly with short temp name")
    func nearLimitSocketPathStartsCleanly() throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        // Pad directory so `<dir>/engine.sock` is 98 UTF-8 bytes (< 104, would fail with 21-byte temp name).
        let baseLen = root.path.utf8.count + 1 + "engine.sock".utf8.count
        let padLen = max(1, 98 - baseLen - 1)
        let nestedDir = root.appendingPathComponent(String(repeating: "a", count: padLen), isDirectory: true)
        let socketURL = nestedDir.appendingPathComponent("engine.sock")
        #expect(socketURL.path.utf8.count == 98)

        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: MockBackend(partialText: nil)
        )
        try server.start()
        defer { server.stop() }

        let client = try TestUnixClient(socketURL: socketURL)
        try client.sendJSON(["type": "hello", "v": 1])
        #expect(try client.readJSONLine()?["type"] as? String == "hello_ok")
    }

    @Test("Disconnect right before final write suppresses commitDeliveredResult (zero history)")
    func disconnectBeforeFinalWriteSkipsCommit() async throws {
        let root = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let socketURL = root.appendingPathComponent("engine.sock")
        let lock = SharedSpeechSessionLock()
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        let backend = MockBackend(
            sessionLock: lock,
            finishStarted: { enteredCont.yield(()) },
            finishReleaseGate: {
                var it = releaseStream.makeAsyncIterator()
                _ = await it.next()
            },
            partialText: nil
        )
        let server = SharedSpeechIPCServer(
            configuration: .init(socketURL: socketURL),
            authorizer: StubAuthorizer(result: .success(allowedPeer)),
            backend: backend
        )
        try server.start()
        defer { server.stop() }

        let client = try TestUnixClient(socketURL: socketURL)
        try client.sendJSON(["type": "hello", "v": 1])
        _ = try client.readJSONLine()
        try client.sendJSON(["type": "begin", "id": "drop-before-final", "captureHistory": true])
        #expect(try client.readJSONLine()?["type"] as? String == "begin_ok")
        try client.sendAudio(id: "drop-before-final", samples: [0.1, 0.2, 0.3, 0.4])
        try client.sendJSON(["type": "finish", "id": "drop-before-final"])

        var enteredIt = enteredStream.makeAsyncIterator()
        _ = await enteredIt.next()

        // Client disconnects while finish() is about to return a completed payload.
        client.close()
        try await Task.sleep(for: .milliseconds(50))
        releaseCont.yield(())

        for _ in 0..<100 where lock.currentOwner != nil || !backend.cancelledIDs.contains("drop-before-final") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(lock.currentOwner == nil)
        #expect(backend.histories.isEmpty)
        #expect(backend.cancelledIDs.contains("drop-before-final"))
    }
}
#endif
