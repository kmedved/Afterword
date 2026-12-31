#if !AFTERWORD_DISTRIBUTION
import CryptoKit
import Foundation

/// A paired handheld microphone that sends its own audio over TLS on Wi-Fi or the tailnet, protocol v1:
/// one TCP connection per recording, opened with the token the device got when it was paired. See
/// docs/HANDHELD_MICROPHONE.md.
public enum HandheldProtocol {
    public static let version = 1
    public static let port: UInt16 = 47_611
    public static let sampleRate = 16_000
    public static let maxLineBytes = 4_096
    public static let maxAudioBytes = 65_536
    /// 16-bit mono.
    public static let bytesPerSecond = sampleRate * 2
}

/// The first line of a connection: who is calling, and which recording this is.
public struct HandheldRecording: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Held: typed at the cursor.
        case dictation
        /// Held in Copy mode. A receiver that predates Copy must reject this instead of typing it.
        case copy
        /// A mode tap checks the current composer without opening the microphone or sending audio.
        case checkT3
        /// A reviewed JPEG for a foreground T3 draft. Never a recording or a submit.
        case photo
        /// Confirm one just-typed draft by recording ID. No audio and never replayed.
        case sendDraft
        /// A local R1 fault. No command, audio, transcript or free-form error.
        case incident
        /// Paired Wi-Fi only. Recording audio only prepares a review. A new connection
        /// naming that recording is required to confirm or look up its delivery.
        case pm, pmList, pmSend, pmStatus, pmBack, pmHidden, pmTimeout
        case pmReply, pmHub, pmSpeak
        /// Clicked on and off: saved in the library with its audio.
        case note
    }

    public var v: Int
    public var token: String
    public var id: UUID
    public var kind: Kind
    /// The device's clock, epoch milliseconds.
    public var startedAt: Double
    /// Since the press, on the device's monotonic clock.
    public var ageMs: Double
    /// False for an offline recording. Older senders rely on age and release time alone.
    public var live: Bool?
    /// Requested on the first live connection only. Omitted by older R1s.
    public var sendToT3: Bool?
    /// A click can offer a short second-click window. This flag alone never submits anything.
    public var offerSend: Bool?
    /// The device can stop capture on a refusal in place of the initial ready frame.
    public var earlyBlock: Bool?
    public var appBuild: Int?
    public var pmKey: String?
    /// Only selecting the Skydive tab asks to reveal its typing panel.
    public var openSkydive: Bool?
    /// A specific earlier PM request, a displayed Hub option, or a chunk to read aloud.
    public var replyTo: UUID?
    public var pageID: UUID?
    public var option: Int?
    public var part: Int?
    public enum DeviceFault: String, Codable, Sendable {
        case microphone, noAudio, button, connection, confirmation, pmConnection, editorCheck
    }
    public var deviceFault: DeviceFault?

    public var requestsSkydiveOpen: Bool {
        openSkydive == true && kind == .pmReply && pmKey == HandheldPanel.skydive.rawValue
            && replyTo == nil && pageID == nil && option == nil
    }

    public var canRefuseLiveInput: Bool {
        earlyBlock == true && kind == .dictation && live == true && ageMs <= 1_500
    }
}

/// What follows the audio.
public struct HandheldEnd: Codable, Equatable, Sendable {
    public var bytes: Int
    public var sha256: String
    /// When the button was let go, on the device's monotonic clock, counted from its reading `ready`; negative when it
    /// was before that. An age would leave out how long this line took to get here, which a bad connection can make
    /// seconds. Counted from `ready`, which this Mac sent, the release can only seem earlier than it was.
    public var afterReadyMs: Double
    /// Local durations only. Neither is used to decide if a recording is live.
    public var releaseToEndMs: Int?
    public var readyWaitMs: Int?

