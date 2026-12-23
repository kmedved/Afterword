import Foundation

/// File-backed App Group store shared by the keyboard extension and the containing app.
///
/// Each value lives in its own small JSON file under `directory`, written atomically
/// (write-to-temp + rename), so a reader in the other process never sees a torn file. Calls are
/// serialized by a lock within a process, and read-modify-writes (preferences, the command queue,
/// handoffs, the pending recordings) by a cross-process `flock` too. Tests point `directory` at a
/// temporary folder.
///
/// Commands, state, preferences, and finished text go through here. Dictation audio doesn't, but
/// for a recording the warm session couldn't transcribe (`pendingAudioDirectory`).
public final class KeyboardBridge: @unchecked Sendable {
    /// Info.plist key holding the App Group identifier (`$(AFTERWORD_APP_GROUP)`).
    public static let appGroupInfoKey = "AfterwordAppGroup"
    /// Subfolder of the App Group container holding the bridge files.
    public static let folderName = "KeyboardBridge"

    enum File: String, CaseIterable {
        case preferences = "preferences.json"
        case command = "command.json"
        case snapshot = "snapshot.json"
        case result = "result.json"
        case consumedResult = "consumed-result.json"
        case heldDictation = "held-dictation.json"
        case pendingRecording = "pending-recording.json"
        case fullAccess = "full-access.json"
        case consumedHandoffs = "consumed-handoffs.json"
        case lastDictation = "last-dictation.json"
    }

    /// One file per pending handoff (`<id>.json`), so claiming one never touches another.
    static let handoffsFolder = "handoffs"
    /// The cross-process lock file: `flock` on it serializes the app's and the keyboard's
    /// read-modify-write of preferences, the command queue, handoffs, and the pending recordings.
    static let lockFileName = ".bridge.lock"
    /// The WAVs of pending recordings the warm session handed over (`pendingAudioDirectory`).
    static let pendingAudioFolder = "pending-audio"

    /// Exclusive per-result claim files (`<resultID>.claim`).
    static let claimsFolder = "claims"
    /// How many commands `command.json` keeps; the app reads every one after its cursor.
    public static let commandQueueLimit = 8
    /// How many used handoff ids are remembered to refuse replays.
    static let consumedHandoffLimit = 32

    public let directory: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    public init(directory: URL) {
        self.directory = directory
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
    }

    /// The bridge in the App Group named by `appGroup`, or nil when the container is unavailable
    /// (e.g. the keyboard runs without Full Access or the entitlement is missing).
    public convenience init?(appGroup: String, fileManager: FileManager = .default) {
        guard let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else { return nil }
        self.init(directory: container.appendingPathComponent(Self.folderName, isDirectory: true))
    }

    /// The bridge for this process's App Group (read from Info.plist).
    public static func shared(bundle: Bundle = .main) -> KeyboardBridge? {
        guard let group = appGroupIdentifier(bundle: bundle) else { return nil }
        return KeyboardBridge(appGroup: group)
    }

