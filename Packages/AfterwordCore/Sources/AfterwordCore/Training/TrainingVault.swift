#if !AFTERWORD_DISTRIBUTION
import Foundation

/// `TrainingVault/settings.json`, written by the Mac app and read by the pull tool.
public struct TrainingVaultSettings: Codable, Equatable, Sendable {
    public var schema = "afterword.training.vault-settings"
    public var v = 1
    public var retentionDays: Int
    /// Approved text-only test cases kept past the window; 0 keeps none.
    public var fixtureCap: Int
    /// Delete Everything on the Mac: anything captured at or before this is refused and deleted.
    public var purgeBefore: Double?
    /// This Mac's own push-to-talk device folder (`devices/<id>/`), named for its `device.json` id.
    public var localDeviceID: String?
    /// The hub this Mac hands its own captures to over SSH (an `~/.ssh/config` alias or host
    /// name), or nil: this Mac keeps its own (it is the hub, or not set up).
    public var hubHost: String?
    public var updatedAt: Double

    public init(
        retentionDays: Int = TrainingCapture.defaultRetentionDays,
        fixtureCap: Int = TrainingCapture.defaultFixtureCap,
        purgeBefore: Double? = nil,
        localDeviceID: String? = nil,
        hubHost: String? = nil,
        updatedAt: Double = Date().timeIntervalSince1970
    ) {
        self.retentionDays = TrainingCapture.clampedRetentionDays(retentionDays)
        self.fixtureCap = TrainingCapture.clampedFixtureCap(fixtureCap)
        self.purgeBefore = purgeBefore
        self.localDeviceID = localDeviceID
        self.hubHost = hubHost
        self.updatedAt = updatedAt
    }
}

/// An approved text-only test case: what was heard and what it should have become. No audio.
public struct TrainingFixture: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var approvedAt: Double
    public var source: String
    public var style: String?
    public var rawText: String
    /// What the pipeline produced from it (formatted and cleaned), when promoted from a dictation.
    public var producedText: String?
    public var expectedText: String
    public var note: String?

    public init(
        id: String = UUID().uuidString,
        approvedAt: Double,
        source: String,
        style: String? = nil,
        rawText: String,
        producedText: String? = nil,
        expectedText: String,
        note: String? = nil
    ) {
        self.id = id
        self.approvedAt = approvedAt
        self.source = source
        self.style = style
        self.rawText = rawText
        self.producedText = producedText
        self.expectedText = expectedText
        self.note = note
    }
}

/// One line of `pulls.jsonl`, written by `scripts/training-pull.py`.
public struct TrainingPullRecord: Decodable, Equatable, Sendable {
    public var at: Double
    public var ok: Bool
    public var deviceID: String?
    public var device: String?
    public var error: String?
}

/// The Mac's vault (`~/Library/Application Support/Afterword/TrainingVault/`): every device's
/// pulled capture, this Mac's own push-to-talk capture, and the approved test cases.
public final class TrainingVault: @unchecked Sendable {
    public static let settingsFileName = "settings.json"
    public static let pullsFileName = "pulls.jsonl"
    public static let devicesFolderName = "devices"
    public static let fixturesFolderName = "fixtures"
    public static let fixturesFileName = "fixtures.json"
    public static let reportsFolderName = "reports"
    /// The pull tool's scratch copy of a phone's folder, deleted after each pull.
    public static let stagingFolderName = ".staging"
    /// Where the hub receives a Mac's handoff before filing it (`training-pull.py serve`).
    public static let handoffFolderName = ".handoff"
    /// A handoff still in `.handoff` after this long was cut short.
    public static let staleHandoffSeconds: TimeInterval = 60 * 60
    /// The keyboard's real-tap replay bench (`scripts/typing-replay.py`): its episodes, typed
    /// text, live here only for a run; one still here after `staleHandoffSeconds` was left by a
    /// killed or `--keep` run.
    public static let replayFolderName = ".replay"
    /// A Mac's restricted SSH key for handing off to the hub (`hub/id_ed25519`).
    public static let hubFolderName = "hub"
    /// Held by the pull tool for a whole pull; sweeps and Delete Everything wait for it.
    static let lockFileName = ".lock"
    /// Held briefly around every change to the test cases (here and by `training-pull.py`), never
    /// for a whole pull, so Settings can change them while a pull runs.
    static let fixturesLockFileName = ".fixtures.lock"
    /// Held by `training-pull.py` from reading the clip-health alerts to appending new ones.
    static let alertsLockFileName = ".alerts.lock"