    /// A quick physical hold can end while the initial ready reply is in flight.
    /// Only a paired first-attempt T3 hold may finish during this brief overlap.
    /// Forced stops use a large negative sentinel, not an actual release time.
    public func acceptsRelease(of recording: HandheldRecording, paired: Bool, elapsed: TimeInterval) -> Bool {
        if afterReadyMs >= 0 { return true }
        return paired && recording.kind == .dictation && recording.sendToT3 == true &&
            recording.live == true && recording.ageMs <= 1_500 && afterReadyMs >= -250 &&
            elapsed <= HandheldDelivery.onTime && releaseToEndMs != nil && readyWaitMs != nil
    }
}

/// What became of a recording. The device deletes its copy on every one but `failed`.
public enum HandheldOutcome: Equatable, Sendable {
    /// Typed at the cursor, in this app.
    case inserted(app: String?)
    /// A hold in a regular Mac app completed by typing. No submission was requested there.
    case cursorInserted(app: String?)
    /// T3 accepted the submit action and cleared this exact draft, or the action was issued but not confirmed.
    case submitted(confirmed: Bool)
    case copied
    case pmDraft(String)
    /// Transcribed but not typed: in Paste Last or the dictation history.
    case kept(why: String)
    case saved
    case empty
    /// A protected field or Mac Secure Input. Nothing typed, nothing kept.
    case blocked
    case failed(why: String)
}

/// A cluster of failed attempts gets one notification. Further failures keep
/// the same cluster open until five quiet minutes have elapsed.
public enum HandheldFailureNotice: String, Codable, Sendable {
    case local, alert, grouped

    public static func classify(
        recording: UUID, at: Date, now: Date,
        previous: [(recording: UUID, at: Date, notice: Self)]
    ) -> Self? {
        let start = now.addingTimeInterval(-300)
        guard at > start, at <= now else { return nil }
        var attempts: Set<UUID> = [recording]
        for prior in previous where prior.at > start && prior.at <= now {
            if prior.notice != .local { return .grouped }
            attempts.insert(prior.recording)
        }
        return attempts.count >= 3 ? .alert : .local
    }
}

public enum HandheldReply: Equatable, Sendable {
    /// Send from this byte on.
    case ready(received: Int)
    case t3Ready(Bool)
    public enum Photo: String, Sendable { case attached, unavailable, changed, unconfirmed }
    case photo(Photo)
    case typedDraft(app: String?)
    case pm(state: String, targets: [HandheldPMTarget])
    case pocket(state: String, cards: [HandheldPMCard], next: String?, partial: Bool)
    case speech(bytes: Int, more: Bool)
    case result(HandheldOutcome)
    case busy
    case unauthorized
    case protocolError

    /// Only these fixed descriptions can enter a report. Never forward error
    /// details, app names, the PM draft, or any other text from a reply.
    public func failureCode(hold: Bool, pmKey: String? = nil) -> String? {
        switch self {
        case .result(.submitted(confirmed: true)), .result(.copied), .result(.saved),
             .result(.pmDraft), .result(.cursorInserted), .t3Ready(true): return nil
        case .typedDraft, .result(.inserted): return hold ? "draftOnly" : nil
        case .result(.submitted(confirmed: false)): return "unconfirmed"
        case .result(.empty): return "noSpeech"
        case .result(.blocked): return "secureInput"
        case .result(.failed): return "processingFailed"
        case .result(.kept(let why)):
            let reason = why.components(separatedBy: " — ").first
            switch reason {
            case "Arrived late": return "late"
            case "The Mac was locked": return "locked"
            case "The Mac was in use": return "macInput"
            case "Focus changed", "T3 left the foreground": return "focus"
            case "Outside T3, tap, speak, tap": return "outsideT3"
            case "Another control is open in T3": return "otherControl"
            case "T3 editor unavailable": return "editor"
            case "T3 chat changed": return "thread"
            case "T3 draft or selection changed", "Check the T3 draft and cursor": return "draftChanged"
            case "Draft only": return "draftOnly"
            default: return "notInserted"
            }
        case .speech: return nil
        // Stop is the requested outcome on Skydive. A draft left in its
        // editor means the requested automatic start did not take place.
        case .pm("stopped", _) where pmKey == HandheldPanel.skydive.rawValue: return nil
        case .pm("drafted", _) where pmKey == HandheldPanel.skydive.rawValue: return "pm-drafted"
        case .pm(let state, _), .pocket(let state, _, _, _):
            switch state {
            case "offline", "unavailable", "unconfirmed", "locked", "expired", "refused", "changed", "stopped":
                return "pm-" + state
            default: return nil
            }
        case .photo(.attached): return nil
        case .photo(let state): return "photo-" + state.rawValue
        case .t3Ready(false): return "editorCheck"
        case .ready: return "streamInterrupted"
        case .busy: return "busy"
        case .unauthorized: return "unauthorized"
        case .protocolError: return "protocol"
        }
    }

