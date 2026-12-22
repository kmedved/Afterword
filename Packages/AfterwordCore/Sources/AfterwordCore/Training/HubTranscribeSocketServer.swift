#if os(macOS) && !AFTERWORD_DISTRIBUTION
import Darwin
import Foundation

/// Local same-UID Unix-domain socket (`~/Library/Application Support/Afterword/shared-speech/hub-transcribe.sock`)
/// bridging `scripts/training-pull.py serve-http` (`POST /v1/transcribe`) to Afterword-Mac's warm
/// Cohere 2.0 (2B) recognizer without weakening `engine.sock`'s Apple-signed peer authorizer.
///
/// Protocol (one request per connection):
/// - Request line (UTF-8 JSON + `\n`, ≤ 4 KiB):
///   - `{"v":1,"op":"warm"}\n` → calls `onWarm()` and replies `{"ok":true}\n`.
///   - `{"v":1,"sampleRate":16000,"bytes":<N>,"locale":"en-US"}\n` followed by `<N>` raw bytes of
///     little-endian `Int16` mono 16 kHz PCM → calls `onTranscribe(samples, locale)` and replies
///     with one JSON line (`{"ok":true,"text":...,"engine":...,"asrMs":...,"audioMs":...}\n` or
///     `{"ok":false,"code":...,"error":...}\n`).
public final class HubTranscribeSocketServer: @unchecked Sendable {
    public enum Response: Sendable, Equatable {
        case ok(text: String, engine: String, asrMs: Int, audioMs: Int)
        case error(code: String, message: String)
    }

    public typealias TranscribeHandler = @Sendable (_ samples: [Float], _ locale: Locale?) async -> Response
    public typealias WarmHandler = @Sendable () async -> Void

    public static let defaultSocketFileName = "hub-transcribe.sock"
    public static let maxHeaderBytes = 4_096
    public static let maxPCMBytes = HubTranscriptionClient.maxPCMBytes

    private struct RequestHeader: Decodable {
        var v: Int
        var op: String?
        var sampleRate: Int?
        var bytes: Int?
        var locale: String?
    }

    private struct OKWire: Encodable {
        let ok = true
        let text: String
        let engine: String
        let asrMs: Int
        let audioMs: Int
    }

    private struct WarmOKWire: Encodable {
        let ok = true
    }

    private struct ErrorWire: Encodable {
        let ok = false
        let code: String
        let error: String
    }

    private let socketURL: URL
    private let onWarm: WarmHandler
    private let onTranscribe: TranscribeHandler
    private let log: @Sendable (String) -> Void
    private let acceptQueue = DispatchQueue(label: "com.kmedved.afterword.hub-transcribe.accept", qos: .userInitiated)
    private let lock = NSLock()
    private var lockFD: Int32 = -1
    private var listenFD: Int32 = -1
    private var running = false

    public init(
        socketURL: URL,
        onWarm: @escaping WarmHandler = {},
        onTranscribe: @escaping TranscribeHandler,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.socketURL = socketURL
        self.onWarm = onWarm
        self.onTranscribe = onTranscribe
        self.log = log
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.withLock { running }
    }

    public func start() throws {
        try lock.withLock {
            guard !running else { return }
            let dir = socketURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

            // Hold an exclusive non-blocking flock before unlinking so a second instance can never
            // steal or delete the running owner's socket.
            let lockPath = socketURL.path + ".lock"
            let lfd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard lfd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard flock(lfd, LOCK_EX | LOCK_NB) == 0 else {
                let err = errno
                Darwin.close(lfd)
                throw POSIXError(err == EWOULDBLOCK ? .EADDRINUSE : (POSIXErrorCode(rawValue: err) ?? .EADDRINUSE))
            }

            unlink(socketURL.path)

            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                let err = errno
                Darwin.close(lfd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            var nosigpipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketURL.path.utf8)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            guard pathBytes.count < maxLen else {
                Darwin.close(fd)
                Darwin.close(lfd)
                throw POSIXError(.ENAMETOOLONG)
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dest in
                    for (i, byte) in pathBytes.enumerated() {
                        dest[i] = byte
                    }
                    dest[pathBytes.count] = 0
                }
            }

            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                let err = errno
                Darwin.close(fd)
                Darwin.close(lfd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
            }
            chmod(socketURL.path, 0o600)
            guard Darwin.listen(fd, 8) == 0 else {
                let err = errno
                Darwin.close(fd)
                unlink(socketURL.path)
                Darwin.close(lfd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }

            lockFD = lfd
            listenFD = fd
            running = true
            acceptQueue.async { [weak self] in
                self?.acceptLoop(listenFD: fd)
            }
            log("Hub transcribe socket listening on \(socketURL.path)")
        }
    }