    /// The App Group from `bundle`'s Info.plist, ignoring an unexpanded build setting.
    public static func appGroupIdentifier(bundle: Bundle = .main) -> String? {
        guard let value = bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    // MARK: Preferences

    public var preferences: KeyboardPreferences {
        read(.preferences) ?? .default
    }

    public func setPreferences(_ preferences: KeyboardPreferences) {
        write(preferences, to: .preferences)
    }

    /// Reads, mutates, and writes the preferences under the in-process lock and the
    /// cross-process file lock, so a change made by the keyboard at the same moment as one
    /// made by the app is never lost.
    @discardableResult
    public func updatePreferences(_ change: (inout KeyboardPreferences) -> Void) -> KeyboardPreferences {
        withExclusiveAccess(onLockFailure: { self.unlockedRead(.preferences) ?? .default }) {
            var value: KeyboardPreferences = unlockedRead(.preferences) ?? .default
            change(&value)
            unlockedWrite(value, to: .preferences)
            return value
        }
    }

    // MARK: Commands (keyboard -> app)

    /// Appends a command to the queue (the newest `commandQueueLimit` are kept), so a quick
    /// start-then-stop never loses the start before the app reads it.
    @discardableResult
    public func send(
        _ kind: KeyboardCommandKind,
        jobID: String,
        style: DictationStyle? = nil,
        sentAt: TimeInterval = Date().timeIntervalSince1970,
        document: UUID? = nil,
        blocksCleanup: Bool = false
    ) -> KeyboardCommand {
        let style = style ?? preferences.style
        let command = KeyboardCommand(
            kind: kind, jobID: jobID, style: style, sentAt: sentAt, document: document, blocksCleanup: blocksCleanup
        )
        withExclusiveAccess(onLockFailure: { () }) {
            var queue = unlockedCommandQueue()
            queue.append(command)
            unlockedWrite(Array(queue.suffix(Self.commandQueueLimit)), to: .command)
        }
        return command
    }

    /// The queued commands, oldest first.
    public func commandQueue() -> [KeyboardCommand] {
        lock.lock()
        defer { lock.unlock() }
        return unlockedCommandQueue()
    }

    /// The commands after the one with id `cursor`, oldest first. With no cursor, or one no
    /// longer in the queue, every queued command is new.
    public func commands(after cursor: String?) -> [KeyboardCommand] {
        let queue = commandQueue()
        guard let cursor, let index = queue.lastIndex(where: { $0.id == cursor }) else { return queue }
        return Array(queue[(index + 1)...])
    }

    public func latestCommand() -> KeyboardCommand? {
        commandQueue().last
    }

    /// Reads the queue, accepting the single-command file older builds wrote.
    private func unlockedCommandQueue() -> [KeyboardCommand] {
        if let queue: [KeyboardCommand] = unlockedRead(.command) { return queue }
        if let single: KeyboardCommand = unlockedRead(.command) { return [single] }
        return []
    }

    // MARK: Handoff (keyboard -> app, single use)

    /// Records the keyboard's permission for the link it is about to open
    /// (`KeyboardHandoffIntent`) in its own file, pruning ones too old to be used. Returns false
    /// when it couldn't be written (the link must not be opened then).
    @discardableResult
    public func registerHandoff(_ intent: KeyboardHandoffIntent, at now: Date = Date()) -> Bool {
        guard let target = handoffURL(for: intent.id), let data = try? encoder.encode(intent) else { return false }
        return withExclusiveAccess(onLockFailure: { false }) {
            let folder = target.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                pruneHandoffs(in: folder, now: now)
                try data.write(to: target, options: [.atomic])
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                return true
            } catch {
                return false
            }
        }
    }

    /// The pending handoff with this id, if any.
    public func pendingHandoff(id: String) -> KeyboardHandoffIntent? {
        guard let target = handoffURL(for: id) else { return nil }
        return withExclusiveAccess(onLockFailure: { nil }) {
            guard let data = try? Data(contentsOf: target) else { return nil }
            return try? decoder.decode(KeyboardHandoffIntent.self, from: data)
        }
    }

    /// Verifies a link against the keyboard's pending handoff with the same id and, when both
    /// hold, consumes it so it can never be used again. The link's own timestamp must be present
    /// and fresh (`KeyboardLaunchRequest.handoffWindow`, at most `maxFutureSkew` ahead), and the
    /// intent must agree with it. Only that id's file is ever claimed, so a newer handoff written
    /// at the same moment is never consumed or overwritten.
    public func consumeHandoff(
        id: String?,
        kind: KeyboardHandoffIntent.Kind,
        requestedAt: TimeInterval?,
        at now: TimeInterval = Date().timeIntervalSince1970
    ) -> KeyboardHandoffIntent.Verdict {
        guard let id, let target = handoffURL(for: id) else { return .missing }
        guard let requestedAt, requestedAt.isFinite else { return .badTimestamp }
        if requestedAt - now > KeyboardHandoffIntent.maxFutureSkew { return .futureDated }
        if now - requestedAt > KeyboardLaunchRequest.handoffWindow { return .expired }
        return withExclusiveAccess(onLockFailure: { .missing }) {
            let consumed: [String] = unlockedRead(.consumedHandoffs) ?? []
            if consumed.contains(id) { return .replayed }
            guard let data = try? Data(contentsOf: target),
                  let pending = try? decoder.decode(KeyboardHandoffIntent.self, from: data) else { return .missing }
            guard pending.id == id, pending.kind == kind else { return .mismatched }
            // Verify timestamp agreement and freshness BEFORE renaming/consuming the real intent,
            // so a forged link with a disagreeing timestamp cannot destroy a valid handoff.
            guard abs(pending.createdAt - requestedAt) <= KeyboardHandoffIntent.maxFutureSkew else { return .mismatched }
            let previewVerdict = pending.verify(id: id, kind: kind, at: now)
            guard case .accepted = previewVerdict else { return previewVerdict }

            // Claim this id's file by renaming it away (atomic across processes).
            let claimed = target.deletingLastPathComponent()
                .appendingPathComponent("\(id).\(UUID().uuidString).claiming", isDirectory: false)
            guard rename(target.path, claimed.path) == 0 else { return .replayed }
            defer { try? FileManager.default.removeItem(at: claimed) }
            guard let claimedData = try? Data(contentsOf: claimed),
                  let intent = try? decoder.decode(KeyboardHandoffIntent.self, from: claimedData) else { return .missing }
            guard abs(intent.createdAt - requestedAt) <= KeyboardHandoffIntent.maxFutureSkew else { return .mismatched }
            let finalVerdict = intent.verify(id: id, kind: kind, at: now)
            guard case .accepted = finalVerdict else { return finalVerdict }
            unlockedWrite(Array((consumed + [intent.id]).suffix(Self.consumedHandoffLimit)), to: .consumedHandoffs, privateFile: true)
            return finalVerdict
        }
    }

