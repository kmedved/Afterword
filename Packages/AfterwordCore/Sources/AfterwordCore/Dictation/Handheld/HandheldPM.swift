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

/// A Bot stays the same when its sidebar position or unread badge changes.
/// The desktop app exposes names, so the Mac must exclude ambiguous names.
public struct HandheldGrok: Equatable, Sendable {
    public static let list = "grok:list"
    public static let main = HandheldGrok(key: "grok:main", title: "Grok Bot")
    public let key: String
    public let title: String

    public static func owns(_ key: String?) -> Bool { key?.hasPrefix("grok:") == true }

    private init(key: String, title: String) {
        self.key = key
        self.title = title
    }

    public init?(sidebarLabel label: String) {
        let unread = ", Unread activity"
        let name = label.hasSuffix(unread) ? String(label.dropLast(unread.count)) : label
        if name == "Grok Bot, Main Bot" { self = Self.main; return }
        guard !name.isEmpty, name.utf8.count <= 160, name != "You", !name.contains("\n") else { return nil }
        self.init(key: "grok:bot:" + name, title: name)
    }

    public var invitation: HandheldPMCard {
        card("ready", "Ready to talk", "Hold the gray button to ask this Bot.", greeting: true)
    }
    public static let hello = "Reply with just “Hello, Rabbit!” No tools or other actions."

    public static func tag(_ id: UUID) -> String { "[R1-\(id.uuidString.prefix(8))]" }

    public func card(_ state: String, _ label: String, _ text: String, greeting: Bool = false) -> HandheldPMCard {
        HandheldPMCard(key: key, title: title, mac: "Mac Studio", state: state, label: label,
                       text: text, details: nil, options: greeting ? [Self.hello] : nil, pick: nil)
    }

    /// The transcript contains author, text runs, then a time for each message.
    /// A new user turn closes the previous one, even if the Bot hasn't replied.
    public func reply(_ id: UUID, in lines: [String]) -> HandheldPMCard {
        let marker = Self.tag(id)
        guard let start = lines.indices.last(where: {
            $0 > 0 && lines[$0 - 1] == "You" && (lines[$0] == marker || lines[$0].hasPrefix(marker + " "))
        }) else {
            return card("checking", "Checking delivery", "I can’t see this question in this chat yet.")
        }
        let after = lines.dropFirst(start + 1)
        let forQuestion = after.prefix { $0 != "You" }
        guard let author = forQuestion.firstIndex(of: title) else {
            if forQuestion.count != after.count {
                return card("ready", "Chat moved on", "Check this chat on the Studio for the answer.")
            }
            return card("waiting", "Question delivered", "Waiting for a reply…")
        }
        // Grok can break one answer into adjacent bubbles. Include a continuation
        // only in the same displayed minute, before the next user or date divider.
        var cursor = author, minute: String?
        var paragraphs: [String] = []
        while cursor < forQuestion.endIndex, forQuestion[cursor] == title {
            let part = forQuestion[(cursor + 1)...].prefix { line in
                line != title && line.range(of: #"^\d{1,2}:\d\d(?:\s*[AP]M)?$"#, options: .regularExpression) == nil
            }
            if part.endIndex == forQuestion.endIndex {
                if paragraphs.isEmpty { paragraphs.append(part.joined(separator: " ")) }
                break
            }
            let time = forQuestion[part.endIndex]
            if time == title || (minute != nil && time != minute) { break }
            minute = time
            paragraphs.append(part.joined(separator: " "))
            cursor = part.endIndex + 1
        }
        let body = paragraphs.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return card("waiting", "Question delivered", "Waiting for a reply…") }
        return card("ready", "Reply", body.count > 4000 ? String(body.prefix(4000)) + "… Full reply in Grok Bot." : body)
    }
}

/// Separate from T3 destinations. A paired handset can only name the built-in
/// presentation, a locally held voice draft or the greeting it was shown.
public enum HandheldPanel: String, Sendable {
    case dot = "dot:primary"

    case skydive = "skydive:studio"

