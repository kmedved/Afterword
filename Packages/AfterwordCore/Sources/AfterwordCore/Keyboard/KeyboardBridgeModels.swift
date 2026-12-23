import Foundation

// App Group IPC models shared by the Afterword keyboard extension and the containing iPhone app.
// Adapted from MIT-licensed anomalyco/hex `KeyboardBridge` (see THIRD_PARTY_NOTICES.md).

/// What the keyboard shows for dictation, as written by whichever side is doing the work.
public enum KeyboardDictationState: String, Codable, Sendable {
    case offline
    case ready
    case starting
    case recording
    case transcribing
    case failed
}

/// Which speech engine keyboard dictation transcribes with, in the keyboard itself or in the
/// containing app's warm session. Parakeet uses `KeyboardPreferences.parakeetVariant`; Cohere
/// Nano is one pinned model (`CohereNanoKeyboardPolicy`), offered on iPhones with 8 GB or more.
public enum WarmSessionEngine: String, Codable, CaseIterable, Sendable, Identifiable {
    case appleSpeech
    case parakeet
    case cohereNano

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleSpeech: "Apple Speech"
        case .parakeet: "Parakeet"
        case .cohereNano: "Cohere Nano"
        }
    }
}

public enum KeyboardCommandKind: String, Codable, Sendable {
    case start
    case stop
    case cancel
}

/// A command from the keyboard to the containing app's warm session.
public struct KeyboardCommand: Codable, Equatable, Sendable {
    public let id: String
    public let kind: KeyboardCommandKind
    public let jobID: String
    public let style: DictationStyle
    public let sentAt: TimeInterval
    /// The field the dictation started in, carried to its result.
    public let document: UUID?
    /// The field leaves dictation as heard (`KeyboardFieldPolicy.blocksTextCleanup`: logins,
    /// URLs, search boxes, number pads, terminals), so the app runs no cleanup tier on it.
    public let blocksCleanup: Bool

    public init(
        id: String = UUID().uuidString,
        kind: KeyboardCommandKind,
        jobID: String,
        style: DictationStyle = .polished,
        sentAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID? = nil,
        blocksCleanup: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.jobID = jobID
        self.style = style
        self.sentAt = sentAt
        self.document = document
        self.blocksCleanup = blocksCleanup
    }

    /// Commands older than this are ignored by the app (it was suspended when it was sent).
    public static let staleAfter: TimeInterval = 15

    public func isStale(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        now - sentAt > Self.staleAfter
    }
}

/// The containing app's warm-session state, written for the keyboard to read.
public struct KeyboardSnapshot: Codable, Equatable, Sendable {
    public var state: KeyboardDictationState
    /// Wall-clock time of the last write; the app heartbeats at least every second while warm.
    public var heartbeat: TimeInterval
    /// When the warm session closes by itself (0 when it isn't warm).
    public var expiresAt: TimeInterval
    /// 0…1 input level while recording.
    public var audioLevel: Float
    public var jobID: String?
    public var message: String?
    public var messageAt: TimeInterval?

    public init(
        state: KeyboardDictationState,
        heartbeat: TimeInterval,
        expiresAt: TimeInterval,
        audioLevel: Float = 0,
        jobID: String? = nil,
        message: String? = nil,
        messageAt: TimeInterval? = nil
    ) {
        self.state = state
        self.heartbeat = heartbeat
        self.expiresAt = expiresAt
        self.audioLevel = audioLevel
        self.jobID = jobID
        self.message = message
        self.messageAt = messageAt
    }

    public static let offline = KeyboardSnapshot(state: .offline, heartbeat: 0, expiresAt: 0)

    /// A heartbeat older than this means the app was suspended or quit.
    public static let heartbeatWindow: TimeInterval = 3
    /// A recording or transcription whose heartbeat is older than this has no one working on it.
    public static let orphanedJobTimeout: TimeInterval = 6
    /// How long a failure message stays visible in the keyboard.
    public static let messageShownFor: TimeInterval = 8

    /// Whether the warm session can take a dictation now.
    public func isAvailable(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard heartbeat > 0, now - heartbeat < Self.heartbeatWindow else { return false }
        if state == .starting || state == .recording || state == .transcribing { return true }
        return state != .offline && expiresAt > now
    }

    public func isOrphanedJob(at now: TimeInterval) -> Bool {
        guard state == .starting || state == .recording || state == .transcribing else { return false }
        return heartbeat <= 0 || now - heartbeat > Self.orphanedJobTimeout
    }