    public func stop() {
        let fds: (Int32, Int32) = lock.withLock {
            guard running else { return (-1, -1) }
            running = false
            let sfd = listenFD
            let lfd = lockFD
            listenFD = -1
            lockFD = -1
            return (sfd, lfd)
        }
        if fds.0 >= 0 {
            Darwin.shutdown(fds.0, SHUT_RDWR)
            Darwin.close(fds.0)
            unlink(socketURL.path)
        }
        if fds.1 >= 0 {
            Darwin.close(fds.1)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                if !isRunning { break }
                usleep(20_000)
                continue
            }
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                await self.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) async {
        defer { Darwin.close(fd) }
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var peerEUID: uid_t = 0
        var peerEGID: gid_t = 0
        guard getpeereid(fd, &peerEUID, &peerEGID) == 0, peerEUID == geteuid() else {
            Self.writeJSON(ErrorWire(code: "unauthorized", error: "peer UID mismatch"), to: fd)
            return
        }

        guard let (headerData, leftover) = Self.readHeaderLine(from: fd, maxBytes: Self.maxHeaderBytes) else {
            Self.writeJSON(ErrorWire(code: "invalid", error: "invalid request header"), to: fd)
            return
        }
        guard let header = try? JSONDecoder().decode(RequestHeader.self, from: headerData), header.v == 1 else {
            Self.writeJSON(ErrorWire(code: "invalid", error: "unsupported request"), to: fd)
            return
        }
        if header.op == "warm" {
            await onWarm()
            Self.writeJSON(WarmOKWire(), to: fd)
            return
        }

        guard header.sampleRate == HubTranscriptionClient.sampleRate,
              let byteCount = header.bytes,
              byteCount > 0,
              byteCount % 2 == 0,
              byteCount <= Self.maxPCMBytes else {
            Self.writeJSON(ErrorWire(code: "invalid", error: "invalid sampleRate or PCM length"), to: fd)
            return
        }
        guard let pcm = Self.readExact(byteCount, initial: leftover, from: fd) else {
            Self.writeJSON(ErrorWire(code: "invalid", error: "truncated PCM body"), to: fd)
            return
        }

        let samples = Self.decodeInt16LEToFloat(pcm)
        let locale: Locale? = header.locale.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : Locale(identifier: trimmed)
        }
        let response = await onTranscribe(samples, locale)
        switch response {
        case .ok(let text, let engine, let asrMs, let audioMs):
            Self.writeJSON(OKWire(text: text, engine: engine, asrMs: asrMs, audioMs: audioMs), to: fd)
        case .error(let code, let message):
            Self.writeJSON(ErrorWire(code: code, error: message), to: fd)
        }
    }

    private static func readHeaderLine(from fd: Int32, maxBytes: Int) -> (Data, Data)? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while buffer.count <= maxBytes {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let header = Data(buffer[..<newline])
                let rest = Data(buffer[buffer.index(after: newline)...])
                return (header, rest)
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            buffer.append(contentsOf: chunk[..<n])
        }
        return nil
    }

    private static func readExact(_ count: Int, initial: Data, from fd: Int32) -> Data? {
        if initial.count > count { return nil }
        var data = Data()
        data.reserveCapacity(count)
        data.append(initial)
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while data.count < count {
            let want = min(chunk.count, count - data.count)
            let n = Darwin.read(fd, &chunk, want)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            data.append(contentsOf: chunk[..<n])
        }
        return data
    }

    private static func decodeInt16LEToFloat(_ data: Data) -> [Float] {
        let count = data.count / 2
        var samples = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<count {
                samples[i] = Float(Int16(littleEndian: src[i])) * scale
            }
        }
        return samples
    }

    private static func writeJSON<T: Encodable>(_ value: T, to fd: Int32) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(value) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if n == 0 { return }
                offset += n
            }
        }
    }
}
#endif
