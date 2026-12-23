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

        await Self.reply(answer(fd), to: fd)
    }

    /// Reads the one request on `fd` and carries it out.
    private func answer(_ fd: Int32) async -> [String: Any] {
        func failure(_ code: String, _ message: String) -> [String: Any] { ["ok": false, "code": code, "error": message] }
        var peerEUID: uid_t = 0
        var peerEGID: gid_t = 0
        guard getpeereid(fd, &peerEUID, &peerEGID) == 0, peerEUID == geteuid() else { return failure("unauthorized", "peer UID mismatch") }

        // The header line, and whatever of the body came with it.
        var received = Data(), chunk = [UInt8](repeating: 0, count: 65_536)
        while received.firstIndex(of: 0x0A) == nil {
            guard received.count <= Self.maxHeaderBytes, Self.read(from: fd, into: &received, by: &chunk) else {
                return failure("invalid", "invalid request header")
            }
        }
        let newline = received.firstIndex(of: 0x0A)!
        guard let header = try? JSONDecoder().decode(RequestHeader.self, from: received[..<newline]), header.v == 1 else {
            return failure("invalid", "unsupported request")
        }
        if header.op == "warm" {
            await onWarm()
            return ["ok": true]
        }

        guard header.sampleRate == HubTranscriptionClient.sampleRate, let byteCount = header.bytes,
              byteCount > 0, byteCount % 2 == 0, byteCount <= Self.maxPCMBytes else {
            return failure("invalid", "invalid sampleRate or PCM length")
        }
        var pcm = Data(received[(newline + 1)...])
        pcm.reserveCapacity(byteCount)
        while pcm.count < byteCount, Self.read(from: fd, into: &pcm, by: &chunk) {}
        guard pcm.count == byteCount else { return failure("invalid", "truncated PCM body") }

        let locale = header.locale?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch await onTranscribe(Self.decodeInt16LEToFloat(pcm), locale.isEmpty ? nil : Locale(identifier: locale)) {
        case .ok(let text, let engine, let asrMs, let audioMs):
            return ["ok": true, "text": text, "engine": engine, "asrMs": asrMs, "audioMs": audioMs]
        case .error(let code, let message):
            return failure(code, message)
        }
    }

    /// Appends what is waiting on `fd`, at most a `chunk` (it blocks for some, up to the socket's timeout). False at the
    /// end or on an error.
    private static func read(from fd: Int32, into data: inout Data, by chunk: inout [UInt8]) -> Bool {
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            data.append(contentsOf: chunk[..<count])
            return true
        }
    }

    private static func decodeInt16LEToFloat(_ data: Data) -> [Float] {
        data.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32_768 } }
    }

    private static func reply(_ answer: [String: Any], to fd: Int32) {
        guard let line = try? JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        _ = PrivateUnixSocket.write(line + [0x0A], to: fd, timeoutMs: 5_000)
    }
}
#endif