    public func encodeLine() -> Data {
        let fields: [String: Any] = switch self {
        case .ready(let received): ["ready": received]
        case .photo(let state): ["result": "photo", "state": state.rawValue]
        case .t3Ready(let ready): ["t3Ready": ready]
        case .typedDraft(let app): ["result": "inserted", "detail": app ?? "", "canSend": true]
        case .pocket(let state, let cards, let next, let partial):
            ["result": "pmReceipt", "state": state, "targets": [], "cards": cards.map(\.json),
             "next": next ?? "", "partial": partial]
        case .speech(let bytes, let more):
            ["result": "speech", "bytes": bytes, "more": more]
        case .pm(let state, let targets):
            ["result": "pmReceipt", "state": state, "targets": targets.map {
                ["key": $0.key, "title": $0.title, "mac": $0.mac, "state": $0.state]
            }]
        case .busy: ["busy": true]
        case .unauthorized: ["error": "unauthorized"]
        case .protocolError: ["error": "protocol"]
        case .result(let outcome):
            switch outcome {
            case .inserted(let app): ["result": "inserted", "detail": app ?? ""]
            case .cursorInserted(let app): ["result": "inserted", "detail": app ?? "", "cursorOnly": true]
            case .submitted(let confirmed): ["result": confirmed ? "sent" : "unconfirmed"]
            case .copied: ["result": "copied"]
            case .pmDraft(let text): ["result": "pmDraft", "detail": text]
            case .kept(let why): ["result": "kept", "detail": why]
            case .saved: ["result": "saved"]
            case .empty: ["result": "empty"]
            case .blocked: ["result": "blocked"]
            case .failed(let why): ["result": "failed", "detail": why]
            }
        }
        let line = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return line + [0x0A]
    }
}

/// Splits a connection's bytes into the opening line, audio blocks and the closing line, however they arrive.
public struct HandheldStreamParser: Sendable {
    public enum Event: Equatable, Sendable {
        case begin(HandheldRecording)
        case audio(Data)
        case end(HandheldEnd)
    }

    public enum Failure: Error, Equatable, Sendable {
        case lineTooLong
        case invalidLine
        case invalidAudioLength(Int)
        case dataAfterEnd
    }

    private enum Mode: Sendable { case opening, block, closing, done }

    private var buffer = Data()
    private var mode = Mode.opening
    private var photo = false

    public init() {}

