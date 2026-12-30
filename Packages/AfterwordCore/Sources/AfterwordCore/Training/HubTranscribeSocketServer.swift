#if os(macOS) && !AFTERWORD_DISTRIBUTION
import Darwin
import Foundation
import Dispatch
import Synchronization

/// Local same-UID Unix-domain socket (`~/Library/Application Support/Afterword/shared-speech/hub-transcribe.sock`)
/// bridging `scripts/training-pull.py serve-http` (`POST /v1/transcribe`) to Afterword-Mac's warm
/// Cohere 2.0 (2B) recognizer without weakening `engine.sock`'s Apple-signed peer authorizer.
///
/// Protocol (one request per connection):
/// - Request line (UTF-8 JSON + `\n`, ≤ 64 KiB):
///   - `{"v":1,"op":"warm"}\n` → calls `onWarm()` and replies `{"ok":true}\n`.
///   - `{"v":1,"sampleRate":16000,"bytes":<N>,"locale":"en-US"}\n` followed by `<N>` raw bytes of
///     little-endian `Int16` mono 16 kHz PCM → calls `onTranscribe(samples, locale)` and replies
///     with one JSON line (`{"ok":true,"text":...,"engine":...,"asrMs":...,"audioMs":...}\n` or
///     `{"ok":false,"code":...,"error":...}\n`).
///   - The same with a `"cleanup":{...}` object (`HubCleanupRequest`) → once `onTranscribe` has returned, and so let go
///     of the recognizer, calls `onCleanup(text, cleanup)` and adds its `HubPipelinedCleanup` to the reply. The raw
///     text comes back whether or not cleanup works out.
public final class HubTranscribeSocketServer: Sendable {
    public enum Response: Sendable, Equatable {
        case ok(text: String, engine: String, asrMs: Int, audioMs: Int)
        case error(code: String, message: String)
    }

    public typealias TranscribeHandler = @Sendable (_ samples: [Float], _ locale: Locale?) async -> Response
    /// The same with the words to lean towards: `biasTerms` is set when the caller sent `cleanup` (combining its
    /// dictionary and filtered hub terms); otherwise `relayLearnedTerms` carries any learned terms attached by the relay.
    public typealias BiasedTranscribeHandler = @Sendable (
        _ samples: [Float], _ locale: Locale?, _ biasTerms: [String]?, _ relayLearnedTerms: [String]?
    ) async -> Response
    public typealias CleanupHandler = @Sendable (_ text: String, _ request: HubCleanupRequest) async -> HubPipelinedCleanup?
    public typealias WarmHandler = @Sendable () async -> Void

    public static let defaultSocketFileName = "hub-transcribe.sock"
    public static let maxHeaderBytes = 64 * 1024
    static let timeoutSeconds: Int32 = 8
    public static let maxPCMBytes = HubTranscriptionClient.maxPCMBytes

    private struct RequestHeader: Decodable {
        var v: Int
        var op: String?
        var sampleRate: Int?
        var bytes: Int?
        var locale: String?
        var cleanup: HubCleanupRequest?
        var learnedTerms: [String]?

        private enum CodingKeys: String, CodingKey { case v, op, sampleRate, bytes, locale, cleanup, learnedTerms }

        /// A `cleanup` it can't read never costs the transcription.
        init(from decoder: Decoder) throws {
            let header = try decoder.container(keyedBy: CodingKeys.self)
            v = try header.decode(Int.self, forKey: .v)
            op = try header.decodeIfPresent(String.self, forKey: .op)
            sampleRate = try header.decodeIfPresent(Int.self, forKey: .sampleRate)
            bytes = try header.decodeIfPresent(Int.self, forKey: .bytes)
            locale = try header.decodeIfPresent(String.self, forKey: .locale)
            header.read(.cleanup, into: &cleanup)
            header.read(.learnedTerms, into: &learnedTerms)
        }
    }

    private let socketURL: URL
    private let onWarm: WarmHandler
    private let onTranscribe: BiasedTranscribeHandler
    private let onCleanup: CleanupHandler?
    private let log: @Sendable (String) -> Void
    private let socket = Mutex<PrivateUnixSocket?>(nil)

    public convenience init(
        socketURL: URL,
        onWarm: @escaping WarmHandler = {},
        onTranscribe: @escaping TranscribeHandler,
        onCleanup: CleanupHandler? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.init(
            socketURL: socketURL, onWarm: onWarm, onBiasedTranscribe: { samples, locale, _, _ in await onTranscribe(samples, locale) },
            onCleanup: onCleanup, log: log
        )
    }

    public init(
        socketURL: URL,
        onWarm: @escaping WarmHandler = {},
        onBiasedTranscribe onTranscribe: @escaping BiasedTranscribeHandler,
        onCleanup: CleanupHandler? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.socketURL = socketURL
        self.onWarm = onWarm
        self.onTranscribe = onTranscribe
        self.onCleanup = onCleanup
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
        var timeout = timeval(tv_sec: Int(Self.timeoutSeconds), tv_usec: 0)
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
        switch await onTranscribe(
            Self.decodeInt16LEToFloat(pcm),
            locale.isEmpty ? nil : Locale(identifier: locale),
            header.cleanup?.recognitionTerms,
            header.learnedTerms
        ) {
        case .ok(let text, let engine, let asrMs, let audioMs):
            var reply: [String: Any] = ["ok": true, "text": text, "engine": engine, "asrMs": asrMs, "audioMs": audioMs]
            if let cleanup = header.cleanup, let onCleanup,
               let cleaned = await Self.cleanWhileConnected(fd, cleanup: { await onCleanup(text, cleanup) }),
               let data = try? JSONEncoder().encode(cleaned),
               let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                reply.merge(fields) { mine, _ in mine }
            }
            return reply
        case .error(let code, let message):
            return failure(code, message)
        }
    }

    /// This protocol carries one request per connection. Once the body is read, readability means
    /// the relay is gone or the peer broke the protocol. Either way, stop the paid cleanup.
    private static func cleanWhileConnected(
        _ fd: Int32, cleanup: @escaping @Sendable () async -> HubPipelinedCleanup?
    ) async -> HubPipelinedCleanup? {
        var peer = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&peer, 1, 0) == 0 else { return nil }

        // The source owns its descriptor until its asynchronous cancellation handler runs.
        let watchedFD = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard watchedFD >= 0 else { return nil }
        let source = DispatchSource.makeReadSource(fileDescriptor: watchedFD, queue: .global(qos: .userInitiated))
        let work = Task { await cleanup() }
        source.setEventHandler {
            work.cancel()
            source.cancel()
        }
        source.setCancelHandler { Darwin.close(watchedFD) }
        source.resume()
        defer { source.cancel() }
        return await work.value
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
        _ = PrivateUnixSocket.write(line + [0x0A], to: fd, timeoutMs: timeoutSeconds * 1_000)
    }
}
#endif