    public func hasStaleMessage(at now: TimeInterval) -> Bool {
        guard message != nil || state == .failed else { return false }
        guard let messageAt else { return true }
        return now - messageAt > Self.messageShownFor
    }

    /// The snapshot as the keyboard should act on it: an orphaned job or a stale failure reads
    /// as offline, so neither can hold the keyboard in recording or failed.
    public func normalized(at now: TimeInterval = Date().timeIntervalSince1970) -> KeyboardSnapshot {
        var copy = self
        if isOrphanedJob(at: now) {
            copy.state = .offline
            copy.audioLevel = 0
        }
        if copy.hasStaleMessage(at: now) {
            copy.message = nil
            copy.messageAt = nil
            if copy.state == .failed { copy.state = .offline }
        }
        return copy
    }
}

/// A finished dictation's text, written by the warm session for the keyboard to insert.
public struct KeyboardResult: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let jobID: String
    public let text: String
    public let style: DictationStyle
    public let finishedAt: TimeInterval
    /// The field the dictation started in, when the keyboard named one. A keyboard inserts the
    /// result by itself only into that same field (`KeyboardDocument.isSameField`).
    public let document: UUID?

    public init(
        id: String = UUID().uuidString,
        jobID: String,
        text: String,
        style: DictationStyle,
        finishedAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID? = nil
    ) {
        self.id = id
        self.jobID = jobID
        self.text = text
        self.style = style
        self.finishedAt = finishedAt
        self.document = document
    }

    /// A result the keyboard didn't insert by itself stays on offer (as "Paste dictation") this long.
    public static let offerWindow: TimeInterval = 10 * 60

    public func isOfferable(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        !text.isEmpty && now - finishedAt < Self.offerWindow
    }
}

/// An in-keyboard dictation that finished after the keyboard hid. The next keyboard inserts it
/// into the same field while fresh, and offers it as Paste dictation elsewhere or later.
public struct KeyboardHeldDictation: Codable, Equatable, Sendable {
    public let id: String
    public let text: String
    /// The field it was started in (`UITextDocumentProxy.documentIdentifier`).
    public let document: UUID?
    public let finishedAt: TimeInterval
    /// The style it was formatted in (Verbatim goes in with its indentation).
    public let style: DictationStyle?

    public init(
        id: String = UUID().uuidString,
        text: String,
        document: UUID?,
        finishedAt: TimeInterval = Date().timeIntervalSince1970,
        style: DictationStyle? = nil
    ) {
        self.id = id
        self.text = text
        self.document = document
        self.finishedAt = finishedAt
        self.style = style
    }

    /// How long after it finished it still goes straight into its own field.
    public static let insertWindow: TimeInterval = 30

    public enum Delivery: Equatable, Sendable {
        case insert
        case offer
        case expired
    }

    /// Offered for as long as a result is; after that it's dropped.
    public func isExpired(at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        now - finishedAt >= KeyboardResult.offerWindow
    }

    /// Goes straight in only into the very field it was started in: a field either side
    /// couldn't name is never the same one (`KeyboardDocument.isSameField`), so the text is
    /// offered there instead.
    public func delivery(in document: UUID?, at now: TimeInterval = Date().timeIntervalSince1970) -> Delivery {
        guard !isExpired(at: now) else { return .expired }
        let age = now - finishedAt
        let sameField = KeyboardDocument.isSameField(started: self.document, current: document)
        return sameField && age < Self.insertWindow ? .insert : .offer
    }
}

/// Which text field a dictation belongs to (`UITextDocumentProxy.documentIdentifier`).
public enum KeyboardDocument {
    /// Whether text started in `started` may go straight into `current` without asking: both
    /// fields are known and the same. An unknown field on either side never matches, so a
    /// dictation can't land in a different app's field (a password, another chat) unasked.
    public static func isSameField(started: UUID?, current: UUID?) -> Bool {
        guard let started, let current else { return false }
        return started == current
    }

    /// Whether a finished dictation inserts itself (rather than being offered as Paste
    /// dictation): the keyboard is on screen and still in the field the dictation started in.
    public static func autoInserts(isShown: Bool, started: UUID?, current: UUID?) -> Bool {
        isShown && isSameField(started: started, current: current)
    }
}

/// The keyboard's private, single-use permission for one `afterword://keyboard/record` link. The
/// keyboard writes it to the App Group just before opening the link, and the app consumes it
/// before it opens the microphone, so no other app or web page can start Afterword recording by
/// opening a link.
public struct KeyboardHandoffIntent: Codable, Equatable, Sendable {
    /// The link's `job`: a fresh random UUID per handoff.
    public let id: String
    public let createdAt: TimeInterval
    /// The field the keyboard was in when it opened the link.
    public let document: UUID?
    /// That field leaves dictation as heard (`KeyboardCommand.blocksCleanup`).
    public let blocksCleanup: Bool