    public struct DeviceSummary: Equatable, Sendable, Identifiable {
        public var id: String { deviceID }
        public var deviceID: String
        public var device: TrainingDeviceInfo?
        public var summary: TrainingStore.Summary
        public var lastPull: TrainingPullRecord?
        public var isLocal: Bool
    }

    private struct FixtureFile: Codable {
        var schema = "afterword.training.fixtures"
        var v = 1
        var fixtures: [TrainingFixture]
    }

    public let root: URL
    private let fileManager = FileManager.default
    private let lock = NSLock()

    public init(root: URL) {
        self.root = root
    }

    // MARK: Settings

    public func settings() -> TrainingVaultSettings {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(Self.settingsFileName)),
              let settings = try? JSONDecoder().decode(TrainingVaultSettings.self, from: data) else {
            return TrainingVaultSettings()
        }
        return settings
    }

    /// Updates `settings.json` (an atomic rename, so the pull tool never reads half a file) and
    /// re-caps the test cases when the cap shrinks.
    @discardableResult
    public func updateSettings(now: Date = Date(), _ change: (inout TrainingVaultSettings) -> Void) -> TrainingVaultSettings {
        withFixturesLock { updateSettingsLocked(now: now, change) }
    }

    private func updateSettingsLocked(now: Date, _ change: (inout TrainingVaultSettings) -> Void) -> TrainingVaultSettings {
        var settings = settings()
        change(&settings)
        settings.retentionDays = TrainingCapture.clampedRetentionDays(settings.retentionDays)
        settings.fixtureCap = TrainingCapture.clampedFixtureCap(settings.fixtureCap)
        settings.updatedAt = now.timeIntervalSince1970
        ensureRoot()
        if let data = try? TrainingStore.encoder.encode(settings) {
            try? data.write(to: root.appendingPathComponent(Self.settingsFileName), options: .atomic)
        }
        saveFixtures(Self.capped(loadFixtures(), cap: settings.fixtureCap))
        return settings
    }

    /// This Mac's own push-to-talk store, creating its device id on first use.
    public func localStore() -> TrainingStore {
        var id = settings().localDeviceID
        if id == nil {
            id = updateSettings { $0.localDeviceID = $0.localDeviceID ?? UUID().uuidString }.localDeviceID
        }
        return store(deviceID: id ?? "local")
    }

    public func store(deviceID: String) -> TrainingStore {
        TrainingStore(root: devicesRoot.appendingPathComponent(deviceID, isDirectory: true))
    }

    /// Names this Mac's own folder for the device id in its `device.json`, the id the hub files
    /// it under, when an earlier build named the folder differently (`localDeviceID` was made
    /// before `device.json`). Nothing moves if the folder is missing, unreadable, already
    /// aligned, or the target name is taken, and never while a pull holds the vault's lock (it
    /// is tried again at the next launch): the app calls this on the main thread at launch.
    /// If the new name can't be saved in the settings, the folder is moved back.
    @discardableResult
    public func alignLocalStore() -> Bool {
        // Checked without the lock first: once aligned, no launch waits for anything.
        guard misalignedLocalStore() != nil else { return false }
        return withVaultLockIfFree {
            guard let (folderID, deviceID) = misalignedLocalStore() else { return false }
            let source = devicesRoot.appendingPathComponent(folderID, isDirectory: true)
            let target = devicesRoot.appendingPathComponent(deviceID, isDirectory: true)
            guard !fileManager.fileExists(atPath: target.path),
                  (try? fileManager.moveItem(at: source, to: target)) != nil else { return false }
            updateSettings { $0.localDeviceID = deviceID }
            if settings().localDeviceID != deviceID {
                // The settings still name the old folder: put it back rather than leave them
                // pointing at nothing (the next launch would enroll a new, default-on store).
                try? fileManager.moveItem(at: target, to: source)
                return false
            }
            return true
        } ?? false
    }

    private func misalignedLocalStore() -> (folderID: String, deviceID: String)? {
        guard let folderID = settings().localDeviceID,
              let deviceID = store(deviceID: folderID).device()?.deviceID,
              deviceID != folderID, TrainingCapture.isValidID(deviceID) else { return nil }
        return (folderID, deviceID)
    }

    // MARK: Test Cases

    public func fixtures() -> [TrainingFixture] {
        loadFixtures().sorted { $0.approvedAt > $1.approvedAt }
    }

    /// Adds an approved test case; past the cap, the oldest go. With a cap of 0 nothing is kept.
    @discardableResult
    public func addFixture(_ fixture: TrainingFixture) -> Bool {
        withFixturesLock {
            let cap = settings().fixtureCap
            guard cap > 0 else { return false }
            let fixtures = Self.capped(loadFixtures().filter { $0.id != fixture.id } + [fixture], cap: cap)
            saveFixtures(fixtures)
            return fixtures.contains { $0.id == fixture.id }
        }
    }

    public func removeFixture(id: String) {
        withFixturesLock { saveFixtures(loadFixtures().filter { $0.id != id }) }
    }

    /// The newest `cap` test cases.
    public static func capped(_ fixtures: [TrainingFixture], cap: Int) -> [TrainingFixture] {
        Array(fixtures.sorted { $0.approvedAt > $1.approvedAt }.prefix(max(0, cap)))
    }

    // MARK: Devices & Pulls

    public func deviceIDs() -> [String] {
        let names = (try? fileManager.contentsOfDirectory(atPath: devicesRoot.path)) ?? []
        return names.filter { TrainingCapture.isValidID($0) }.sorted()
    }

    public func pulls() -> [TrainingPullRecord] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(Self.pullsFileName)) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(TrainingPullRecord.self, from: Data($0)) }
    }

    public func deviceSummaries(now: Date = Date()) -> [DeviceSummary] {
        let pulls = pulls()
        let localID = settings().localDeviceID
        return deviceIDs().map { id in
            let store = store(deviceID: id)
            return DeviceSummary(
                deviceID: id,
                device: store.device(),
                summary: store.summary(now: now),
                lastPull: pulls.last { $0.deviceID == id && $0.ok },
                isLocal: id == localID
            )
        }
    }

    /// Hourly on the Mac (and at every pull): expires every device folder under the shorter of
    /// the vault's and the device's window, applies the Mac's purge, deletes reports older than
    /// the window, and keeps the test cases under their cap. Waits for a pull under way (call it
    /// off the main thread).
    public func sweep(now: Date = Date()) {
        withVaultLock { sweepLocked(now: now) }
    }

    private func sweepLocked(now: Date) {
        let settings = settings()
        for id in deviceIDs() {
            // A phone's folder here holds this vault's own receipt: its audio is the copy kept.
            // This Mac's own folder holds a receipt only from the hub it hands off to (never
            // from itself): the audio the hub listed is deleted here.
            let store = store(deviceID: id)
            let reclaims = id == settings.localDeviceID
                && store.receipt().map { $0.collectorID?.caseInsensitiveCompare(id) != .orderedSame } == true
            store.sweep(
                now: now,
                retentionDays: settings.retentionDays,
                purgeBefore: settings.purgeBefore,
                storageCapBytes: nil,
                reclaimsCollectedAudio: reclaims
            )
        }
        // No pull runs while the vault's lock is held, so its scratch copy is a leftover; a
        // handoff receives into `.handoff` without the lock, so only stale ones go.
        removeContents(of: root.appendingPathComponent(Self.stagingFolderName, isDirectory: true)) { _ in true }
        removeContents(of: root.appendingPathComponent(Self.replayFolderName, isDirectory: true)) { modified in
            modified.map { now.timeIntervalSince($0) > Self.staleHandoffSeconds } ?? true
        }
        removeContents(of: root.appendingPathComponent(Self.handoffFolderName, isDirectory: true)) { modified in
            modified.map { now.timeIntervalSince($0) > Self.staleHandoffSeconds } ?? true
        }
        sweepReports(now: now, settings: settings)
        withFixturesLock {
            let fixtures = loadFixtures()
            let capped = Self.capped(fixtures, cap: self.settings().fixtureCap)
            if capped.count != fixtures.count { saveFixtures(capped) }
        }
    }

    /// Deletes every device's capture, the test cases, the reports and any pull's leftover copy,
    /// and refuses anything captured until now, so neither a later pull nor a phone's leftovers
    /// bring it back (the refusal is written first). This Mac's own capture is deleted in place:
    /// it moves to a new generation and its `device.json` (on, off or paused) is never removed,
    /// so no moment exists, even cut short, where a launch would take it for never set. Waits for
    /// a pull under way (call it off the main thread).
    public func deleteEverything(now: Date = Date()) {
        withVaultLock {
            updateSettings(now: now) { $0.purgeBefore = max($0.purgeBefore ?? 0, now.timeIntervalSince1970) }
            let localID = settings().localDeviceID
            // Its own Delete Everything deletes every day folder (derived files included); if it
            // can't run (its tombstone can't be written), everything but `device.json` goes
            // instead, so the owner's on, off or pause setting survives (nothing uploads this
            // store, and `purgeBefore` already refuses all of it).
            if let localID, !store(deviceID: localID).deleteEverything(now: now) {
                removeContents(of: devicesRoot.appendingPathComponent(localID, isDirectory: true),
                               keeping: [TrainingStore.deviceFileName, TrainingStore.lockFileName]) { _ in true }
            }
            for id in deviceIDs() where id != localID {
                try? fileManager.removeItem(at: devicesRoot.appendingPathComponent(id, isDirectory: true))
            }
            // `diagnostics/`: the iPhones' logs sent over the tailnet (DEC-44).
            for folder in [Self.fixturesFolderName, Self.reportsFolderName, Self.stagingFolderName, Self.handoffFolderName,
                           Self.replayFolderName, "diagnostics"] {
                try? fileManager.removeItem(at: root.appendingPathComponent(folder, isDirectory: true))
            }
            // `alerts.jsonl`: the hub's clip-health alerts (capture times, counts; DEC-51). Under its
            // lock, so an alert check under way can't append to it after it's gone.
            withFileLock(Self.alertsLockFileName) {
                try? fileManager.removeItem(at: root.appendingPathComponent("alerts.jsonl"))
            }
        }
    }

    // MARK: Internals

    private var devicesRoot: URL { root.appendingPathComponent(Self.devicesFolderName, isDirectory: true) }
    private var fixturesURL: URL {
        root.appendingPathComponent(Self.fixturesFolderName, isDirectory: true).appendingPathComponent(Self.fixturesFileName)
    }

    /// Runs `body` holding the vault's `flock`, the one `scripts/training-pull.py` holds for a
    /// whole pull. Without a vault yet, runs it unlocked.
    func withVaultLock<T>(_ body: () -> T) -> T {
        guard fileManager.fileExists(atPath: root.path) else { return body() }
        let descriptor = open(root.appendingPathComponent(Self.lockFileName).path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return body() }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0, errno == EINTR {}
        defer { _ = flock(descriptor, LOCK_UN) }
        return body()
    }

    /// Runs `body` holding the `flock` on the vault file `name` (unlocked if it can't be opened).
    private func withFileLock<T>(_ name: String, _ body: () -> T) -> T {
        let descriptor = open(root.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return body() }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0, errno == EINTR {}
        defer { _ = flock(descriptor, LOCK_UN) }
        return body()
    }

    /// `withVaultLock`, or nil without running `body` when another process (a pull) holds it.
    private func withVaultLockIfFree<T>(_ body: () -> T) -> T? {
        guard fileManager.fileExists(atPath: root.path) else { return body() }
        let descriptor = open(root.appendingPathComponent(Self.lockFileName).path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var locked: Int32
        repeat { locked = flock(descriptor, LOCK_EX | LOCK_NB) } while locked != 0 && errno == EINTR
        guard locked == 0 else { return nil }
        defer { _ = flock(descriptor, LOCK_UN) }
        return body()
    }

    /// Runs `body` holding the in-process lock and `.fixtures.lock` (the pull tool's `promote` and
    /// sweep take it inside the vault's lock; nothing takes the vault's lock while holding it).
    private func withFixturesLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        ensureRoot()
        let descriptor = open(root.appendingPathComponent(Self.fixturesLockFileName).path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return body() }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0, errno == EINTR {}
        defer { _ = flock(descriptor, LOCK_UN) }
        return body()
    }

    /// Removes the entries of `folder` (never following a symlink, the folder's own included)
    /// whose modification date passes, except those named in `keeping`.
    private func removeContents(of folder: URL, keeping: Set<String> = [], where passes: (Date?) -> Bool) {
        guard (try? fileManager.attributesOfItem(atPath: folder.path))?[.type] as? FileAttributeType == .typeDirectory else { return }
        for name in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? [] where !keeping.contains(name) {
            let url = folder.appendingPathComponent(name)
            let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            if passes(modified) { try? fileManager.removeItem(at: url) }
        }
    }

    private func ensureRoot() {
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func loadFixtures() -> [TrainingFixture] {
        guard let data = try? Data(contentsOf: fixturesURL),
              let file = try? JSONDecoder().decode(FixtureFile.self, from: data) else { return [] }
        return file.fixtures
    }

    private func saveFixtures(_ fixtures: [TrainingFixture]) {
        if fixtures.isEmpty {
            if fileManager.fileExists(atPath: fixturesURL.path) { try? fileManager.removeItem(at: fixturesURL) }
            return
        }
        ensureRoot()
        try? fileManager.createDirectory(at: fixturesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? TrainingStore.encoder.encode(FixtureFile(fixtures: fixtures)) {
            try? data.write(to: fixturesURL, options: .atomic)
        }
    }
}
#endif
