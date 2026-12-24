#if os(macOS)
import Darwin
import Dispatch
import Foundation
import Synchronization

public enum SharedSpeechIPCBackendError: Error, Equatable, Sendable {
    case busy(String)
    case engineUnavailable(String)
    case transcriptionFailed(String)

    public var errorCode: SharedSpeechIPCErrorCode {
        switch self {
        case .busy: return .busy
        case .engineUnavailable: return .engineUnavailable
        case .transcriptionFailed: return .transcriptionFailed
        }
    }

    public var message: String {
        switch self {
        case .busy(let text), .engineUnavailable(let text), .transcriptionFailed(let text):
            return text
        }
    }
}

/// Active dictation session owned by the backend for one IPC client request.
public protocol SharedSpeechIPCSessionHandle: Sendable {
    var engine: String { get }
    var engineID: String { get }
    func appendAudio(_ samples: [Float])
    /// Runs recognition and optional pipeline without persisting history/training yet.
    func finish() async throws -> SharedSpeechIPCFinalPayload
    /// Persists history/training ONLY after the server has verified the session was not
    /// cancelled/disconnected and successfully wrote the `final` frame to the client socket.
    func commitDeliveredResult() async
    /// Idempotent abort: cancels recognition, releases the shared session lock, and writes zero history.
    func cancel() async
}

public extension SharedSpeechIPCSessionHandle {
    func commitDeliveredResult() async {}
}

/// Connects `SharedSpeechIPCServer` to Afterword's dictation engine, pipeline, and lock.
public protocol SharedSpeechIPCBackend: Sendable {
    func engineInfo() async -> SharedSpeechIPCEngineInfo
    func beginSession(
        request: SharedSpeechIPCBeginRequest,
        peer: SharedSpeechPeerIdentity,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any SharedSpeechIPCSessionHandle
}

public enum SharedSpeechIPCServerError: Error, Equatable, Sendable, LocalizedError {
    case alreadyOwnedByAnotherProcess
    case unsafeDirectory(String)
    case unsafeExistingPath(String)
    case socketPathTooLong(Int)
    case posixFailure(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .alreadyOwnedByAnotherProcess:
            return "Shared-speech socket is already owned by another Afterword process"
        case let .unsafeDirectory(path):
            return "Refused unsafe shared-speech directory at \(path)"
        case let .unsafeExistingPath(path):
            return "Refused non-socket path at \(path)"
        case let .socketPathTooLong(length):
            return "Unix socket path exceeds macOS limit (\(length) bytes)"
        case let .posixFailure(op, code):
            return "\(op) failed: \(String(cString: strerror(code))) (errno \(code))"
        }
    }
}

/// Private `0600` Unix-domain socket server (`engine.sock`) implementing the v1 NDJSON + Float32LE
/// PCM shared-speech protocol.
public final class SharedSpeechIPCServer: Sendable {
    public struct Configuration: Sendable {
        public var socketURL: URL
        public var lockURL: URL
        public var maxSessionSamples: Int
        public var maxConcurrentConnections: Int

        public init(
            socketURL: URL,
            lockURL: URL? = nil,
            maxSessionSamples: Int = SharedSpeechIPCProtocol.maxSessionSamples,
            maxConcurrentConnections: Int = 16
        ) {
            self.socketURL = socketURL
            self.lockURL = lockURL ?? socketURL.deletingLastPathComponent()
                .appendingPathComponent(SharedSpeechExport.engineSocketLockFilename, isDirectory: false)
            self.maxSessionSamples = maxSessionSamples
            self.maxConcurrentConnections = maxConcurrentConnections
        }
    }

    private struct State {
        var socket: PrivateUnixSocket?
        var connections: [UUID: ClientConnection] = [:]
        /// Counts the stops, so a client let in by an earlier listener never joins a stopped or restarted server.
        var generation = 0
    }