    /// The handoff file for `id`, or nil for an id that isn't a plain token (never a path).
    func handoffURL(for id: String) -> URL? {
        guard Self.isPlainToken(id) else { return nil }
        return directory
            .appendingPathComponent(Self.handoffsFolder, isDirectory: true)
            .appendingPathComponent("\(id).json", isDirectory: false)
    }

    /// Handoffs (and abandoned claims) past every window are deleted.
    private func pruneHandoffs(in folder: URL, now: Date) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = now.addingTimeInterval(-(KeyboardHandoffIntent.maxAge + 2 * KeyboardHandoffIntent.maxFutureSkew))
        for file in files {
            let modified = (try? file.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }

    static func isPlainToken(_ value: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return !value.isEmpty && value.count <= 128
            && value.unicodeScalars.allSatisfy { allowed.contains($0) && $0.isASCII }
    }

    // MARK: Snapshot (app -> keyboard)

    public func writeSnapshot(_ snapshot: KeyboardSnapshot) {
        write(snapshot, to: .snapshot)
    }

    public func snapshot() -> KeyboardSnapshot {
        read(.snapshot) ?? .offline
    }

    // MARK: Results (app -> keyboard)

    public func publishResult(_ result: KeyboardResult) {
        write(result, to: .result)
    }

    public func latestResult() -> KeyboardResult? {
        read(.result)
    }

    /// The newest result no keyboard has claimed yet, if still offerable.
    public func pendingResult(at now: TimeInterval = Date().timeIntervalSince1970) -> KeyboardResult? {
        lock.lock()
        defer { lock.unlock() }
        guard let result: KeyboardResult = unlockedRead(.result), result.isOfferable(at: now) else { return nil }
        return unlockedIsClaimed(result.id) ? nil : result
    }

    /// Claims `resultID` for insertion. Exactly one caller wins, across processes: the claim is
    /// an exclusively created file (`O_CREAT | O_EXCL`), so two keyboards (or a keyboard and the
    /// sandbox) polling the same result never both insert it. Returns false when it was claimed.
    @discardableResult
    public func claimResult(_ resultID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let claim = claimURL(for: resultID) else { return false }
        let claims = claim.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: claims, withIntermediateDirectories: true)
        } catch {
            return false
        }
        pruneClaims(in: claims)
        let descriptor = open(claim.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        unlockedWrite(resultID, to: .consumedResult)
        return true
    }

    /// Whether some keyboard already claimed `resultID`.
    public func isResultClaimed(_ resultID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return unlockedIsClaimed(resultID)
    }

    private func unlockedIsClaimed(_ resultID: String) -> Bool {
        if let claim = claimURL(for: resultID), FileManager.default.fileExists(atPath: claim.path) { return true }
        let consumed: String? = unlockedRead(.consumedResult)
        return consumed == resultID
    }

    /// The claim file for `resultID`, or nil for an id that isn't a plain token (never a path).
    func claimURL(for resultID: String) -> URL? {
        guard Self.isPlainToken(resultID) else { return nil }
        return directory
            .appendingPathComponent(Self.claimsFolder, isDirectory: true)
            .appendingPathComponent("\(resultID).claim", isDirectory: false)
    }

