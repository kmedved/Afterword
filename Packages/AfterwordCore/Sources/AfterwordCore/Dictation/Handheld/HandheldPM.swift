#if !AFTERWORD_DISTRIBUTION
import Foundation

/// A Hub destination as seen by T3 Tabs. The key binds the Mac, project and PM.
public struct HandheldPMTarget: Codable, Equatable, Sendable {
    public let key: String
    public let title: String
    public let mac: String
    public let state: String
}

/// A reply or question held only in memory. The R1 can refer to a displayed
/// option by position, but never supplies the answer text or the words to speak.
public struct HandheldPMCard: Decodable, Equatable, Sendable {
    public let key: String
    public let title: String
    public let mac: String
    public let state: String
    public let label: String
    public let text: String
    public let details: String?
    public let options: [String]?
    public let pick: String?

    var json: [String: Any] {
        ["key": key, "title": title, "mac": mac, "state": state, "label": label, "text": text,
         "details": details ?? "", "options": options ?? [], "pick": pick ?? ""]
    }
}

extension HandheldPMCard {
    /// Short sentence groups let the first audio play while the next is prepared.
    public var spokenParts: [String] {
        var lines = [text]
        if let options, !options.isEmpty { lines.append("Choices. " + options.joined(separator: ". ") + ".") }
        if let pick, !pick.isEmpty { lines.append("Recommended. " + pick + ".") }
        if let details { lines.append(details) }
        let plain = lines.joined(separator: "\n")
            .replacingOccurrences(of: #"(?s)\x60{3}.*?\x60{3}"#, with: " Code shown on screen. ", options: .regularExpression)
            .replacingOccurrences(of: #"(https?://|t3-thread://)\S+"#, with: " link ", options: .regularExpression)
            .replacingOccurrences(of: #"[#*_`\[\]]"#, with: " ", options: .regularExpression)
        var parts: [String] = []
        var part = ""
        for word in plain.split(whereSeparator: \.isWhitespace) {
            if part.count > 180 && part.last.map({ ".!?".contains($0) }) == true ||
                part.count + word.count > 360 {
                if !part.isEmpty { parts.append(part) }
                part = ""
            }
            if !part.isEmpty { part += " " }
            part += word.utf8.count > 300 ? "long text on screen" : String(word)
        }
        if !part.isEmpty { parts.append(part) }
        return parts
    }
}

#if os(macOS)
import Darwin
import Dispatch

/// Render to a private, short-lived wave file, never to the Studio's speakers.
/// Passing words on stdin keeps them out of process arguments.
public enum HandheldSpeech {
    public static func wave(_ words: String) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let files = FileManager.default
            let folder = files.temporaryDirectory.appendingPathComponent("r1-voice-" + UUID().uuidString)
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: folder) }
            let wave = folder.appendingPathComponent("part.wav")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            process.arguments = ["-o", wave.path, "--file-format=WAVE", "--data-format=LEI16@22050",
                                 "--channels=1", "-r", "182"]
            let input = Pipe()
            process.standardInput = input
            process.standardError = FileHandle.nullDevice
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data(words.utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
            let data = try Data(contentsOf: wave)
            guard data.count <= 5_242_880, data.count > 44, data.starts(with: "RIFF".utf8) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return data
        }.value
    }
}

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
        public let cards: [HandheldPMCard]?
        public let next: String?
        public let partial: Bool?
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