    public init(
        id: String,
        createdAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID?,
        blocksCleanup: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.document = document
        self.blocksCleanup = blocksCleanup
    }

    /// A handoff older than this is refused (the app took too long to open, or it is a replay).
    public static let maxAge: TimeInterval = KeyboardLaunchRequest.handoffWindow
    /// A handoff dated further ahead than this is refused (clock tampering or a forged file).
    public static let maxFutureSkew: TimeInterval = 5

    public enum Verdict: Equatable, Sendable {
        case accepted(KeyboardHandoffIntent)
        /// No pending handoff: the link didn't come from this keyboard.
        case missing
        /// A pending handoff exists but for another link.
        case mismatched
        /// This handoff was already used.
        case replayed
        case expired
        case futureDated
        /// The link carries no usable timestamp (missing, malformed, or not finite).
        case badTimestamp
    }

    /// The verdict for a link naming `id` at `now`, before single-use is applied.
    public func verify(id: String, at now: TimeInterval) -> Verdict {
        guard self.id == id, !id.isEmpty else { return .mismatched }
        if createdAt - now > Self.maxFutureSkew { return .futureDated }
        if now - createdAt > Self.maxAge { return .expired }
        return .accepted(self)
    }
}

/// Settings shared by the containing app (which edits them) and the keyboard (which reads them).
/// Decoding is tolerant: a missing key keeps its default, so older files keep working.
public struct KeyboardPreferences: Codable, Equatable, Sendable {
    public var style: DictationStyle
    public var warmEngine: WarmSessionEngine
    /// Automatic engine (CBT-86, on by default): the app sets `warmEngine` (and `parakeetVariant`)
    /// to the best engine installed for this iPhone (`KeyboardAutomaticEngine`) and downloads the
    /// best one on Wi-Fi. Picking an engine in Settings turns it off. Missing in older files: on.
    public var automaticEngine: Bool
    /// The Parakeet model keyboard dictation uses (in the keyboard, or in the warm session) when
    /// `warmEngine` is `.parakeet`. The keyboard loads it only once Afterword has downloaded it.
    public var parakeetVariant: String
    public var autocorrect: Bool
    public var swipeTyping: Bool
    public var haptics: Bool
    public var autoCapitalization: Bool
    public var formatting: DictationFormatter.Options
    public var vocabulary: DictationVocabulary
    /// Automatic uses the selected text-only provider when keyed and falls back to Fast Local.
    /// Missing tiers are unconfigured. Unknown saved choices stay on device.
    public var hostCleanupTier: DictationCleanupTier
    /// Selected model for Automatic and Cloud AI in the keyboard and warm session.
    public var hostCloudModel: CloudTextModel
    /// Settings › Keyboard › Translation: the 中 key (off by default) and how it translates.
    /// Missing in older files, it reads as the defaults (off).
    public var translation: KeyboardTranslationSettings

    public init(
        style: DictationStyle = .clean,
        warmEngine: WarmSessionEngine = CohereNanoKeyboardPolicy.recommendedEngine(),
        automaticEngine: Bool = true,
        parakeetVariant: String = ParakeetModelCatalog.keyboardDefault,
        autocorrect: Bool = true,
        swipeTyping: Bool = true,
        haptics: Bool = true,
        autoCapitalization: Bool = true,
        formatting: DictationFormatter.Options = .standard,
        vocabulary: DictationVocabulary = DictationVocabulary(),
        hostCleanupTier: DictationCleanupTier = .automatic,
        hostCloudModel: CloudTextModel = .gemini35FlashLite,
        translation: KeyboardTranslationSettings = .default
    ) {
        self.style = style
        self.warmEngine = warmEngine
        self.automaticEngine = automaticEngine
        self.parakeetVariant = parakeetVariant
        self.autocorrect = autocorrect
        self.swipeTyping = swipeTyping
        self.haptics = haptics
        self.autoCapitalization = autoCapitalization
        self.formatting = formatting
        self.vocabulary = vocabulary
        self.hostCleanupTier = hostCleanupTier
        self.hostCloudModel = hostCloudModel
        self.translation = translation
    }

    public static let `default` = KeyboardPreferences()

