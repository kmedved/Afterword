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
    public var id = UUID().uuidString
    public let kind: KeyboardCommandKind
    public let jobID: String
    public var style: DictationStyle = .polished
    public var sentAt = Date().timeIntervalSince1970
    /// The field the dictation started in, carried to its result.
    public var document: UUID?
    /// The field leaves dictation as heard (`KeyboardFieldPolicy.blocksTextCleanup`: logins, URLs,
    /// cards, number pads, and in distribution builds search boxes and terminals), so the app runs
    /// no cleanup tier on it and streams none of it to the hub.
    public var blocksCleanup = false
    /// The field's text on each side of the cursor as the dictation started, for its cleanup. Nil in a field
    /// nothing may be kept of.
    public var textBefore: String?
    public var textAfter: String?
    /// Currently selected text when Select-to-Rewrite Edit Mode is on (nil in literal/secure fields).
    public var selectedText: String?
    /// It started in the Private section (`KeyboardBridge.isPrivateField`): it stays on this device for good, and its
    /// text goes nowhere once the section closes.
    public var isPrivate: Bool?
    #if !AFTERWORD_DISTRIBUTION
    /// Start: the field lets its dictation be kept for training. Stop: false once the tray was tapped.
    public var keepsForTraining: Bool?
    #endif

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
    /// Optional strip notice when warm-session cloud cleanup failed (auth/billing refusal or pause).
    public let cleanupNoticeTitle: String?
    public let cleanupNoticeDetail: String?
    /// Non-nil when this result is a Select-to-Rewrite Edit Mode replacement for `replacedSelection`.
    public let replacedSelection: String?
    /// As in `KeyboardCommand`.
    public var isPrivate: Bool?
    /// When a private one was said: the share sheet is given no earlier ones (`KeyboardBridge.mayPass`).
    public var recordedAt: TimeInterval?
    #if !AFTERWORD_DISTRIBUTION
    public var recentDictationDiagnostic: RecentDictationDiagnostic?
    public var hubDictation: HubHeardDictation?
    #endif

    public init(
        id: String = UUID().uuidString,
        jobID: String,
        text: String,
        style: DictationStyle,
        finishedAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID? = nil,
        cleanupNoticeTitle: String? = nil,
        cleanupNoticeDetail: String? = nil,
        replacedSelection: String? = nil
    ) {
        self.id = id
        self.jobID = jobID
        self.text = text
        self.style = style
        self.finishedAt = finishedAt
        self.document = document
        self.cleanupNoticeTitle = cleanupNoticeTitle
        self.cleanupNoticeDetail = cleanupNoticeDetail
        self.replacedSelection = replacedSelection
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
    /// As in `KeyboardCommand`.
    public var isPrivate: Bool?
    /// When a private one was said: the share sheet is given no earlier ones (`KeyboardBridge.mayPass`).
    public var recordedAt: TimeInterval?
    #if !AFTERWORD_DISTRIBUTION
    public var recentDictationDiagnostic: RecentDictationDiagnostic?
    #endif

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
    /// As in `KeyboardCommand`.
    public let textBefore: String?
    public let textAfter: String?
    public let selectedText: String?
    public var isPrivate: Bool?
    #if !AFTERWORD_DISTRIBUTION
    public var keepsForTraining: Bool?
    #endif

    public init(
        id: String,
        createdAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID?,
        blocksCleanup: Bool = false,
        textBefore: String? = nil,
        textAfter: String? = nil,
        selectedText: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.document = document
        self.blocksCleanup = blocksCleanup
        self.textBefore = textBefore
        self.textAfter = textAfter
        self.selectedText = selectedText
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
    public var style: DictationStyle = .clean
    public var warmEngine = CohereNanoKeyboardPolicy.recommendedEngine()
    /// Automatic engine (CBT-86, on by default): the app sets `warmEngine` (and `parakeetVariant`)
    /// to the best engine installed for this iPhone (`KeyboardAutomaticEngine`) and downloads the
    /// best one on Wi-Fi. Picking an engine in Settings turns it off. Missing in older files: on.
    public var automaticEngine = true
    /// The Parakeet model keyboard dictation uses (in the keyboard, or in the warm session) when
    /// `warmEngine` is `.parakeet`. The keyboard loads it only once Afterword has downloaded it.
    public var parakeetVariant = ParakeetModelCatalog.keyboardDefault
    public var autocorrect = true
    public var swipeTyping = true
    public var haptics = true
    public var autoCapitalization = true
    public var formatting: DictationFormatter.Options = .standard
    public var vocabulary = DictationVocabulary()
    /// Automatic uses the selected text-only provider when keyed and falls back to Fast Local.
    /// Missing tiers are unconfigured. Unknown saved choices stay on device.
    public var hostCleanupTier: DictationCleanupTier = .automatic
    /// Selected model for Automatic and Cloud AI in the keyboard and warm session.
    public var hostCloudModel: CloudTextModel = .gemini35FlashLite
    /// Automatic may use the cloud model (off: only Fast Local).
    public var hostUsesCloudInAutomatic = true
    /// Cleanup also gets the text around the cursor and the other background (`DictationCleanupRequest`).
    public var hostSendsSurroundingContext = true
    /// Settings › Keyboard › Translation: the 中 key (off by default) and how it translates.
    /// Missing in older files, it reads as the defaults (off).
    public var translation: KeyboardTranslationSettings = .default
    /// Select-to-Rewrite Voice Edit Mode: when true and text is selected in a non-literal field,
    /// speaking an instruction rewrites the selection in place with 1-step Strip Undo. Off by default.
    public var editModeEnabled = false

    public static let `default` = KeyboardPreferences()
}

extension KeyboardPreferences {
    public init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        saved.read(.style, into: &style)
        saved.read(.warmEngine, into: &warmEngine)
        saved.read(.automaticEngine, into: &automaticEngine)
        saved.read(.parakeetVariant, into: &parakeetVariant)
        if ParakeetModelCatalog.preset(for: parakeetVariant) == nil { parakeetVariant = Self.default.parakeetVariant }
        saved.read(.autocorrect, into: &autocorrect)
        saved.read(.swipeTyping, into: &swipeTyping)
        saved.read(.haptics, into: &haptics)
        saved.read(.autoCapitalization, into: &autoCapitalization)
        saved.read(.formatting, into: &formatting)
        saved.read(.vocabulary, into: &vocabulary)
        if saved.contains(.hostCleanupTier) {
            hostCleanupTier = .localTagger
            saved.read(.hostCleanupTier, into: &hostCleanupTier)
        }
        var cloudModel: String?
        saved.read(.hostCloudModel, into: &cloudModel)
        hostCloudModel = CloudTextModel(saved: cloudModel, among: CloudTextModel.forCleanup) ?? hostCloudModel
        saved.read(.hostUsesCloudInAutomatic, into: &hostUsesCloudInAutomatic)
        saved.read(.hostSendsSurroundingContext, into: &hostSendsSurroundingContext)
        #if !AFTERWORD_DISTRIBUTION
        // Written before DEC-101, which added this switch. Read here so that the keyboard needs no launch of the app.
        if !saved.contains(.hostUsesCloudInAutomatic) { cloudSettings.replaceEarlierClaudeChoice() }
        #endif
        saved.read(.translation, into: &translation)
        saved.read(.editModeEnabled, into: &editModeEnabled)
    }

    /// The cleanup tier the iPhone runs: iOS has no local loopback LLM endpoint, so a Mac's
    /// `.localLLM` choice stays stored for CloudKit round-tripping while iPhone uses `.automatic`.
    public var effectiveHostCleanupTier: DictationCleanupTier {
        hostCleanupTier == .localLLM ? .automatic : hostCleanupTier
    }

    /// These for a private dictation (`KeyboardBridge.isPrivateField`): the same engine, style and dictionary, with
    /// everything that would send any of it off this iPhone turned off. Every step of the dictation reads them.
    public var onThisDeviceOnly: KeyboardPreferences {
        var local = self
        // Only decides whether the hub hears the dictation too: `warmEngine` stays the engine.
        local.automaticEngine = false
        if hostCleanupTier == .anthropicCloud { local.hostCleanupTier = .automatic }
        local.hostUsesCloudInAutomatic = false
        local.hostSendsSurroundingContext = false
        local.editModeEnabled = false
        return local
    }

    /// The cleanup choices every device shares (`DictationCloudSettings`; setting ignores `modifiedAt`).
    public var cloudSettings: DictationCloudSettings {
        get {
            DictationCloudSettings(
                cleanupTier: hostCleanupTier, cloudModel: hostCloudModel,
                useCloudInAutomatic: hostUsesCloudInAutomatic, sendSurroundingContext: hostSendsSurroundingContext
            )
        }
        set {
            hostCleanupTier = newValue.cleanupTier
            hostCloudModel = newValue.cloudModel
            hostUsesCloudInAutomatic = newValue.useCloudInAutomatic
            hostSendsSurroundingContext = newValue.sendSurroundingContext
        }
    }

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