    /// Claims outlive their result's offer window by a minute, then go.
    private func pruneClaims(in claims: URL, now: Date = Date()) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: claims, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = now.addingTimeInterval(-(KeyboardResult.offerWindow + 60))
        for file in files where file.pathExtension == "claim" {
            let modified = (try? file.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? FileManager.default.removeItem(at: file) }
        }
    }

    // MARK: Held dictation (keyboard -> next keyboard)

    public var heldDictation: KeyboardHeldDictation? {
        read(.heldDictation)
    }

    public func setHeldDictation(_ held: KeyboardHeldDictation?) {
        if let held {
            write(held, to: .heldDictation)
        } else {
            remove(.heldDictation)
        }
    }

    /// Holds `held` unless another dictation's text is still waiting there to be typed, pasted,
    /// or dismissed: there's room for one, and an earlier one's audio is already gone. Checked and
    /// written under the cross-process file lock, then read back. Returns whether it's on disk.
    public func holdDictation(_ held: KeyboardHeldDictation, at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        withExclusiveAccess(onLockFailure: { false }) {
            if let waiting: KeyboardHeldDictation = unlockedRead(.heldDictation), waiting.id != held.id, !waiting.isExpired(at: now) {
                return false
            }
            unlockedWrite(held, to: .heldDictation)
            let stored: KeyboardHeldDictation? = unlockedRead(.heldDictation)
            return stored?.id == held.id && stored?.text == held.text
        }
    }

    /// Forgets the held dictation if it is still `id` (a newer one is left alone), checked and
    /// removed under the cross-process file lock, like `clearPendingRecording(id:)`. Returns
    /// whether it went (false when it couldn't be removed: it's still held).
    @discardableResult
    public func clearHeldDictation(id: String) -> Bool {
        withExclusiveAccess(onLockFailure: { false }) {
            guard let current: KeyboardHeldDictation = unlockedRead(.heldDictation), current.id == id else { return false }
            do {
                try FileManager.default.removeItem(at: url(for: .heldDictation))
            } catch {
                return false
            }
            return true
        }
    }

    // MARK: Pending recordings (keyboard or warm session -> keyboard)

    /// The recordings being transcribed or not transcribed yet (`KeyboardPendingRecording`),
    /// oldest first: their records only.
    public var pendingRecordings: [KeyboardPendingRecording] {
        lock.lock()
        defer { lock.unlock() }
        return unlockedPendingRecordings()
    }

    /// Where the warm session leaves the audio of a recording it couldn't transcribe
    /// (`KeyboardPendingRecording.Place.appGroup`). A keyboard's own recordings stay in its
    /// temporary folder.
    public var pendingAudioDirectory: URL {
        directory.appendingPathComponent(Self.pendingAudioFolder, isDirectory: true)
    }

    /// Saves `recording` beside the others, in place of its own earlier record. Runs under the
    /// cross-process file lock, like `clearPendingRecording(id:)`, so keyboards and the app
    /// changing the list at the same moment never lose one another's. Returns whether the list on
    /// disk names it.
    @discardableResult
    public func savePendingRecording(_ recording: KeyboardPendingRecording) -> Bool {
        withExclusiveAccess(onLockFailure: { false }) {
            var recordings = unlockedPendingRecordings().filter { $0.id != recording.id }
            let index = recordings.firstIndex { $0.recordedAt > recording.recordedAt } ?? recordings.endIndex
            recordings.insert(recording, at: index)
            unlockedWrite(recordings, to: .pendingRecording, privateFile: true)
            return unlockedPendingRecordings().contains { $0.id == recording.id }
        }
    }

    /// Forgets the pending recording `id` (the others stay), checked and removed under the
    /// cross-process file lock. Returns whether it was there.
    @discardableResult
    public func clearPendingRecording(id: String) -> Bool {
        withExclusiveAccess(onLockFailure: { false }) {
            let recordings = unlockedPendingRecordings()
            let others = recordings.filter { $0.id != id }
            guard others.count < recordings.count else { return false }
            if others.isEmpty {
                try? FileManager.default.removeItem(at: url(for: .pendingRecording))
            } else {
                unlockedWrite(others, to: .pendingRecording, privateFile: true)
            }
            return true
        }
    }

    /// Reads the list, accepting the single record older builds wrote.
    private func unlockedPendingRecordings() -> [KeyboardPendingRecording] {
        if let recordings: [KeyboardPendingRecording] = unlockedRead(.pendingRecording) { return recordings }
        if let single: KeyboardPendingRecording = unlockedRead(.pendingRecording) { return [single] }
        return []
    }

    // MARK: Last dictation status (keyboard -> app diagnostics)

    /// Records which engine the last keyboard dictation used, why it fell back (if it did), and
    /// how long Done took to reach the field, for Settings diagnostics. Never transcript text.
    public func recordLastDictationStatus(_ status: KeyboardLastDictationStatus) {
        write(status, to: .lastDictation, privateFile: true)
    }

    /// The last keyboard dictation's engine and timing, if one was recorded.
    public var lastDictationStatus: KeyboardLastDictationStatus? {
        read(.lastDictation)
    }

    // MARK: Full Access (keyboard -> app)

    public struct FullAccessReport: Codable, Equatable, Sendable {
        public var isOn: Bool
        public var at: TimeInterval
    }

    /// Only the keyboard knows whether it has Full Access; it reports here so Settings can show it.
    public func recordFullAccess(_ isOn: Bool, at time: TimeInterval = Date().timeIntervalSince1970) {
        write(FullAccessReport(isOn: isOn, at: time), to: .fullAccess)
    }

    public var fullAccessReport: FullAccessReport? {
        read(.fullAccess)
    }

    // MARK: Files

    func url(for file: File) -> URL {
        directory.appendingPathComponent(file.rawValue, isDirectory: false)
    }

    /// Runs `body` under the in-process lock and an exclusive `flock` on the bridge's lock file,
    /// so the app and the keyboard (two processes) never interleave a read-modify-write. If the
    /// lock file cannot be opened or locked (e.g. no App Group access or a corrupted lock path),
    /// `body` does not run and `fallback()` is returned instead so unlocked writes never race.
    private func withExclusiveAccess<T>(onLockFailure fallback: () -> T, _ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = directory.appendingPathComponent(Self.lockFileName, isDirectory: false).path
        let descriptor = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return fallback() }
        defer { close(descriptor) }
        var locked = false
        while true {
            if flock(descriptor, LOCK_EX) == 0 {
                locked = true
                break
            }
            if errno != EINTR { break }
        }
        guard locked else { return fallback() }
        defer { _ = flock(descriptor, LOCK_UN) }
        return body()
    }

    private func read<T: Decodable>(_ file: File) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return unlockedRead(file)
    }

    private func write<T: Encodable>(_ value: T, to file: File, privateFile: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        unlockedWrite(value, to: file, privateFile: privateFile)
    }

    private func remove(_ file: File) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url(for: file))
    }

    private func unlockedRead<T: Decodable>(_ file: File) -> T? {
        guard let data = try? Data(contentsOf: url(for: file)) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    private func unlockedWrite<T: Encodable>(_ value: T, to file: File, privateFile: Bool = false) {
        guard let data = try? encoder.encode(value) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = url(for: file)
            try data.write(to: target, options: [.atomic])
            if privateFile {
                // Owner-only; the App Group's two processes run as the same user.
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            }
        } catch {
            // The App Group can refuse writes (keyboard without Full Access); callers treat a
            // missing value as the default, so there is nothing more to do here.
        }
    }
}