    public static let stopSkydive = "Stop Skydive"

    public var title: String {
        switch self {
        case .dot: return "Dot"
        case .skydive: return "Skydive"
        }
    }

    public static func delivery(_ key: String?) -> String? {
        if HandheldGrok.owns(key) { return "grok-bot" }
        guard let key, let panel = Self(rawValue: key) else { return nil }
        switch panel {
        case .dot: return "chatgpt-dot"
        case .skydive: return "skydive"
        }
    }

    public static func recognizes(_ key: String?) -> Bool { delivery(key) != nil }

    public func card(_ state: String, _ label: String, _ text: String, options: [String]? = nil) -> HandheldPMCard {
        HandheldPMCard(key: rawValue, title: title, mac: "Mac Studio", state: state, label: label,
                       text: text, details: nil, options: options, pick: nil)
    }

    public enum SkydiveState: Sendable {
        case closed, controls, typing, draft, ready, active

        public var card: HandheldPMCard {
            let panel = HandheldPanel.skydive
            switch self {
            case .closed:
                return panel.card("offline", "Open on Studio", "Open Skydive in typing mode on the Mac. Leave its box empty, then tap Refresh.")
            case .controls:
                return panel.card("offline", "Check Skydive", "Can’t see the Stop control. Open the Skydive panel on the Studio, then tap Refresh.")
            case .typing:
                return panel.card("offline", "Use typing mode", "Show the empty Instructions box in Skydive. Switch modes with ⌘D, then tap Refresh.")
            case .draft:
                return panel.card("draft", "Draft on Studio", "Finish the text in Skydive on the Mac, then tap Refresh. Your draft is still there.")
            case .ready:
                return panel.card("ready", "Ready to act", "Hold the gray button and speak. Release to start on the Studio.")
            case .active:
                return panel.card("active", "Skydive active", "Back leaves Skydive running. Tap Stop to end the current task on the Studio.", options: [HandheldPanel.stopSkydive])
            }
        }
    }

    public enum Bubble: Sendable {
        case question(String), answer(String), typing
    }

    /// Each visible Dot turn is a list of bubbles. A newer user message closes
    /// the previous turn even while a response is still being composed.
    public static func dotReply(_ id: UUID, in turns: [[Bubble]]) -> HandheldPMCard {
        let marker = HandheldGrok.tag(id)
        for turn in turns.reversed() {
            guard let start = turn.lastIndex(where: {
                if case .question(let text) = $0 { return text == marker || text.hasPrefix(marker + " ") }
                return false
            }) else { continue }
            var parts = [String]()
            var typing = false
            message: for bubble in turn.dropFirst(start + 1) {
                switch bubble {
                case .question: break message
                case .answer(let text): if !text.isEmpty { parts.append(text) }
                case .typing: typing = true
                }
            }
            let body = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty || typing { return dot.card("waiting", "Delivered", "Waiting for Dot…") }
            return dot.card("ready", "Reply", body.count > 4000 ? String(body.prefix(4000)) + "… Full reply in Dot." : body)
        }
        return dot.card("checking", "Checking delivery", "This question isn’t visible in Dot yet.")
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
        /// Only the classification of a refused send or draft-only result. No draft content.
        public let reason: String?
        public let targets: [HandheldPMTarget]?
        public let cards: [HandheldPMCard]?
        public let next: String?
        public let partial: Bool?
        /// Only newer composers keep their own active recording out of a handheld send.
        public let separateSpeech: Bool?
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
        let attaching = action == "composer" && key == "attach"
        let expires = Date().addingTimeInterval(attaching ? 4 : editing ? 1.1 : 0.4)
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
            let wait = attaching ? 4_250 : editing ? 1_250 : 450
            try? await Task.sleep(for: foreground ? .milliseconds(wait) : .seconds(13))
            if !Task.isCancelled { pending.removeValue(forKey: id)?.resume(returning: nil) }
        }
        defer { deadline.cancel() }
        return await withCheckedContinuation { pending[id] = $0 }
    }
}
#endif
#endif
