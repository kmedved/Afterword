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
        /// Apart, so a dictation in the next app doesn't replace one that waits for Afterword to come back.
        case privateResult = "private-result.json"
        case heldDictation = "held-dictation.json"
        case pendingRecording = "pending-recording.json"
        case fullAccess = "full-access.json"
        case consumedHandoffs = "consumed-handoffs.json"
        case privateField = "private-field.json"
        case privateShare = "private-share.json"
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
    private let encoder = JSONEncoder(.sortedKeys)
    private let decoder = JSONDecoder()

    public init(directory: URL) {
        self.directory = directory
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
        bundle.buildSetting(appGroupInfoKey)
    }

    // MARK: Preferences

    public var preferences: KeyboardPreferences {
        read(.preferences) ?? .default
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

    /// The keyboard can write its own preferences while the app awaits the sync ledger.
    public func applySyncedCloudSettings(
        _ pending: DictationCloudSettings, ifUnchangedFrom local: DictationCloudSettings
    ) -> Bool {
        withExclusiveAccess(onLockFailure: { false }) {
            var value: KeyboardPreferences = unlockedRead(.preferences) ?? .default
            guard value.cloudSettings == local else { return false }
            value.cloudSettings = pending
            unlockedWrite(value, to: .preferences)
            // A refused App Group write must be tried again next time.
            let stored: KeyboardPreferences? = unlockedRead(.preferences)
            return stored?.cloudSettings.hasSameChoices(as: pending) == true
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
        blocksCleanup: Bool = false,
        textBefore: String? = nil,
        textAfter: String? = nil,
        selectedText: String? = nil,
        adjust: (inout KeyboardCommand) -> Void = { _ in }
    ) -> KeyboardCommand {
        let style = style ?? preferences.style
        var command = KeyboardCommand(
            kind: kind, jobID: jobID, style: style, sentAt: sentAt, document: document, blocksCleanup: blocksCleanup,
            textBefore: textBefore, textAfter: textAfter, selectedText: selectedText
        )
        adjust(&command)
        withExclusiveAccess(onLockFailure: { () }) {
            let queue: [KeyboardCommand] = (unlockedRead(.command) ?? []) + [command]
            unlockedWrite(Array(queue.suffix(Self.commandQueueLimit)), to: .command)
        }
        return command
    }

    /// The queued commands, oldest first.
    public func commandQueue() -> [KeyboardCommand] {
        read(.command) ?? []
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
                // Those past every window, and abandoned claims, go.
                folder.removeContents(changedBefore: now.addingTimeInterval(-(KeyboardHandoffIntent.maxAge + 2 * KeyboardHandoffIntent.maxFutureSkew)))
                try data.writePrivately(to: target)
                return true
            } catch {
                return false
            }
        }
    }

    /// Verifies a link against the keyboard's pending handoff with the same id and, when both
    /// hold, consumes it so it can never be used again. The link's own timestamp must be present
    /// and fresh (`KeyboardLaunchRequest.handoffWindow`, at most `maxFutureSkew` ahead), and the
    /// intent must agree with it; a link refused for either leaves the intent for the real one.
    public func consumeHandoff(
        id: String,
        requestedAt: TimeInterval?,
        at now: TimeInterval = Date().timeIntervalSince1970
    ) -> KeyboardHandoffIntent.Verdict {
        guard let target = handoffURL(for: id) else { return .missing }
        guard let requestedAt, requestedAt.isFinite else { return .badTimestamp }
        if requestedAt - now > KeyboardHandoffIntent.maxFutureSkew { return .futureDated }
        if now - requestedAt > KeyboardLaunchRequest.handoffWindow { return .expired }
        return withExclusiveAccess(onLockFailure: { .missing }) {
            let consumed: [String] = unlockedRead(.consumedHandoffs) ?? []
            if consumed.contains(id) { return .replayed }
            guard let data = try? Data(contentsOf: target),
                  let intent = try? decoder.decode(KeyboardHandoffIntent.self, from: data) else { return .missing }
            guard abs(intent.createdAt - requestedAt) <= KeyboardHandoffIntent.maxFutureSkew else { return .mismatched }
            let verdict = intent.verify(id: id, at: now)
            guard case .accepted = verdict else { return verdict }
            guard (try? FileManager.default.removeItem(at: target)) != nil else { return .replayed }
            unlockedWrite(Array((consumed + [id]).suffix(Self.consumedHandoffLimit)), to: .consumedHandoffs, privateFile: true)
            return verdict
        }
    }

    /// The handoff file for `id`, or nil for an id that isn't a plain token (never a path).
    func handoffURL(for id: String) -> URL? {
        guard Self.isPlainToken(id) else { return nil }
        return directory
            .appendingPathComponent(Self.handoffsFolder, isDirectory: true)
            .appendingPathComponent("\(id).json", isDirectory: false)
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

    // MARK: Private section (app -> keyboard)

    private struct PrivateField: Codable {
        var until: TimeInterval
        /// Another app is in front for now. What waits in the section waits until then for Afterword to come back.
        var keepsTextUntil: TimeInterval?
    }

    /// Says that Afterword's Private section is on screen until `until`, renewed every few seconds while it is (so
    /// an app that was ended can't leave it on), or nil as it closes. Private text still waiting here goes as it
    /// closes, and what an ended app left as it opens. With `keepingTextUntil` the section is only out of sight: the
    /// text stays, for no one to have, until Afterword is back in front. A keyboard on screen hears about a change at
    /// once. Returns whether the keyboard will read it that way.
    @discardableResult
    public func setPrivateField(until: Date?, keepingTextUntil: Date? = nil) -> Bool {
        let wasOn = isPrivateSectionOpen()
        if until != nil || keepingTextUntil != nil {
            if !keepsPrivateText() { forgetPrivateText() }
            write(
                PrivateField(until: until?.timeIntervalSince1970 ?? 0, keepsTextUntil: keepingTextUntil?.timeIntervalSince1970), to: .privateField
            )
        } else {
            try? FileManager.default.removeItem(at: url(for: .privateField))
            forgetPrivateText()
        }
        let isOn = isPrivateSectionOpen()
        #if os(iOS) || os(macOS)
        if isOn != wasOn { KeyboardBridgeSignal.privateField.post() }
        #endif
        return isOn == (until.map { $0 > Date() } ?? false)
    }

    private struct PrivateShare: Codable {
        var from: TimeInterval
        var until: TimeInterval
    }

    /// The same for a note that is written for the Private section in the share sheet, since `start`, or nil once it isn't. The
    /// section can lock meanwhile, so neither changes what the other said. The section is not open then: of private text the
    /// share sheet gets only what was said since `start`.
    public func setPrivateShare(from start: Date, until: Date?) {
        let wasOn = privateShareStart() != nil
        if let until {
            write(PrivateShare(from: start.timeIntervalSince1970, until: until.timeIntervalSince1970), to: .privateShare)
        } else {
            try? FileManager.default.removeItem(at: url(for: .privateShare))
            if !keepsPrivateText() { forgetPrivateText() }
        }
        #if os(iOS) || os(macOS)
        if wasOn != (privateShareStart() != nil) { KeyboardBridgeSignal.privateField.post() }
        #endif
    }

    /// Whether what's typed or dictated now is for the Private section: nothing of it is learned, kept or sent. A
    /// dictation that starts then is private for good (`isPrivate`). Two small files, usually missing: cheap enough
    /// to ask before every write.
    public func isPrivateField(now: Date = Date()) -> Bool {
        isPrivateSectionOpen(now: now) || privateShareStart(now: now) != nil
    }

    /// Whether the section itself is on screen, unlocked.
    public func isPrivateSectionOpen(now: Date = Date()) -> Bool {
        (privateField?.until ?? 0) > now.timeIntervalSince1970
    }

    private func privateShareStart(now: Date = Date()) -> TimeInterval? {
        guard access(url(for: .privateShare).path, F_OK) == 0, let share: PrivateShare = read(.privateShare) else { return nil }
        return share.until > now.timeIntervalSince1970 ? share.from : nil
    }

    /// Whether private text still waiting here may be asked for yet: the section is on screen, or was a moment ago.
    public func keepsPrivateText(now: Date = Date()) -> Bool {
        privateField.map { max($0.until, $0.keepsTextUntil ?? 0) > now.timeIntervalSince1970 } ?? false
    }

    private var privateField: PrivateField? {
        access(url(for: .privateField).path, F_OK) == 0 ? read(.privateField) : nil
    }

    /// Drops the private text still waiting here to be typed or pasted, but for what was said in the share sheet that is open.
    public func forgetPrivateText() {
        let start = privateShareStart()
        func isOfShare(_ recordedAt: TimeInterval?) -> Bool { start.map { (recordedAt ?? 0) >= $0 } ?? false }
        withExclusiveAccess(onLockFailure: { () }) {
            let result: KeyboardResult? = unlockedRead(.privateResult)
            if !isOfShare(result?.recordedAt) { try? FileManager.default.removeItem(at: url(for: .privateResult)) }
            if let held: KeyboardHeldDictation = unlockedRead(.heldDictation), held.isPrivate == true, !isOfShare(held.recordedAt) {
                try? FileManager.default.removeItem(at: url(for: .heldDictation))
            }
        }
    }

    /// Whether what was said at `recordedAt` may be typed, offered or tried again now. If it is private, only in the open
    /// section, or in the share sheet it was said in.
    public func mayPass(isPrivate: Bool?, recordedAt: TimeInterval?, now: Date = Date()) -> Bool {
        if isPrivate != true || isPrivateSectionOpen(now: now) { return true }
        guard let start = privateShareStart(now: now), let recordedAt else { return false }
        return recordedAt >= start
    }

    // MARK: Results (app -> keyboard)

    /// Returns whether the result reads back, so a keyboard finds it.
    @discardableResult
    public func publishResult(_ result: KeyboardResult) -> Bool {
        guard mayPass(isPrivate: result.isPrivate, recordedAt: result.recordedAt) else { return false }
        let file: File = result.isPrivate == true ? .privateResult : .result
        return lock.withLock {
            unlockedWrite(result, to: file)
            return unlockedRead(file) == result
        }
    }

    /// The newest result no keyboard has claimed yet, if still offerable.
    public func pendingResult(at now: TimeInterval = Date().timeIntervalSince1970) -> KeyboardResult? {
        [File.privateResult, .result].lazy.compactMap { file -> KeyboardResult? in
            guard let result: KeyboardResult = self.read(file), result.isOfferable(at: now),
                  self.mayPass(isPrivate: result.isPrivate, recordedAt: result.recordedAt, now: Date(timeIntervalSince1970: now)),
                  let claim = self.claimURL(for: result.id), !FileManager.default.fileExists(atPath: claim.path) else { return nil }
            return result
        }.first
    }

    /// Claims `resultID` for insertion. Exactly one caller wins, across processes: the claim is
    /// an exclusively created file (`O_CREAT | O_EXCL`), so two keyboards (or a keyboard and the
    /// sandbox) polling the same result never both insert it. Returns false when it was claimed.
    @discardableResult
    public func claimResult(_ resultID: String) -> Bool {
        guard let claim = claimURL(for: resultID) else { return false }
        let claims = claim.deletingLastPathComponent()
        guard (try? FileManager.default.createDirectory(at: claims, withIntermediateDirectories: true)) != nil else { return false }
        // Claims outlive their result's offer window by a minute.
        claims.removeContents(changedBefore: Date().addingTimeInterval(-(KeyboardResult.offerWindow + 60)))
        let descriptor = open(claim.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        // Its text is where it belongs now: a private one doesn't stay here too.
        if let result: KeyboardResult = read(.privateResult), result.id == resultID {
            try? FileManager.default.removeItem(at: url(for: .privateResult))
        }
        return true
    }

    /// The claim file for `resultID`, or nil for an id that isn't a plain token (never a path).
    func claimURL(for resultID: String) -> URL? {
        guard Self.isPlainToken(resultID) else { return nil }
        return directory
            .appendingPathComponent(Self.claimsFolder, isDirectory: true)
            .appendingPathComponent("\(resultID).claim", isDirectory: false)
    }

    // MARK: Held dictation (keyboard -> next keyboard)

    public var heldDictation: KeyboardHeldDictation? {
        guard let held: KeyboardHeldDictation = read(.heldDictation),
              mayPass(isPrivate: held.isPrivate, recordedAt: held.recordedAt) else { return nil }
        return held
    }

    /// Holds `held` unless another dictation's text is still waiting there to be typed, pasted,
    /// or dismissed: there's room for one, and an earlier one's audio is already gone. Checked and
    /// written under the cross-process file lock, then read back. Returns whether it's on disk.
    public func holdDictation(_ held: KeyboardHeldDictation, at now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard mayPass(isPrivate: held.isPrivate, recordedAt: held.recordedAt) else { return false }
        return withExclusiveAccess(onLockFailure: { false }) {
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
            return (try? FileManager.default.removeItem(at: url(for: .heldDictation))) != nil
        }
    }

    // MARK: Pending recordings (keyboard or warm session -> keyboard)

    /// The recordings being transcribed or not transcribed yet (`KeyboardPendingRecording`),
    /// oldest first: their records only. None while their list can't be read.
    public var pendingRecordings: [KeyboardPendingRecording] {
        readPendingRecordings() ?? []
    }

    /// `pendingRecordings`, or nil while there's a list that can't be read (say, before the iPhone
    /// is first unlocked): no WAV may be taken for one it doesn't name until it can.
    public func readPendingRecordings() -> [KeyboardPendingRecording]? {
        lock.withLock { unlockedPendingRecordings() }
    }

    /// Where the warm session leaves the audio of a recording it couldn't transcribe
    /// (`KeyboardPendingRecording.Place.appGroup`). A keyboard's own recordings stay in its
    /// temporary folder.
    public var pendingAudioDirectory: URL {
        directory.appendingPathComponent(Self.pendingAudioFolder, isDirectory: true)
    }

    /// Saves `recording` beside the others, in place of its own earlier record. Runs under the
    /// cross-process file lock, like `clearPendingRecording(id:)`, so keyboards and the app
    /// changing the list at the same moment never lose one another's. A list that can't be read is
    /// left alone. Returns whether `recording` is on disk as given.
    @discardableResult
    public func savePendingRecording(_ recording: KeyboardPendingRecording) -> Bool {
        withExclusiveAccess(onLockFailure: { false }) {
            guard var recordings = unlockedPendingRecordings() else { return false }
            recordings.removeAll { $0.id == recording.id }
            let index = recordings.firstIndex { $0.recordedAt > recording.recordedAt } ?? recordings.endIndex
            recordings.insert(recording, at: index)
            unlockedWrite(recordings, to: .pendingRecording, privateFile: true)
            return unlockedPendingRecordings()?.contains(recording) == true
        }
    }

    /// Forgets the pending recording `id` (the others stay), checked and removed under the
    /// cross-process file lock. Returns whether it was there.
    @discardableResult
    public func clearPendingRecording(id: String) -> Bool {
        withExclusiveAccess(onLockFailure: { false }) {
            guard let recordings = unlockedPendingRecordings() else { return false }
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

    /// Reads the list, accepting the single record older builds wrote; nil when it's there but
    /// can't be read. A record that reads but doesn't decode (damaged, or a newer build's) never
    /// will: it counts as gone, and the next save drops it, so it can't hold up the others.
    private func unlockedPendingRecordings() -> [KeyboardPendingRecording]? {
        let data: Data
        do {
            data = try Data(contentsOf: url(for: .pendingRecording))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            return nil
        }
        if let recordings = try? decoder.decode([LossyRecording].self, from: data) { return recordings.compactMap(\.value) }
        return (try? decoder.decode(KeyboardPendingRecording.self, from: data)).map { [$0] } ?? []
    }

    private struct LossyRecording: Decodable {
        let value: KeyboardPendingRecording?

        init(from decoder: Decoder) throws {
            value = try? KeyboardPendingRecording(from: decoder)
        }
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
        guard case .held(let file) = ExclusiveFileLock.claim(directory.appendingPathComponent(Self.lockFileName), waiting: true) else {
            return fallback()
        }
        return withExtendedLifetime(file, body)
    }

    private func read<T: Decodable>(_ file: File) -> T? {
        lock.withLock { unlockedRead(file) }
    }

    private func write<T: Encodable>(_ value: T, to file: File, privateFile: Bool = false) {
        lock.withLock { unlockedWrite(value, to: file, privateFile: privateFile) }
    }

    private func unlockedRead<T: Decodable>(_ file: File) -> T? {
        guard let data = try? Data(contentsOf: url(for: file)) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    private func unlockedWrite<T: Encodable>(_ value: T, to file: File, privateFile: Bool = false) {
        guard let data = try? encoder.encode(value) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Owner-only still reaches both processes: they run as the same user.
            if privateFile { try data.writePrivately(to: url(for: file)) } else { try data.write(to: url(for: file), options: .atomic) }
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
    /// Afterword's Private section opened or closed (`KeyboardBridge.setPrivateField`), or a private note in the share sheet.
    case privateField = "afterword.keyboard.private-field"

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
        lock.withLock {
            defer { nextToken += 1 }
            handlers[nextToken] = handler
            return nextToken
        }
    }

    static func handler(for token: Int) -> (@Sendable () -> Void)? {
        lock.withLock { handlers[token] }
    }

    static func unregister(_ token: Int) {
        lock.withLock { handlers[token] = nil }
    }
}
#endif