    private let config: Configuration
    private let authorizer: any SharedSpeechPeerAuthorizer
    private let backend: any SharedSpeechIPCBackend
    private let log: @Sendable (String) -> Void
    private let state = Mutex(State())

    public init(
        configuration: Configuration,
        authorizer: any SharedSpeechPeerAuthorizer = MacSharedSpeechPeerAuthorizer(),
        backend: any SharedSpeechIPCBackend,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        config = configuration
        self.authorizer = authorizer
        self.backend = backend
        self.log = log
    }

    deinit { stop() }

    public var isRunning: Bool { state.withLock { $0.socket != nil } }

    public func start() throws {
        let (isRunning, generation) = state.withLock { ($0.socket != nil, $0.generation) }
        guard !isRunning else { return }
        do {
            let socket = try PrivateUnixSocket(socketURL: config.socketURL, lockURL: config.lockURL) { [weak self] fd in
                if let self { self.accept(fd, generation: generation) } else { close(fd) }
            }
            state.withLock { if $0.generation == generation { $0.socket = socket } }
        } catch let failure as PrivateUnixSocket.Failure {
            throw switch failure {
            case .alreadyOwned: SharedSpeechIPCServerError.alreadyOwnedByAnotherProcess
            case .unsafeDirectory(let path): SharedSpeechIPCServerError.unsafeDirectory(path)
            case .unsafePath(let path): SharedSpeechIPCServerError.unsafeExistingPath(path)
            case .pathTooLong(let length): SharedSpeechIPCServerError.socketPathTooLong(length)
            case .posix(let step, let code): SharedSpeechIPCServerError.posixFailure(step, code)
            }
        }
        log("Shared-speech IPC listening on \(config.socketURL.path)")
    }

    /// Stops accepting clients and cancels every active session (nothing is saved for them).
    public func stop() {
        let (socket, connections) = state.withLock { state in
            defer { state = State(generation: state.generation + 1) }
            return (state.socket, Array(state.connections.values))
        }
        socket?.stop()
        for connection in connections { Task { await connection.close() } }
    }

    private func accept(_ fd: Int32, generation: Int) {
        func refuse(_ code: SharedSpeechIPCErrorCode, _ message: String) {
            if let line = try? SharedSpeechIPCServerMessage.error(id: nil, code: code, message: message, fatal: true).encodeLine() {
                _ = PrivateUnixSocket.write(line, to: fd, timeoutMs: 250)
            }
            Darwin.close(fd)
        }
        guard state.withLock({ $0.connections.count < config.maxConcurrentConnections }) else {
            return refuse(.busy, "Too many shared-speech connections")
        }
        switch authorizer.authorize(fileDescriptor: fd) {
        case .failure(let error):
            log("Shared-speech IPC rejected unauthorized peer: \(error.localizedDescription)")
            refuse(.unauthorized, error.localizedDescription)
        case .success(let peer):
            let id = UUID()
            let connection = state.withLock { state -> ClientConnection? in
                guard state.generation == generation else { return nil } // stopped while the peer was checked
                let connection = ClientConnection(fd: fd, peer: peer, backend: backend, maxSamples: config.maxSessionSamples) { [weak self] in
                    self?.state.withLock { _ = $0.connections.removeValue(forKey: id) }
                }
                state.connections[id] = connection
                return connection
            }
            if let connection { connection.start() } else { Darwin.close(fd) }
        }
    }
}

