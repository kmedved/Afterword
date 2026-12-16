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

public struct SharedSpeechIPCFinalPayload: Equatable, Sendable {
    public var text: String
    public var rawText: String
    public var engine: String
    public var engineID: String
    public var applied: [String]
    public var audioDurationMs: Int
    public var asrMs: Int
    public var pipelineMs: Int

    public init(
        text: String,
        rawText: String,
        engine: String,
        engineID: String,
        applied: [String],
        audioDurationMs: Int,
        asrMs: Int,
        pipelineMs: Int
    ) {
        self.text = text
        self.rawText = rawText
        self.engine = engine
        self.engineID = engineID
        self.applied = applied
        self.audioDurationMs = audioDurationMs
        self.asrMs = asrMs
        self.pipelineMs = pipelineMs
    }
}

/// Active dictation session owned by the backend for one IPC client request.
public protocol SharedSpeechIPCSessionHandle: Sendable {
    var engine: String { get }
    var engineID: String { get }
    func appendAudio(_ samples: [Float])
    func finish() async throws -> SharedSpeechIPCFinalPayload
    /// Idempotent abort: cancels recognition, releases the shared session lock, and writes zero history.
    func cancel() async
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
public final class SharedSpeechIPCServer: @unchecked Sendable {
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
            self.lockURL = lockURL ?? socketURL
                .deletingLastPathComponent()
                .appendingPathComponent(SharedSpeechExport.engineSocketLockFilename, isDirectory: false)
            self.maxSessionSamples = max(1, maxSessionSamples)
            self.maxConcurrentConnections = max(1, maxConcurrentConnections)
        }
    }

    private struct LifecycleState {
        var started = false
        var stopped = false
        var dirFD: Int32 = -1
        var lockFD: Int32 = -1
        var listenFD: Int32 = -1
        var socketDev: dev_t = 0
        var socketIno: ino_t = 0
        var acceptSource: DispatchSourceRead?
        var connections: [UUID: ClientConnection] = [:]
    }

    private let config: Configuration
    private let authorizer: any SharedSpeechPeerAuthorizer
    private let backend: any SharedSpeechIPCBackend
    private let logHandler: @Sendable (String) -> Void
    private let acceptQueue = DispatchQueue(label: "com.kmedved.afterword.shared-speech.accept", qos: .userInitiated)
    private let state = Mutex(LifecycleState())

    public init(
        configuration: Configuration,
        authorizer: any SharedSpeechPeerAuthorizer = MacSharedSpeechPeerAuthorizer(),
        backend: any SharedSpeechIPCBackend,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.config = configuration
        self.authorizer = authorizer
        self.backend = backend
        self.logHandler = log
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        state.withLock { $0.started && !$0.stopped }
    }

    /// Creates the private `0700` directory, acquires `engine.sock.lock`, binds & chmods a temporary
    /// socket to `0600`, atomically renames it to `engine.sock`, and starts accepting connections.
    public func start() throws {
        let alreadyRunning = state.withLock { $0.started && !$0.stopped }
        if alreadyRunning { return }

        let socketDirURL = config.socketURL.deletingLastPathComponent()
        let socketName = config.socketURL.lastPathComponent
        let lockName = config.lockURL.lastPathComponent
        guard !socketName.isEmpty, !socketName.contains("/"),
              !lockName.isEmpty, !lockName.contains("/") else {
            throw SharedSpeechIPCServerError.unsafeExistingPath(config.socketURL.path)
        }

        // Create parent directory if missing, then open with O_NOFOLLOW|O_DIRECTORY to defeat symlinks.
        try FileManager.default.createDirectory(at: socketDirURL, withIntermediateDirectories: true)
        let dirFD = Darwin.open(socketDirURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw SharedSpeechIPCServerError.unsafeDirectory(socketDirURL.path)
        }

        var lockFD: Int32 = -1
        var listenFD: Int32 = -1
        var tempSocketName: String?
        var installed = false
        defer {
            if !installed {
                if listenFD >= 0 { Darwin.close(listenFD) }
                if let tempSocketName { _ = unlinkat(dirFD, tempSocketName, 0) }
                if lockFD >= 0 {
                    _ = flock(lockFD, LOCK_UN)
                    Darwin.close(lockFD)
                }
                Darwin.close(dirFD)
            }
        }

        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == geteuid() else {
            throw SharedSpeechIPCServerError.unsafeDirectory(socketDirURL.path)
        }
        guard fchmod(dirFD, 0o700) == 0 else {
            throw SharedSpeechIPCServerError.posixFailure("fchmod(shared-speech dir)", errno)
        }

        // Single-owner flock prevents a second Afterword instance from replacing a live engine.sock.
        lockFD = openat(dirFD, lockName, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else {
            throw SharedSpeechIPCServerError.posixFailure("openat(\(lockName))", errno)
        }
        var lockStat = stat()
        guard fstat(lockFD, &lockStat) == 0,
              (lockStat.st_mode & S_IFMT) == S_IFREG,
              lockStat.st_uid == geteuid() else {
            throw SharedSpeechIPCServerError.unsafeExistingPath(config.lockURL.path)
        }
        _ = fchmod(lockFD, 0o600)
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                throw SharedSpeechIPCServerError.alreadyOwnedByAnotherProcess
            }
            throw SharedSpeechIPCServerError.posixFailure("flock(\(lockName))", errno)
        }

        // Refuse to overwrite anything at engine.sock that is not a stale Unix socket.
        var existingStat = stat()
        if fstatat(dirFD, socketName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFSOCK else {
                throw SharedSpeechIPCServerError.unsafeExistingPath(config.socketURL.path)
            }
        } else if errno != ENOENT {
            throw SharedSpeechIPCServerError.posixFailure("fstatat(\(socketName))", errno)
        }

        // Bind a unique temporary socket inside the 0700 directory, chmod 0600, listen, then atomically
        // rename onto `engine.sock` so no peer ever observes a looser permission or an ENOENT gap.
        let suffix = String(UInt32.random(in: 0...UInt32.max), radix: 16)
        let candidateName = ".e\(getpid())-\(suffix).sock"
        let tempURL = socketDirURL.appendingPathComponent(candidateName, isDirectory: false)
        let tempPathBytes = Array(tempURL.path.utf8)
        var addr = sockaddr_un()
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard tempPathBytes.count < maxSunPath else {
            throw SharedSpeechIPCServerError.socketPathTooLong(tempPathBytes.count)
        }

        listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            throw SharedSpeechIPCServerError.posixFailure("socket(AF_UNIX)", errno)
        }
        try Self.configureSocketFlags(listenFD, nonBlocking: true)

        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in tempPathBytes.enumerated() {
                buf[index] = byte
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            throw SharedSpeechIPCServerError.posixFailure("bind(\(tempURL.path))", errno)
        }
        tempSocketName = candidateName

        guard Darwin.chmod(tempURL.path, 0o600) == 0 else {
            throw SharedSpeechIPCServerError.posixFailure("chmod(0600)", errno)
        }
        guard Darwin.listen(listenFD, 16) == 0 else {
            throw SharedSpeechIPCServerError.posixFailure("listen", errno)
        }

        var boundStat = stat()
        guard fstatat(dirFD, candidateName, &boundStat, AT_SYMLINK_NOFOLLOW) == 0,
              (boundStat.st_mode & S_IFMT) == S_IFSOCK else {
            throw SharedSpeechIPCServerError.posixFailure("fstatat(temp socket)", errno)
        }
        guard renameat(dirFD, candidateName, dirFD, socketName) == 0 else {
            throw SharedSpeechIPCServerError.posixFailure("renameat(engine.sock)", errno)
        }
        tempSocketName = nil

        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        let closingFD = listenFD
        source.setCancelHandler {
            Darwin.close(closingFD)
        }

        state.withLock { s in
            s.started = true
            s.stopped = false
            s.dirFD = dirFD
            s.lockFD = lockFD
            s.listenFD = listenFD
            s.socketDev = boundStat.st_dev
            s.socketIno = boundStat.st_ino
            s.acceptSource = source
        }
        installed = true
        source.resume()
        logHandler("Shared-speech IPC listening on \(config.socketURL.path)")
    }

    /// Stops accepting new clients, cancels all active sessions (zero history), and unlinks
    /// `engine.sock` only if it still matches the inode created by this server.
    public func stop() {
        let snapshot: (
            acceptSource: DispatchSourceRead?,
            dirFD: Int32,
            lockFD: Int32,
            socketDev: dev_t,
            socketIno: ino_t,
            connections: [ClientConnection]
        ) = state.withLock { s in
            guard s.started && !s.stopped else {
                return (nil, -1, -1, 0, 0, [])
            }
            s.stopped = true
            let out = (
                s.acceptSource,
                s.dirFD,
                s.lockFD,
                s.socketDev,
                s.socketIno,
                Array(s.connections.values)
            )
            s.acceptSource = nil
            s.dirFD = -1
            s.lockFD = -1
            s.listenFD = -1
            s.connections.removeAll()
            return out
        }

        snapshot.acceptSource?.cancel()
        for connection in snapshot.connections {
            connection.forceClose()
        }

        if snapshot.dirFD >= 0 {
            let socketName = config.socketURL.lastPathComponent
            var currentStat = stat()
            if fstatat(snapshot.dirFD, socketName, &currentStat, AT_SYMLINK_NOFOLLOW) == 0,
               (currentStat.st_mode & S_IFMT) == S_IFSOCK,
               currentStat.st_dev == snapshot.socketDev,
               currentStat.st_ino == snapshot.socketIno {
                _ = unlinkat(snapshot.dirFD, socketName, 0)
            }
        }
        if snapshot.lockFD >= 0 {
            _ = flock(snapshot.lockFD, LOCK_UN)
            Darwin.close(snapshot.lockFD)
        }
        if snapshot.dirFD >= 0 {
            Darwin.close(snapshot.dirFD)
        }
    }

    private func acceptPendingConnections() {
        let listenFD = state.withLock { $0.stopped ? -1 : $0.listenFD }
        guard listenFD >= 0 else { return }

        while true {
            var peerAddr = sockaddr_un()
            var peerLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &peerAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &peerLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                if errno == EINTR { continue }
                return
            }

            do {
                try Self.configureSocketFlags(clientFD, nonBlocking: true)
            } catch {
                Darwin.close(clientFD)
                continue
            }

            let overLimit = state.withLock { s in
                s.stopped || s.connections.count >= config.maxConcurrentConnections
            }
            if overLimit {
                Self.writeImmediateAndClose(
                    fd: clientFD,
                    message: .error(id: nil, code: .busy, message: "Too many shared-speech connections", fatal: true)
                )
                continue
            }

            switch authorizer.authorize(fileDescriptor: clientFD) {
            case let .failure(authError):
                logHandler("Shared-speech IPC rejected unauthorized peer: \(authError.localizedDescription)")
                Self.writeImmediateAndClose(
                    fd: clientFD,
                    message: .error(
                        id: nil,
                        code: .unauthorized,
                        message: authError.localizedDescription,
                        fatal: true
                    )
                )
                continue

            case let .success(peer):
                let connectionID = UUID()
                let connection = ClientConnection(
                    id: connectionID,
                    fd: clientFD,
                    peer: peer,
                    backend: backend,
                    maxSessionSamples: config.maxSessionSamples,
                    log: logHandler
                ) { [weak self] closedID in
                    self?.state.withLock { _ = $0.connections.removeValue(forKey: closedID) }
                }
                let registered = state.withLock { s -> Bool in
                    guard !s.stopped else { return false }
                    s.connections[connectionID] = connection
                    return true
                }
                if registered {
                    connection.start()
                } else {
                    connection.forceClose()
                }
            }
        }
    }

    private static func configureSocketFlags(_ fd: Int32, nonBlocking: Bool) throws {
        let fdFlags = fcntl(fd, F_GETFD)
        guard fdFlags >= 0, fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) == 0 else {
            throw SharedSpeechIPCServerError.posixFailure("fcntl(FD_CLOEXEC)", errno)
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        if nonBlocking {
            let statusFlags = fcntl(fd, F_GETFL)
            guard statusFlags >= 0, fcntl(fd, F_SETFL, statusFlags | O_NONBLOCK) == 0 else {
                throw SharedSpeechIPCServerError.posixFailure("fcntl(O_NONBLOCK)", errno)
            }
        }
    }

    private static func writeImmediateAndClose(fd: Int32, message: SharedSpeechIPCServerMessage) {
        if let data = try? message.encodeLine() {
            _ = writeAllNonBlocking(fd: fd, data: data, timeoutMs: 250)
        }
        Darwin.close(fd)
    }

    /// Writes all bytes of `data` to a non-blocking socket with bounded `poll(POLLOUT)` backpressure.
    @discardableResult
    fileprivate static func writeAllNonBlocking(fd: Int32, data: Data, timeoutMs: Int32 = 1_000) -> Bool {
        guard fd >= 0, !data.isEmpty else { return fd >= 0 }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                if written < 0 && errno == EINTR { continue }
                if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = Darwin.poll(&pfd, 1, timeoutMs)
                    if ready > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                        continue
                    }
                    return false
                }
                return false
            }
            return true
        }
    }
}