    public mutating func feed(_ data: Data) throws -> [Event] {
        buffer.append(data)
        var events: [Event] = []
        while true {
            switch mode {
            case .opening:
                guard let line = try takeLine() else { return events }
                guard let recording = try? JSONDecoder().decode(HandheldRecording.self, from: line),
                      recording.v == HandheldProtocol.version, recording.ageMs >= 0, recording.startedAt >= 0
                else { throw Failure.invalidLine }
                photo = recording.kind == .photo
                events.append(.begin(recording))
                mode = .block
            case .block:
                guard buffer.count >= 4 else { return events }
                let length = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard length <= HandheldProtocol.maxAudioBytes, photo || length.isMultiple(of: 2) else {
                    throw Failure.invalidAudioLength(length)
                }
                if length == 0 {
                    take(4)
                    mode = .closing
                    continue
                }
                guard buffer.count >= 4 + length else { return events }
                take(4)
                events.append(.audio(take(length)))
            case .closing:
                guard let line = try takeLine() else { return events }
                guard let end = try? JSONDecoder().decode(HandheldEnd.self, from: line), end.bytes >= 0
                else { throw Failure.invalidLine }
                events.append(.end(end))
                mode = .done
            case .done:
                guard buffer.isEmpty else { throw Failure.dataAfterEnd }
                return events
            }
        }
    }

    private mutating func takeLine() throws -> Data? {
        guard let newline = buffer.firstIndex(of: 0x0A) else {
            guard buffer.count <= HandheldProtocol.maxLineBytes else { throw Failure.lineTooLong }
            return nil
        }
        let length = buffer.distance(from: buffer.startIndex, to: newline)
        guard length <= HandheldProtocol.maxLineBytes else { throw Failure.lineTooLong }
        let line = take(length)
        take(1)
        return line
    }

    @discardableResult
    private mutating func take(_ count: Int) -> Data {
        let taken = Data(buffer.prefix(count))
        // A new buffer rather than a slice of the old one, so a long note never stays in memory.
        buffer = Data(buffer.dropFirst(count))
        return taken
    }
}

/// 16-bit little-endian PCM as the dictation engines take it.
public enum HandheldAudio {
    public static func samples(_ pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { index in
                Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
            }
        }
    }

    /// 0...1 as the microphone's own level: -60 dBFS is 0, full scale 1.
    public static func level(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let meanSquare = samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)
        return min(max((DictationRoomLevel.decibels(meanSquare: meanSquare) + 60) / 60, 0), 1)
    }
}

/// The T3 draft at the press. Accessibility reports the caret in UTF-16 units.
/// A selection would replace existing words, so it cannot be submitted by a hold.
public struct HandheldDraft: Equatable, Sendable {
    public let text: String
    private let caret: String.Index

    public init?(text: String, selection: NSRange?) {
        let range = selection ?? NSRange(location: 0, length: 0)
        guard selection != nil || text.isEmpty, range.length == 0,
              (0...text.utf16.count).contains(range.location),
              let index = Range(range, in: text)?.lowerBound else { return nil }
        self.text = text
        self.caret = index
    }

    /// Format against the same text and UTF-16 caret used to verify the paste. A separate
    /// AXStringForRange read in an Electron editor can report the other side of the cursor.
    public var context: (before: String, after: String) {
        let limit = DictationCleanupPromptBuilder.surroundingCharacters
        return (String(text[..<caret].suffix(limit)), String(text[caret...].prefix(limit)))
    }

    /// Use the exact insertion, including the spacing Afterword chose at the cursor.
    public func inserting(_ words: String) -> String {
        String(text[..<caret]) + words + text[caret...]
    }

    /// T3's empty contenteditable can expose its only paragraph break as the field's value.
    /// Pasting the first words replaces that break. Do not trim a user's existing draft.
    public var isBlankLine: Bool { text.isEmpty || text == "\n" || text == "\r\n" }

    public var caretOffset: Int { caret.utf16Offset(in: text) }

    public func matchesInsertion(_ words: String, current: HandheldDraft?) -> Bool {
        guard let current else { return false }
        if current.text == inserting(words), current.caretOffset == caretOffset + words.utf16.count { return true }
        return isBlankLine && current.text == words && current.caret == current.text.endIndex
    }

    /// The ordinary T3 submit action has different labels for an active or idle conversation.
    /// Stop and Resume occupy its place only before typing. Neither is ever a send target.
    public static let sendActions = ["Submit message", "Queue message", "Steer message", "Compact and send"]
    public static let idleActions = ["Stop generation", "Resume thread"]

