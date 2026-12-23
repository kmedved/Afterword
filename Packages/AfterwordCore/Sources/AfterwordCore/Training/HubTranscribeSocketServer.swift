#if os(macOS) && !AFTERWORD_DISTRIBUTION
import Darwin
import Foundation
import Synchronization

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
public final class HubTranscribeSocketServer: Sendable {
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
    private let socket = Mutex<PrivateUnixSocket?>(nil)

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

    public var isRunning: Bool { socket.withLock { $0 != nil } }

    /// Throws `POSIXError(.EADDRINUSE)` while another copy holds the socket.
    public func start() throws {
        guard !isRunning else { return }
        do {
            let opened = try PrivateUnixSocket(socketURL: socketURL, lockURL: URL(fileURLWithPath: socketURL.path + ".lock")) { [weak self] fd in
                Task.detached(priority: .userInitiated) {
                    if let self { await self.handleClient(fd: fd) } else { Darwin.close(fd) }
                }
            }
            socket.withLock { $0 = opened }
        } catch PrivateUnixSocket.Failure.alreadyOwned {
            throw POSIXError(.EADDRINUSE)
        }
        log("Hub transcribe socket listening on \(socketURL.path)")
    }

    public func stop() {
        socket.withLock { socket in
            socket?.stop()
            socket = nil
        }
    }

    private func handleClient(fd: Int32) async {
        defer { Darwin.close(fd) }
        _ = fcntl(fd, F_SETFL, 0) // one blocking request per connection, with timeouts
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
        guard let line = try? encoder.encode(value) + [0x0A] else { return }
        _ = PrivateUnixSocket.write(line, to: fd, timeoutMs: 5_000)
    }
}
#endif