    private enum CodingKeys: String, CodingKey {
        case style, warmEngine, parakeetVariant, autocorrect, swipeTyping, haptics
        case autoCapitalization, formatting, vocabulary, hostCleanupTier, hostCloudModel, translation
        case automaticEngine
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = KeyboardPreferences()
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        style = value(.style, defaults.style)
        warmEngine = value(.warmEngine, defaults.warmEngine)
        automaticEngine = value(.automaticEngine, defaults.automaticEngine)
        let variant = value(.parakeetVariant, defaults.parakeetVariant)
        parakeetVariant = ParakeetModelCatalog.preset(for: variant) == nil ? defaults.parakeetVariant : variant
        autocorrect = value(.autocorrect, defaults.autocorrect)
        swipeTyping = value(.swipeTyping, defaults.swipeTyping)
        haptics = value(.haptics, defaults.haptics)
        autoCapitalization = value(.autoCapitalization, defaults.autoCapitalization)
        formatting = value(.formatting, defaults.formatting)
        vocabulary = value(.vocabulary, defaults.vocabulary)
        hostCleanupTier = container.contains(.hostCleanupTier)
            ? value(.hostCleanupTier, .localTagger) : defaults.hostCleanupTier
        let rawCloudModel = (try? container.decodeIfPresent(String.self, forKey: .hostCloudModel)) ?? nil
        hostCloudModel = CloudTextModel(saved: rawCloudModel, among: CloudTextModel.forCleanup) ?? defaults.hostCloudModel
        translation = value(.translation, defaults.translation)
    }
}

extension KeyboardPreferences {
    // Targeted edits, each applied inside `KeyboardBridge.updatePreferences` to the stored
    // preferences, so an edit never writes back a stale copy (a word deleted on one side can't
    // come back from the other side's cached list).

    /// Adds `term` unless it's blank or already there (any capitalization). Returns whether it was added.
    @discardableResult
    public mutating func addTerm(_ term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !vocabulary.terms.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return false }
        vocabulary.terms.append(trimmed)
        return true
    }

    /// Removes these terms (any capitalization).
    public mutating func removeTerms(_ terms: [String]) {
        let removed = Set(terms.map { $0.lowercased() })
        vocabulary.terms.removeAll { removed.contains($0.lowercased()) }
    }

    /// Adds `replacement` if it can ever apply (usable, at most `maxReplacementWords` words).
    @discardableResult
    public mutating func addReplacement(_ replacement: DictationReplacement) -> Bool {
        guard replacement.isUsable, !replacement.isTooLong,
              !vocabulary.replacements.contains(where: { $0.id == replacement.id }) else { return false }
        vocabulary.replacements.append(replacement)
        return true
    }

    public mutating func removeReplacements(ids: Set<UUID>) {
        vocabulary.replacements.removeAll { ids.contains($0.id) }
    }
}

/// `afterword://keyboard/...` deep links from the keyboard into the containing app.
public enum KeyboardLaunchRequest: Equatable, Sendable {
    public static let scheme = "afterword"
    public static let host = "keyboard"
    /// A recording handoff older than this is refused, never a surprise recording.
    public static let handoffWindow: TimeInterval = 10

    /// Opens the keyboard setup screen.
    case setup
    /// Opens Afterword's home screen.
    case home
    /// Starts the session and records job `jobID`, which the keyboard's pending
    /// `KeyboardHandoffIntent` names.
    case startRecording(jobID: String, requestedAt: TimeInterval?, style: DictationStyle?)

    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == Self.host else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            guard let found = query.first(where: { $0.name == name })?.value, !found.isEmpty else { return nil }
            return found
        }
        switch url.path {
        case "/setup":
            self = .setup
        case "/home", "", "/":
            self = .home
        case "/record":
            guard let jobID = value("job") else { return nil }
            self = .startRecording(
                jobID: jobID, requestedAt: value("ts").flatMap(TimeInterval.init), style: value("style").flatMap(DictationStyle.init(rawValue:))
            )
        default:
            return nil
        }
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        var items: [URLQueryItem] = []
        switch self {
        case .setup:
            components.path = "/setup"
        case .home:
            components.path = "/home"
        case .startRecording(let jobID, let requestedAt, let style):
            components.path = "/record"
            items.append(URLQueryItem(name: "job", value: jobID))
            if let style { items.append(URLQueryItem(name: "style", value: style.rawValue)) }
            if let requestedAt { items.append(URLQueryItem(name: "ts", value: String(format: "%.3f", requestedAt))) }
        }
        if !items.isEmpty { components.queryItems = items }
        return components.url!
    }
}