    public func canStartSend(controls: [(name: String, enabled: Bool)]) -> Bool {
        let primary = controls.filter { Self.sendActions.contains($0.name) }
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if primary.isEmpty {
            return controls.contains { $0.name == "Stop generation" || ($0.name == "Resume thread" && !hasText) }
        }
        return primary.count == 1 && (hasText || !primary[0].enabled)
    }
}

/// Whether a dictation that reached the Mac some time after the button was let go may still be typed.
///
/// Sent as it is spoken, it gets here a fraction of a second after the release and goes in like the hotkey's. After a
/// lost connection it can be seconds or hours late, and the cursor may be somewhere else by then, even inside the same
/// app. So a late one goes in only while nobody has touched this Mac since the release.
public enum HandheldDelivery: Equatable, Sendable {
    case insert
    /// Kept for Paste Last: the cursor may have moved.
    case late
    /// Kept, and nothing on this Mac's screen has anything to do with it: spoken long ago, or while the Mac was locked.
    /// A password field that has the cursor now was never where it was going, so its words aren't thrown away for one.
    case detached

    /// Later than this it is never typed.
    public static let latest: TimeInterval = 10
    /// Up to this it is on time.
    public static let onTime: TimeInterval = 1

    /// All in seconds before now: the release, the last switch of the app in front, the last key or click here, and
    /// this Afterword's start. One let go before that may have been typed by the Afterword that ran then.
    public init(
        released: TimeInterval, lastAppSwitch: TimeInterval, lastInput: TimeInterval, launched: TimeInterval, isLocked: Bool
    ) {
        if isLocked || released > min(Self.latest, launched) {
            self = .detached
        } else if lastAppSwitch > released, released <= Self.onTime || lastInput > released {
            self = .insert
        } else {
            self = .late
        }
    }
}

/// The devices paired with this Mac, in `Dictation/Handheld/devices.json`. Pairing is done by the device's own
/// installer; only a hash of each token is kept here.
public struct HandheldDevices: Codable, Equatable, Sendable {
    public struct Device: Codable, Equatable, Sendable {
        public var name: String
        public var tokenSHA256: String

        public init(name: String, tokenSHA256: String) {
            self.name = name
            self.tokenSHA256 = tokenSHA256
        }
    }

    public var devices: [Device]

    public init(devices: [Device] = []) { self.devices = devices }

    public static func fileURL(dictationDirectory: URL) -> URL {
        dictationDirectory.appendingPathComponent("Handheld", isDirectory: true).appendingPathComponent("devices.json")
    }

    /// None when the file is missing or unreadable: then nothing listens.
    public static func load(from url: URL) -> HandheldDevices {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(HandheldDevices.self, from: $0) } ?? HandheldDevices()
    }

    /// Compares hashes, so how long it takes says nothing about a token.
    public func device(token: String) -> Device? {
        let hash = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        return devices.first { !$0.tokenSHA256.isEmpty && $0.tokenSHA256 == hash }
    }
}

/// The addresses Tailscale gives out, and this Mac itself. Nothing else gets as far as the token.
public enum HandheldPeer {
    public static func isAllowed(ipv4 address: [UInt8], allowLoopback: Bool = true) -> Bool {
        guard address.count == 4 else { return false }
        return (allowLoopback && address[0] == 127) || (address[0] == 100 && address[1] & 0xC0 == 64)
    }

    public static func isAllowed(ipv6 address: [UInt8], allowLoopback: Bool = true) -> Bool {
        guard address.count == 16 else { return false }
        if address.starts(with: [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]) { return true }
        if address == [UInt8](repeating: 0, count: 15) + [1] { return allowLoopback }
        // An IPv4 peer on a dual-stack socket: ::ffff:a.b.c.d
        return address.starts(with: [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF])
            && isAllowed(ipv4: Array(address.suffix(4)), allowLoopback: allowLoopback)
    }
}
#endif
