#if !AFTERWORD_DISTRIBUTION
import Foundation

/// A Hub destination as seen by T3 Tabs. The key binds the Mac, project and PM.
public struct HandheldPMTarget: Codable, Equatable, Sendable {
    public let key: String
    public let title: String
    public let mac: String
    public let state: String
}

#if os(macOS)
import Darwin
import Dispatch

/// T3 Tabs initiates a private connection of its own. A PM request never competes
/// for the speech socket, a transcription session or the Mac's current editor.
@MainActor
public final class HandheldPMBridge {
    private struct Request: Encodable {
        let id: UUID
        let action: String
        let key: String?
        let draftId: UUID?
        let text: String?
        let deadline: Double?
    }

    public struct Answer: Decodable, Sendable {
        fileprivate let id: UUID
        public let state: String
        /// Only the classification of a refused chat operation. Never contains draft content.
        public let reason: String?
        public let targets: [HandheldPMTarget]?
        public let before: String?
        public let after: String?
    }

    private var listener: PrivateUnixSocket?
    private var reader: (any DispatchSourceRead)?
    private var peer: Int32 = -1
    private var ready = false
    private var buffer = Data()
    private var pending: [UUID: CheckedContinuation<Answer?, Never>] = [:]

    public init() {}

    public func start(in folder: URL) throws {
        guard listener == nil else { return }
        let authorizer = MacSharedSpeechPeerAuthorizer()
        let url = folder.appendingPathComponent("r1-pm.sock")
        listener = try PrivateUnixSocket(socketURL: url, lockURL: url.appendingPathExtension("lock")) { [weak self] fd in
            guard case .success = authorizer.authorize(fileDescriptor: fd) else {
                Darwin.close(fd)
                return
            }
            Task { @MainActor in
                guard let self, self.listener != nil else { Darwin.close(fd); return }
                self.attach(fd)
            }
        }
    }

    public func stop() {
        listener?.stop()
        listener = nil
        disconnect()
    }

    private func attach(_ fd: Int32) {
        disconnect()
        peer = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.peer == fd else { return }
                self.readFrames()
            }
        }
        source.setCancelHandler { Darwin.close(fd) }
        reader = source
        source.resume()
    }

    private func disconnect() {
        reader?.cancel()
        reader = nil
        peer = -1
        ready = false
        buffer.removeAll()
        for continuation in pending.values { continuation.resume(returning: nil) }
        pending.removeAll()
    }

    private func readFrames() {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        let count = Darwin.read(peer, &bytes, bytes.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { return disconnect() }
        buffer.append(contentsOf: bytes.prefix(count))
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[..<end]
            buffer.removeSubrange(...end)
            if !ready {
                guard line.elementsEqual(#"{"hello":1}"#.utf8) else { return disconnect() }
                ready = true
            } else {
                guard let reply = try? JSONDecoder().decode(Answer.self, from: line) else { return disconnect() }
                pending.removeValue(forKey: reply.id)?.resume(returning: reply)
            }
        }
        if buffer.count > 65_536 { disconnect() }
    }

    public var isConnected: Bool { ready }

    public func request(_ action: String, key: String? = nil, draftId: UUID? = nil, text: String? = nil) async -> Answer? {
        let id = UUID()
        // A foreground edit must never run late. A submit gets time to observe the
        // editor clear, with no retry if the acknowledgement is lost.
        let editing = action == "composer" && (key == "insert" || key == "submit")
        let foreground = action == "focusComposer" || action == "composer"
        let expires = Date().addingTimeInterval(editing ? 1.1 : 0.4)
        let message = Request(
            id: id, action: action, key: key, draftId: draftId, text: text,
            deadline: foreground ? expires.timeIntervalSince1970 * 1_000 : nil
        )
        guard ready, let data = try? JSONEncoder().encode(message) else { return nil }
        guard PrivateUnixSocket.write(data + [10], to: peer, timeoutMs: 0) else {
            disconnect()
            return nil
        }
        let deadline = Task {
            try? await Task.sleep(for: foreground ? .milliseconds(editing ? 1_250 : 450) : .seconds(13))
            if !Task.isCancelled { pending.removeValue(forKey: id)?.resume(returning: nil) }
        }
        defer { deadline.cancel() }
        return await withCheckedContinuation { pending[id] = $0 }
    }
}
#endif
#endif