/// One client. The actor is the only writer to the socket and the only owner of the session, so a session
/// that ended (cancelled, over the limit, disconnected) can never write, save, or hold the shared lock.
private actor ClientConnection {
    private final class Session {
        let id: String
        var handle: (any SharedSpeechIPCSessionHandle)?
        /// Audio that arrived while the backend was still starting.
        var waiting: [[Float]] = []
        var samples = 0
        var isOverLimit = false
        var starting: Task<Void, Never>?
        var finishing: Task<Void, Never>?
        var partials: AsyncStream<String>.Continuation?

        init(id: String) { self.id = id }
    }

    private let fd: Int32
    private let peer: SharedSpeechPeerIdentity
    private let backend: any SharedSpeechIPCBackend
    private let maxSamples: Int
    private let onClosed: @Sendable () -> Void
    private let source: any DispatchSourceRead
    private var isClosed = false
    private var saidHello = false
    /// A stream never ends on its own, and its reader would keep the ended session and its audio.
    private var session: Session? { didSet { if oldValue !== session { oldValue?.partials?.finish() } } }
    /// IDs whose session ended early: their audio still on the way is ignored, not an error.
    private var ended: Set<String> = []
    /// The last cancelled session letting go; the next `begin` waits for it, so it never finds the engine busy.
    private var teardown: Task<Void, Never>?

    init(fd: Int32, peer: SharedSpeechPeerIdentity, backend: any SharedSpeechIPCBackend, maxSamples: Int, onClosed: @escaping @Sendable () -> Void) {
        self.fd = fd
        self.peer = peer
        self.backend = backend
        self.maxSamples = maxSamples
        self.onClosed = onClosed
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "com.kmedved.afterword.shared-speech.read", qos: .userInitiated))
    }

    nonisolated func start() {
        let (received, feed) = AsyncStream<[SharedSpeechIPCStreamEvent]>.makeStream()
        let parser = Mutex(SharedSpeechIPCStreamParser())
        let invalid = Mutex<String?>(nil)
        let fd = fd
        // Cancelled at once when the client is gone or sends nonsense: it would fire without pause until then.
        source.setEventHandler { [source] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 {
                    do {
                        let events = try parser.withLock { try $0.feed(Data(buffer[..<count])) }
                        if !events.isEmpty { feed.yield(events) }
                    } catch {
                        invalid.withLock { $0 = "Invalid message (\(error))" }
                        return source.cancel()
                    }
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    if count == 0 || errno != EAGAIN { source.cancel() }
                    return
                }
            }
        }
        source.setCancelHandler {
            feed.finish()
            Task {
                if let reason = invalid.withLock({ $0 }) { await self.fail(.protocolError, reason) }
                await self.close()
                Darwin.close(fd) // only now: until it is closed, the actor may be writing to it
            }
        }
        source.resume()
        Task { for await events in received { await receive(events) } }
    }

    /// Ends the session without saving anything, and the connection.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        endSession()
        source.cancel()
        onClosed()
    }

    private func receive(_ events: [SharedSpeechIPCStreamEvent]) async {
        for event in events where !isClosed {
            switch event {
            case .audioChunk(let id, let samples): audio(samples, for: id)
            case .message(.hello(let version, _, _)): await hello(version)
            case .message(.begin(let request)): begin(request)
            case .message(.finish(let id)): finish(id)
            case .message(.cancel(let id)): cancel(id)
            case .message(.audioHeader): break
            }
        }
    }

    private func hello(_ version: Int) async {
        guard version == SharedSpeechIPCProtocol.version else {
            return fail(.unsupportedVersion, "Unsupported protocol version \(version); expected \(SharedSpeechIPCProtocol.version)")
        }
        let info = await backend.engineInfo()
        saidHello = true
        send(.helloOK(v: version, info: info))
    }

    private func begin(_ request: SharedSpeechIPCBeginRequest) {
        guard saidHello else { return fail(.protocolError, "Must complete hello handshake before begin") }
        guard request.sampleRate == SharedSpeechIPCProtocol.expectedSampleRate else {
            return reject(request.id, .protocolError, "Unsupported sampleRate \(request.sampleRate); expected \(SharedSpeechIPCProtocol.expectedSampleRate)")
        }
        guard session == nil else { return reject(request.id, .busy, "A session is already active on this connection") }
        let session = Session(id: request.id)
        self.session = session
        ended.remove(request.id)
        let previous = teardown
        session.starting = Task {
            await previous?.value
            guard self.session === session else { return }
            let (partials, emit) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            session.partials = emit
            do {
                let handle = try await backend.beginSession(request: request, peer: peer) { emit.yield($0) }
                session.handle = handle
                guard self.session === session else { return await handle.cancel() }
                send(.beginOK(id: session.id, engine: handle.engine, engineID: handle.engineID))
                session.waiting.forEach(handle.appendAudio)
                session.waiting = []
                if session.isOverLimit { overLimit(session) }
                Task { for await text in partials { partial(text, for: session) } }
            } catch {
                guard self.session === session else { return }
                self.session = nil
                let failure = error as? SharedSpeechIPCBackendError
                reject(session.id, failure?.errorCode ?? .transcriptionFailed, failure?.message ?? error.localizedDescription)
            }
        }
    }

    private func audio(_ samples: [Float], for id: String) {
        guard let session, session.id == id, session.finishing == nil else {
            if !ended.contains(id) { send(.error(id: id, code: .protocolError, message: "Received audio for inactive session '\(id)'", fatal: false)) }
            return
        }
        guard !session.isOverLimit else { return }
        session.samples += samples.count
        if session.samples > maxSamples {
            session.isOverLimit = true
            if session.handle != nil { overLimit(session) }
        } else if let handle = session.handle {
            handle.appendAudio(samples)
        } else {
            session.waiting.append(samples)
        }
    }

    private func overLimit(_ session: Session) {
        ended.insert(session.id)
        endSession(then: .error(id: session.id, code: .limitExceeded, message: "Audio exceeded maximum duration of \(Int(MacDictationPreferences.maxUtteranceSeconds)) seconds", fatal: false))
    }

    private func partial(_ text: String, for session: Session) {
        if self.session === session, session.finishing == nil, !text.isEmpty { send(.partial(id: session.id, text: text)) }
    }

    private func finish(_ id: String) {
        guard let session, session.id == id, session.finishing == nil else {
            if !ended.contains(id) { send(.error(id: id, code: .protocolError, message: "Received finish for inactive session '\(id)'", fatal: false)) }
            return
        }
        session.finishing = Task {
            await session.starting?.value
            guard self.session === session, let handle = session.handle else { return }
            do {
                let payload = try await handle.finish()
                guard self.session === session else { return await handle.cancel() }
                self.session = nil
                // Saved only once the client really has the text.
                if send(.final(id: id, payload)) { await handle.commitDeliveredResult() } else { await handle.cancel() }
            } catch {
                await handle.cancel()
                guard self.session === session, !(error is CancellationError) else { return }
                self.session = nil
                let failure = error as? SharedSpeechIPCBackendError
                send(.error(id: id, code: failure?.errorCode ?? .transcriptionFailed, message: failure?.message ?? error.localizedDescription, fatal: false))
            }
        }
    }

    private func cancel(_ id: String) {
        ended.insert(id)
        if session?.id == id { endSession(then: .cancelled(id: id)) } else { send(.cancelled(id: id)) }
    }

    /// Lets go of the session at once and answers when the backend has.
    private func endSession(then reply: SharedSpeechIPCServerMessage? = nil) {
        guard let session else { return }
        self.session = nil
        session.finishing?.cancel()
        teardown = Task {
            await session.handle?.cancel()
            if session.handle == nil { await session.starting?.value }
            if let reply { send(reply) }
        }
    }

    private func reject(_ id: String, _ code: SharedSpeechIPCErrorCode, _ message: String) {
        if session?.id != id { ended.insert(id) }
        send(.error(id: id, code: code, message: message, fatal: false))
    }

    private func fail(_ code: SharedSpeechIPCErrorCode, _ message: String) {
        send(.error(id: nil, code: code, message: message, fatal: true))
        close()
    }

    @discardableResult
    private func send(_ message: SharedSpeechIPCServerMessage) -> Bool {
        guard !isClosed, let line = try? message.encodeLine() else { return false }
        if PrivateUnixSocket.write(line, to: fd) { return true }
        close()
        return false
    }
}
#endif