// MARK: - Per-Connection State Machine

private final class ClientConnection: @unchecked Sendable {
    private enum SessionPhase {
        case starting
        case streaming
        case finishing
    }

    private struct SessionSlot {
        let id: String
        var phase: SessionPhase
        var handle: (any SharedSpeechIPCSessionHandle)?
        var receivedSamples: Int
        var finishTask: Task<Void, Never>?
    }

    private struct State {
        var closed = false
        var handshakeComplete = false
        var session: SessionSlot?
        var cancelledIDs: Set<String> = []
        var pendingCancelTasks: [String: Task<Void, Never>] = [:]
        var rejectedBeginIDs: Set<String> = []
        var readSource: DispatchSourceRead?
    }

    private enum InboundCommand: Sendable {
        case hello(v: Int, client: String?, clientVersion: String?)
        case begin(SharedSpeechIPCBeginRequest)
        case audio(id: String, samples: [Float])
        case finish(id: String)
        case cancel(id: String)
    }

    let id: UUID
    private let peer: SharedSpeechPeerIdentity
    private let backend: any SharedSpeechIPCBackend
    private let maxSessionSamples: Int
    private let logHandler: @Sendable (String) -> Void
    private let onClosed: @Sendable (UUID) -> Void
    private let readQueue: DispatchQueue
    /// Protects the file descriptor against concurrent writes and close/reuse races.
    private let fdLock: Mutex<Int32>
    private let state = Mutex(State())
    private var parser = SharedSpeechIPCStreamParser()
    private let commandContinuation: AsyncStream<InboundCommand>.Continuation
    private var workerTask: Task<Void, Never>?