/// Cross-process wake-ups between the keyboard and the containing app (Darwin notifications
/// carry no payload; the receiver reads the bridge files).
public enum KeyboardBridgeSignal: String, CaseIterable, Sendable {
    /// The keyboard wrote a new command.
    case command = "afterword.keyboard.command"
    /// The app wrote a new snapshot or result, or a keyboard held a dictation.
    case snapshot = "afterword.keyboard.snapshot"
    /// Either side changed preferences.
    case preferences = "afterword.keyboard.preferences"

    #if os(iOS) || os(macOS)
    public func post() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(rawValue as CFString),
            nil,
            nil,
            true
        )
    }
    #endif
}

#if os(iOS) || os(macOS)
/// Observes one `KeyboardBridgeSignal` and calls `handler` on the main queue. Stops observing on
/// deinit.
///
/// The Darwin center gets an integer token, never a pointer to this object: a notification
/// already in flight when the observer deinits finds no token in the registry and does
/// nothing, instead of dereferencing a freed object.
public final class KeyboardBridgeSignalObserver: @unchecked Sendable {
    public let signal: KeyboardBridgeSignal
    private let token: Int

    public init(_ signal: KeyboardBridgeSignal, handler: @escaping @Sendable () -> Void) {
        self.signal = signal
        token = SignalObserverRegistry.register(handler)
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            UnsafeRawPointer(bitPattern: token),
            { _, observer, _, _, _ in
                guard let observer, let handler = SignalObserverRegistry.handler(for: Int(bitPattern: observer)) else { return }
                DispatchQueue.main.async { handler() }
            },
            signal.rawValue as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        SignalObserverRegistry.unregister(token)
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            UnsafeRawPointer(bitPattern: token),
            CFNotificationName(signal.rawValue as CFString),
            nil
        )
    }
}

/// Live signal observers by token, under a lock.
enum SignalObserverRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var nextToken = 1
    nonisolated(unsafe) private static var handlers: [Int: @Sendable () -> Void] = [:]

    static func register(_ handler: @escaping @Sendable () -> Void) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let token = nextToken
        nextToken += 1
        handlers[token] = handler
        return token
    }

    static func handler(for token: Int) -> (@Sendable () -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[token]
    }

    static func unregister(_ token: Int) {
        lock.lock()
        defer { lock.unlock() }
        handlers[token] = nil
    }

    static var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return handlers.count
    }
}
#endif