    init(
        id: UUID,
        fd: Int32,
        peer: SharedSpeechPeerIdentity,
        backend: any SharedSpeechIPCBackend,
        maxSessionSamples: Int,
        log: @escaping @Sendable (String) -> Void,
        onClosed: @escaping @Sendable (UUID) -> Void
    ) {
        self.id = id
        self.fdLock = Mutex(fd)
        self.peer = peer
        self.backend = backend
        self.maxSessionSamples = maxSessionSamples
        self.logHandler = log
        self.onClosed = onClosed
        self.readQueue = DispatchQueue(label: "com.kmedved.afterword.shared-speech.conn.\(id.uuidString.prefix(8))", qos: .userInitiated)
        let (stream, continuation) = AsyncStream<InboundCommand>.makeStream()
        self.commandContinuation = continuation
        self.workerTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await command in stream {
                guard let self else { break }
                await self.process(command)
            }
        }
    }

    func start() {
        let fd = fdLock.withLock { $0 }
        guard fd >= 0 else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQueue)
        source.setEventHandler { [weak self] in
            self?.drainReadableBytes()
        }
        source.setCancelHandler { [weak self] in
            self?.closeFileDescriptorOnce()
        }
        let shouldResume = state.withLock { s -> Bool in
            guard !s.closed else { return false }
            s.readSource = source
            return true
        }
        if shouldResume {
            source.resume()
        } else {
            source.cancel()
        }
    }

    func forceClose() {
        shutdown(sendFinalError: nil)
    }

    private func drainReadableBytes() {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let fd = fdLock.withLock { $0 }
            guard fd >= 0 else { return }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                let chunk = Data(buffer[0..<count])
                do {
                    let events = try parser.feed(chunk)
                    for event in events {
                        dispatchParsedEvent(event)
                    }
                } catch let parseError as SharedSpeechIPCParseError {
                    let reason: String = switch parseError {
                    case .lineTooLong: "Control message exceeded maximum line length"
                    case let .malformedJSON(detail): "Malformed JSON (\(detail))"
                    case let .unknownMessageType(type): "Unknown message type '\(type)'"
                    case let .invalidField(field): "Invalid field '\(field)'"
                    case let .invalidAudioByteCount(bytes): "Invalid audio byte count \(bytes)"
                    }
                    shutdown(sendFinalError: .error(id: nil, code: .protocolError, message: reason, fatal: true))
                    return
                } catch {
                    shutdown(sendFinalError: .error(id: nil, code: .protocolError, message: error.localizedDescription, fatal: true))
                    return
                }
                continue
            }
            if count == 0 {
                // Peer closed socket (EOF): immediately abort any active session with zero history.
                shutdown(sendFinalError: nil)
                return
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            shutdown(sendFinalError: nil)
            return
        }
    }

    private func dispatchParsedEvent(_ event: SharedSpeechIPCStreamEvent) {
        switch event {
        case let .message(message):
            switch message {
            case let .hello(v, client, clientVersion):
                commandContinuation.yield(.hello(v: v, client: client, clientVersion: clientVersion))
            case let .begin(request):
                commandContinuation.yield(.begin(request))
            case let .finish(id):
                commandContinuation.yield(.finish(id: id))
            case let .cancel(id):
                // Signal cancellation immediately even if begin() or finish() is currently awaiting async work.
                markSessionCancelledOutOfBand(id: id)
                commandContinuation.yield(.cancel(id: id))
            case .audioHeader:
                break
            }
        case let .audioChunk(id, samples):
            commandContinuation.yield(.audio(id: id, samples: samples))
        }
    }

    private func markSessionCancelledOutOfBand(id: String) {
        let toCancel: (handle: (any SharedSpeechIPCSessionHandle)?, finishTask: Task<Void, Never>?) = state.withLock { s in
            s.cancelledIDs.insert(id)
            guard let session = s.session, session.id == id else {
                return (nil, nil)
            }
            s.session = nil
            return (session.handle, session.finishTask)
        }
        toCancel.finishTask?.cancel()
        if let handle = toCancel.handle {
            let cancelTask = Task.detached(priority: .userInitiated) {
                await handle.cancel()
            }
            state.withLock { s in
                s.pendingCancelTasks[id] = cancelTask
            }
        }
    }

    private func process(_ command: InboundCommand) async {
        guard !state.withLock({ $0.closed }) else { return }

        switch command {
        case let .hello(v, _, _):
            guard v == SharedSpeechIPCProtocol.version else {
                shutdown(sendFinalError: .error(
                    id: nil,
                    code: .unsupportedVersion,
                    message: "Unsupported protocol version \(v); expected \(SharedSpeechIPCProtocol.version)",
                    fatal: true
                ))
                return
            }
            let info = await backend.engineInfo()
            guard !state.withLock({ $0.closed }) else { return }
            state.withLock { $0.handshakeComplete = true }
            send(.helloOK(v: SharedSpeechIPCProtocol.version, info: info))

        case let .begin(request):
            guard state.withLock({ $0.handshakeComplete }) else {
                shutdown(sendFinalError: .error(
                    id: request.id,
                    code: .protocolError,
                    message: "Must complete hello handshake before begin",
                    fatal: true
                ))
                return
            }
            guard request.sampleRate == SharedSpeechIPCProtocol.expectedSampleRate else {
                _ = state.withLock { $0.rejectedBeginIDs.insert(request.id) }
                send(.error(
                    id: request.id,
                    code: .protocolError,
                    message: "Unsupported sampleRate \(request.sampleRate); expected \(SharedSpeechIPCProtocol.expectedSampleRate)",
                    fatal: false
                ))
                return
            }
            let reserved = state.withLock { s -> Bool in
                guard !s.closed, s.session == nil else { return false }
                s.cancelledIDs.remove(request.id)
                s.rejectedBeginIDs.remove(request.id)
                s.session = SessionSlot(id: request.id, phase: .starting, handle: nil, receivedSamples: 0, finishTask: nil)
                return true
            }
            guard reserved else {
                _ = state.withLock { $0.rejectedBeginIDs.insert(request.id) }
                send(.error(id: request.id, code: .busy, message: "A session is already active on this connection", fatal: false))
                return
            }

            let sessionID = request.id
            do {
                let handle = try await backend.beginSession(request: request, peer: peer) { [weak self] partialText in
                    self?.emitPartial(id: sessionID, text: partialText)
                }
                let attached = state.withLock { s -> Bool in
                    guard !s.closed, !s.cancelledIDs.contains(sessionID),
                          var current = s.session, current.id == sessionID, current.phase == .starting else {
                        return false
                    }
                    current.phase = .streaming
                    current.handle = handle
                    s.session = current
                    return true
                }
                if attached {
                    send(.beginOK(id: sessionID, engine: handle.engine, engineID: handle.engineID))
                } else {
                    await handle.cancel()
                }
            } catch let backendError as SharedSpeechIPCBackendError {
                state.withLock { s in
                    if s.session?.id == sessionID { s.session = nil }
                    s.rejectedBeginIDs.insert(sessionID)
                }
                send(.error(id: sessionID, code: backendError.errorCode, message: backendError.message, fatal: false))
            } catch {
                state.withLock { s in
                    if s.session?.id == sessionID { s.session = nil }
                    s.rejectedBeginIDs.insert(sessionID)
                }
                send(.error(id: sessionID, code: .transcriptionFailed, message: error.localizedDescription, fatal: false))
            }

        case let .audio(id, samples):
            enum AudioAction {
                case append(any SharedSpeechIPCSessionHandle)
                case limitExceeded(any SharedSpeechIPCSessionHandle)
                case ignore
                case protocolError(String)
            }
            let action: AudioAction = state.withLock { s in
                if s.closed || s.cancelledIDs.contains(id) || s.rejectedBeginIDs.contains(id) {
                    return .ignore
                }
                guard var current = s.session, current.id == id, current.phase == .streaming, let handle = current.handle else {
                    return .protocolError("Received audio for inactive session '\(id)'")
                }
                if current.receivedSamples + samples.count > maxSessionSamples {
                    s.session = nil
                    s.cancelledIDs.insert(id)
                    return .limitExceeded(handle)
                }
                current.receivedSamples += samples.count
                s.session = current
                return .append(handle)
            }
            switch action {
            case let .append(handle):
                handle.appendAudio(samples)
            case let .limitExceeded(handle):
                await handle.cancel()
                send(.error(
                    id: id,
                    code: .limitExceeded,
                    message: "Audio exceeded maximum duration of \(Int(MacDictationPreferences.maxUtteranceSeconds)) seconds",
                    fatal: false
                ))
            case .ignore:
                break
            case let .protocolError(reason):
                send(.error(id: id, code: .protocolError, message: reason, fatal: false))
            }

        case let .finish(id):
            enum FinishAction {
                case run(any SharedSpeechIPCSessionHandle)
                case ignore
                case protocolError(String)
            }
            let action: FinishAction = state.withLock { s in
                if s.closed || s.cancelledIDs.contains(id) || s.rejectedBeginIDs.contains(id) {
                    return .ignore
                }
                guard var current = s.session, current.id == id, current.phase == .streaming, let handle = current.handle else {
                    return .protocolError("Received finish for inactive session '\(id)'")
                }
                current.phase = .finishing
                s.session = current
                return .run(handle)
            }
            switch action {
            case .ignore:
                return
            case let .protocolError(reason):
                send(.error(id: id, code: .protocolError, message: reason, fatal: false))
                return
            case let .run(handle):
                // Run finish asynchronously in a cancellable task so an arriving cancel or socket EOF
                // can abort it immediately without waiting behind the command loop.
                let task = Task.detached(priority: .userInitiated) { [weak self] in
                    guard let self else {
                        await handle.cancel()
                        return
                    }
                    do {
                        let payload = try await handle.finish()
                        let stillValid = self.state.withLock { s -> Bool in
                            guard !s.closed, !s.cancelledIDs.contains(id),
                                  let current = s.session, current.id == id, current.phase == .finishing else {
                                return false
                            }
                            s.session = nil
                            return true
                        }
                        guard stillValid, !Task.isCancelled else {
                            await handle.cancel()
                            return
                        }
                        self.send(.final(SharedSpeechIPCFinalResponse(
                            id: id,
                            text: payload.text,
                            rawText: payload.rawText,
                            engine: payload.engine,
                            engineID: payload.engineID,
                            applied: payload.applied,
                            audioDurationMs: payload.audioDurationMs,
                            asrMs: payload.asrMs,
                            pipelineMs: payload.pipelineMs
                        )))
                    } catch is CancellationError {
                        await handle.cancel()
                    } catch let backendError as SharedSpeechIPCBackendError {
                        let stillValid = self.state.withLock { s -> Bool in
                            guard !s.closed, !s.cancelledIDs.contains(id), s.session?.id == id else { return false }
                            s.session = nil
                            return true
                        }
                        await handle.cancel()
                        if stillValid {
                            self.send(.error(id: id, code: backendError.errorCode, message: backendError.message, fatal: false))
                        }
                    } catch {
                        let stillValid = self.state.withLock { s -> Bool in
                            guard !s.closed, !s.cancelledIDs.contains(id), s.session?.id == id else { return false }
                            s.session = nil
                            return true
                        }
                        await handle.cancel()
                        if stillValid {
                            self.send(.error(id: id, code: .transcriptionFailed, message: error.localizedDescription, fatal: false))
                        }
                    }
                }
                let stored = state.withLock { s -> Bool in
                    guard !s.closed, !s.cancelledIDs.contains(id),
                          var current = s.session, current.id == id, current.phase == .finishing else {
                        return false
                    }
                    current.finishTask = task
                    s.session = current
                    return true
                }
                if !stored {
                    task.cancel()
                }
            }

        case let .cancel(id):
            // Wait for any out-of-band handle cancellation to release the shared session lock before
            // acknowledging `cancelled`, so an immediate follow-up `begin` never hits a transient `busy`.
            if let cancelTask = state.withLock({ $0.pendingCancelTasks.removeValue(forKey: id) }) {
                await cancelTask.value
            }
            guard !state.withLock({ $0.closed }) else { return }
            send(.cancelled(id: id))
        }
    }

    private func emitPartial(id: String, text: String) {
        guard !text.isEmpty else { return }
        let mayEmit = state.withLock { s in
            !s.closed && !s.cancelledIDs.contains(id) && s.session?.id == id && s.session?.phase == .streaming
        }
        guard mayEmit else { return }
        send(.partial(id: id, text: text))
    }

    private func send(_ message: SharedSpeechIPCServerMessage) {
        guard let data = try? message.encodeLine() else { return }
        let ok = fdLock.withLock { fd -> Bool in
            guard fd >= 0 else { return false }
            return SharedSpeechIPCServer.writeAllNonBlocking(fd: fd, data: data)
        }
        if !ok {
            shutdown(sendFinalError: nil)
        }
    }

    private func shutdown(sendFinalError: SharedSpeechIPCServerMessage?) {
        let teardown: (
            first: Bool,
            source: DispatchSourceRead?,
            handle: (any SharedSpeechIPCSessionHandle)?,
            finishTask: Task<Void, Never>?
        ) = state.withLock { s in
            guard !s.closed else { return (false, nil, nil, nil) }
            s.closed = true
            let source = s.readSource
            s.readSource = nil
            let active = s.session
            s.session = nil
            return (true, source, active?.handle, active?.finishTask)
        }
        guard teardown.first else { return }

        teardown.finishTask?.cancel()
        commandContinuation.finish()
        workerTask?.cancel()
        workerTask = nil

        if let sendFinalError, let data = try? sendFinalError.encodeLine() {
            fdLock.withLock { fd in
                if fd >= 0 {
                    _ = SharedSpeechIPCServer.writeAllNonBlocking(fd: fd, data: data, timeoutMs: 250)
                }
            }
        }

        if let handle = teardown.handle {
            Task.detached(priority: .userInitiated) {
                await handle.cancel()
            }
        }

        if let source = teardown.source {
            // Cancel handler closes the FD once GCD confirms no read handler is running.
            source.cancel()
        } else {
            closeFileDescriptorOnce()
        }
        onClosed(id)
    }

    private func closeFileDescriptorOnce() {
        fdLock.withLock { fd in
            guard fd >= 0 else { return }
            Darwin.close(fd)
            fd = -1
        }
    }
}
#endif
