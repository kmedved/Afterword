#if os(iOS) || os(macOS)
import AfterwordCore
import CloudKit
import Foundation

/// Multi-part identifiers one Mac scanned from its pinned project folders, shared with the user's
/// other Macs so a Mac with no pinned repos (Mac Studio) still recognizes the identifiers a hub Mac
/// (M5 Hub) scanned.
///
/// One small `DictationProjectSymbols` record per Mac, `dictation-project-symbols-<hostID>`, in
/// the `Library` zone only (never `Audio`), written only by the Mac it names, so Macs never
/// overwrite each other's lists. It carries the bounded identifier names themselves and nothing
/// else: no file paths, no file contents, no audio. Every symbol must pass
/// `ProjectVocabularyScanner.isMultiPartIdentifier` (ASCII letters, digits, `_`, `-`; 5–64
/// characters) on the way out and on the way in, so a path or prose can never ride along.
struct DictationProjectSymbols: Codable, Equatable, Sendable {
    static let recordType = "DictationProjectSymbols"
    static let recordNamePrefix = "dictation-project-symbols-"
    /// Per Mac; the same budget the scanner uses.
    static let maxSymbols = ProjectVocabularyScanner.maxSymbols

    /// A random per-install ID (`UUID`), not a hardware identifier.
    var hostID: String
    /// The Mac's computer name ("M5 Hub"), for display only.
    var hostLabel: String
    var symbols: [String]
    var updatedAt: Date

    init(hostID: String, hostLabel: String, symbols: [String], updatedAt: Date) {
        self.hostID = hostID
        self.hostLabel = String(hostLabel.prefix(64))
        self.symbols = Self.sanitized(symbols)
        self.updatedAt = updatedAt
    }

    var recordID: CKRecord.ID {
        CKRecord.ID(recordName: Self.recordNamePrefix + hostID, zoneID: CloudKitSchema.libraryZoneID)
    }

    /// Multi-part identifiers only, trimmed, de-duplicated case-insensitively (first spelling
    /// wins), in order, at most `maxSymbols`.
    static func sanitized(_ symbols: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in symbols {
            let symbol = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ProjectVocabularyScanner.isMultiPartIdentifier(symbol),
                  seen.insert(symbol.lowercased()).inserted else { continue }
            result.append(symbol)
            if result.count >= maxSymbols { break }
        }
        return result
    }

    /// The host ID a `Library`-zone record ID names, or nil for any other record.
    static func hostID(of recordID: CKRecord.ID) -> String? {
        let name = recordID.recordName
        guard recordID.zoneID == CloudKitSchema.libraryZoneID, name.hasPrefix(recordNamePrefix) else { return nil }
        let hostID = String(name.dropFirst(recordNamePrefix.count))
        guard let uuid = UUID(uuidString: hostID), hostID == uuid.uuidString.lowercased() else { return nil }
        return hostID
    }

    func apply(to existing: CKRecord?) -> CKRecord {
        let record = existing ?? CKRecord(recordType: Self.recordType, recordID: recordID)
        record["schemaVersion"] = 1 as NSNumber
        record["hostID"] = hostID as NSString
        record["hostLabel"] = hostLabel as NSString
        // An empty list is stored as no field (CloudKit can't type an empty list).
        record["symbols"] = symbols.isEmpty ? nil : symbols as NSArray
        record["updatedAt"] = updatedAt as NSDate
        return record
    }

    init?(record: CKRecord) {
        guard record.recordType == Self.recordType,
              let hostID = Self.hostID(of: record.recordID),
              (record["hostID"] as? String).map({ $0 == hostID }) ?? true else { return nil }
        self.init(
            hostID: hostID,
            hostLabel: record["hostLabel"] as? String ?? "",
            symbols: record["symbols"] as? [String] ?? [],
            updatedAt: record["updatedAt"] as? Date ?? record.modificationDate ?? .distantPast
        )
    }

    /// This install's host ID: random, created once, kept in `UserDefaults` so a rebuilt sync
    /// state keeps writing the same record.
    static func localHostID(defaults: UserDefaults = .standard) -> String {
        let key = "AfterwordDictationProjectSymbolsHostID"
        if let stored = defaults.string(forKey: key), let uuid = UUID(uuidString: stored),
           stored == uuid.uuidString.lowercased() {
            return stored
        }
        let fresh = UUID().uuidString.lowercased()
        defaults.set(fresh, forKey: key)
        return fresh
    }
}

/// A change to another Mac's synced project symbols, fetched from CloudKit.
enum DictationProjectSymbolsChange: Sendable {
    case updated(DictationProjectSymbols)
    case removed(hostID: String)
}

enum CloudSyncStatus: Equatable, Sendable {
    case idle
    case syncing
    case synced(Date)
    case noAccount
    case quotaExceeded
    case accountChanged
    /// The user deleted Afterword's iCloud data; sync stays paused until they explicitly resume.
    case pausedAfterUserPurge
    case error(String)

    var label: String {
        switch self {
        case .idle: return "iCloud · Waiting to sync"
        case .syncing: return "Syncing…"
        case .synced(let date): return "Library synced \(date.formatted(date: .omitted, time: .shortened))"
        case .noAccount: return "Sign in to iCloud to sync"
        case .quotaExceeded: return "iCloud storage full"
        case .accountChanged: return "iCloud account changed (sync paused)"
        case .pausedAfterUserPurge: return "iCloud data deleted · Sync paused"
        case .error(let msg): return "Sync issue: \(msg)"
        }
    }
}

/// Production two-zone Private CloudKit sync engine built on `CKSyncEngine`.
/// - `Library` zone: `Recording` (`rec-<uuid>`) + per-engine `Transcript` (`tx-<uuid>-<engineKey>`)
/// - `Audio` zone: immutable `AudioFile` (`audio-<uuid>`)
///
/// Key invariants enforced:
/// - iPhone scopes `CKSyncEngine` fetches strictly to `Library` (metadata sync never downloads audio).
/// - Mutable fields (`title`, `trashedAt`, `deletedAt`) apply over cached server system fields and
///   merge deterministically on `serverRecordChanged` (`deletedAt` sticky; `title`/`trashedAt` LWW).
/// - Trashed recordings still accept/keep audio and transcripts; only tombstones are purged/self-cleaned.
/// - Mac purge strictly confirms `deletedAt` on `rec-` BEFORE deleting `audio-` and `tx-*` and purging locally.
/// - Explicit `pendingAudioUploads` & `confirmedAudioUploads` sets govern uploads and iPhone LRU eviction.
actor AfterwordCloudSync: CKSyncEngineDelegate {
    enum Role: Sendable {
        case phone
        case mac
    }

    private struct DurableSyncState: Codable {
        var accountRecordName: String?
        var engineState: CKSyncEngine.State.Serialization?
        var createdZones: Set<String> = []
        var dirtyRecordings: Set<UUID> = []
        var pendingAudioUploads: Set<UUID> = []
        var confirmedAudioUploads: Set<UUID> = []
        var dirtyTranscriptKeys: Set<String> = [] // "<uuid>|<sanitizedEngine>"
        var pendingPurges: Set<UUID> = []
        var autoExpiryPurges: Set<UUID> = []
        var knownTranscriptNames: [UUID: Set<String>] = [:]
        var pendingStrayDeletes: Set<String> = [] // "<zoneName>|<recordName>"
        var quarantinedRecords: Set<String> = []
        /// Set when the user deleted Afterword's iCloud data (zone `.purged`). Persisted so a relaunch never
        /// silently recreates zones and re-uploads everything; cleared only by `resumeAfterUserPurge()`.
        var isPausedForUserPurge: Bool = false
        /// Fetched records whose local apply failed transiently (disk/I-O), keyed "<zoneName>|<recordName>"
        /// with an attempt count. Re-fetched directly after each sync pass instead of being lost forever
        /// once the change token advances.
        var pendingRefetches: [String: Int] = [:]
        /// Last known server `model` per Transcript record name, so a lower-quality model's transcript
        /// (e.g. iPhone Compact) is never pushed over a higher-quality one (e.g. Mac Large v3 Turbo).
        var serverTranscriptModels: [String: String] = [:]
        /// Set when the signed-in Apple Account differs from the one this library syncs with. Kept separate from
        /// `isPausedForUserPurge` so resuming after a purge can never upload one account's library to another.
        var isPausedForAccountMismatch: Bool = false
        /// The trash edit (`trashedModifiedAt ?? trashedAt`) an auto-expiry purge was requested for. A restore and
        /// re-trash produces a different revision, which cancels the purge.
        var autoExpiryTrashRevisions: [UUID: Date] = [:]
        /// Bumped whenever cloud copies can no longer be relied on (purge, sign-out, account switch, zone reset).
        var confirmationGeneration: Int = 0
        /// The account `confirmedAudioUploads` were confirmed under.
        var confirmedAudioUploadsAccount: String?
        /// Recordings whose tombstone is confirmed on the server (fetched, acknowledged, or seen in a conflict).
        /// Child records are only deleted for these.
        var confirmedServerTombstones: Set<UUID> = []
        /// Local audio whose AudioFile was uploaded earlier (cached system fields) but must be re-confirmed
        /// against the server before the iPhone may evict it.
        var pendingAudioVerifications: Set<UUID> = []
        /// Trash revision of the `rec-` record whose system fields are cached (`.distantPast` = not trashed), so
        /// an auto-expiry tombstone is only written on top of the same Trash state it was requested for.
        var serverTrashRevisions: [UUID: Date] = [:]
        /// Dirty per-entry dictation dictionary / profile records in the `Library` zone.
        var dirtyDictationTerms: Set<String> = []
        var dirtyDictationReplacements: Set<UUID> = []
        var dirtyDictationProfiles: Set<String> = []
        /// This Mac's pinned-project symbols as last published, and whether CloudKit still needs them.
        var localProjectSymbols: DictationProjectSymbols?
        var dirtyProjectSymbols: Bool = false

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            accountRecordName = try c.decodeIfPresent(String.self, forKey: .accountRecordName)
            engineState = try c.decodeIfPresent(CKSyncEngine.State.Serialization.self, forKey: .engineState)
            createdZones = try c.decodeIfPresent(Set<String>.self, forKey: .createdZones) ?? []
            dirtyRecordings = try c.decodeIfPresent(Set<UUID>.self, forKey: .dirtyRecordings) ?? []
            pendingAudioUploads = try c.decodeIfPresent(Set<UUID>.self, forKey: .pendingAudioUploads) ?? []
            confirmedAudioUploads = try c.decodeIfPresent(Set<UUID>.self, forKey: .confirmedAudioUploads) ?? []
            dirtyTranscriptKeys = try c.decodeIfPresent(Set<String>.self, forKey: .dirtyTranscriptKeys) ?? []
            pendingPurges = try c.decodeIfPresent(Set<UUID>.self, forKey: .pendingPurges) ?? []
            autoExpiryPurges = try c.decodeIfPresent(Set<UUID>.self, forKey: .autoExpiryPurges) ?? []
            knownTranscriptNames = try c.decodeIfPresent([UUID: Set<String>].self, forKey: .knownTranscriptNames) ?? [:]
            pendingStrayDeletes = try c.decodeIfPresent(Set<String>.self, forKey: .pendingStrayDeletes) ?? []
            quarantinedRecords = try c.decodeIfPresent(Set<String>.self, forKey: .quarantinedRecords) ?? []
            isPausedForUserPurge = try c.decodeIfPresent(Bool.self, forKey: .isPausedForUserPurge) ?? false
            pendingRefetches = try c.decodeIfPresent([String: Int].self, forKey: .pendingRefetches) ?? [:]
            serverTranscriptModels = try c.decodeIfPresent([String: String].self, forKey: .serverTranscriptModels) ?? [:]
            isPausedForAccountMismatch = try c.decodeIfPresent(Bool.self, forKey: .isPausedForAccountMismatch) ?? false
            autoExpiryTrashRevisions = try c.decodeIfPresent([UUID: Date].self, forKey: .autoExpiryTrashRevisions) ?? [:]
            confirmationGeneration = try c.decodeIfPresent(Int.self, forKey: .confirmationGeneration) ?? 0
            confirmedAudioUploadsAccount = try c.decodeIfPresent(String.self, forKey: .confirmedAudioUploadsAccount)
            confirmedServerTombstones = try c.decodeIfPresent(Set<UUID>.self, forKey: .confirmedServerTombstones) ?? []
            pendingAudioVerifications = try c.decodeIfPresent(Set<UUID>.self, forKey: .pendingAudioVerifications) ?? []
            serverTrashRevisions = try c.decodeIfPresent([UUID: Date].self, forKey: .serverTrashRevisions) ?? [:]
            dirtyDictationTerms = try c.decodeIfPresent(Set<String>.self, forKey: .dirtyDictationTerms) ?? []
            dirtyDictationReplacements = try c.decodeIfPresent(Set<UUID>.self, forKey: .dirtyDictationReplacements) ?? []
            dirtyDictationProfiles = try c.decodeIfPresent(Set<String>.self, forKey: .dirtyDictationProfiles) ?? []
            localProjectSymbols = try? c.decodeIfPresent(DictationProjectSymbols.self, forKey: .localProjectSymbols)
            dirtyProjectSymbols = (try? c.decodeIfPresent(Bool.self, forKey: .dirtyProjectSymbols)) ?? false
        }
    }

    private let role: Role
    private let container: CKContainer
    private let repository: FileRecordingRepository
    private let rootURL: URL
    private let serverRecordsDir: URL
    private let stagingDir: URL
    private let log: AppLog
    private let onLibraryChanged: @Sendable () -> Void
    private let onStatusChanged: @Sendable (CloudSyncStatus) -> Void
    /// Recordings that a remote change moved to Trash, tombstoned, or deleted, so the app can stop
    /// playback and cancel/prune transcription work for them.
    private let onRecordingsRemoved: (@Sendable (Set<UUID>) -> Void)?
    /// Fired once per fetch or send event whose personal-dictionary or per-app profile records updated
    /// the synced ledger.
    private let onDictationLedgerChanged: (@Sendable () -> Void)?
    /// Fired when another Mac's pinned-project symbols arrive or go away.
    private let onProjectSymbolsChanged: (@Sendable (DictationProjectSymbolsChange) -> Void)?
    /// This install's `DictationProjectSymbols` host ID.
    private let projectSymbolsHostID: String

    private var engine: CKSyncEngine?
    private var state: DurableSyncState
    private var dictationLedger: DictationSyncLedger
    private let dictationLedgerURL: URL
    /// Remote records were merged into the ledger since it was last published (`publishDictationMerges`).
    private var hasUnpublishedDictationMerges = false
    /// True while any pause applies: iCloud data purged, a different Apple Account, or signed out.
    private var paused = false
    private var isSignedOut = false
    /// Auto-expiry purges cancelled (restored or re-trashed elsewhere) since they were requested.
    private var cancelledPurges: Set<UUID> = []
    /// Server records whose system fields are written to the cache only after the state describing them
    /// (model, trash revision, purge decisions) is persisted, so a crash can't pair a new change tag with stale state.
    private var pendingServerRecordCacheWrites: [CKRecord] = []
    private var activeSyncTask: Task<Bool, Never>?
    private var needsAnotherSyncPass = false
    private var hasReconciledLocalData = false
    /// False when the engine was started offline without checking the signed-in Apple Account.
    private var isAccountVerified = false
    /// Set by a `quotaExceeded` save failure during the current pass so it isn't masked as "synced".
    private var quotaExceededDuringPass = false
    /// While set, uploads are held back (deletes still go out and free space) instead of retrying in a loop.
    private var quotaBlockedUntil: Date?
    /// Spreads approved bulk-import audio uploads out (in memory; a relaunch at most allows one more early upload).
    private var importUploadPacer = ImportUploadPacer()
    /// Wakes a send pass when the pacer next allows a held import upload: CloudKit asks for batches only when
    /// something triggers sync, so without it paced uploads stop after the first file (CBT-39).
    private var importResumeTimer: ImportUploadResumeTimer?

    /// Local edit generations: an acknowledgment only clears a dirty flag when no newer local edit was made
    /// after the acknowledged batch was built (otherwise the newer edit would never be uploaded).
    private var recordingEditGeneration: [UUID: Int] = [:]
    private var sentRecordingGeneration: [UUID: Int] = [:]
    private var transcriptEditGeneration: [String: Int] = [:]
    private var sentTranscriptGeneration: [String: Int] = [:]

    private static let trashRetentionInterval: TimeInterval = 30 * 24 * 60 * 60
    private static let quotaBackoffInterval: TimeInterval = 15 * 60

    init(
        role: Role,
        repository: FileRecordingRepository,
        rootURL: URL,
        log: AppLog,
        onLibraryChanged: @escaping @Sendable () -> Void,
        onStatusChanged: @escaping @Sendable (CloudSyncStatus) -> Void,
        onRecordingsRemoved: (@Sendable (Set<UUID>) -> Void)? = nil,
        onDictationLedgerChanged: (@Sendable () -> Void)? = nil,
        onProjectSymbolsChanged: (@Sendable (DictationProjectSymbolsChange) -> Void)? = nil
    ) throws {
        self.role = role
        guard let identifier = Bundle.main.object(forInfoDictionaryKey: "AfterwordCloudKitContainer") as? String,
              identifier.hasPrefix("iCloud.") else {
            throw SyncEngineError.missingContainerIdentifier
        }
        self.container = CKContainer(identifier: identifier)
        self.repository = repository
        self.rootURL = rootURL
        self.serverRecordsDir = rootURL.appendingPathComponent("ServerRecords", isDirectory: true)
        self.stagingDir = rootURL.appendingPathComponent("Staging", isDirectory: true)
        self.log = log
        self.onLibraryChanged = onLibraryChanged
        self.onStatusChanged = onStatusChanged
        self.onRecordingsRemoved = onRecordingsRemoved
        self.onDictationLedgerChanged = onDictationLedgerChanged
        self.onProjectSymbolsChanged = onProjectSymbolsChanged
        self.projectSymbolsHostID = DictationProjectSymbols.localHostID()
        self.dictationLedgerURL = rootURL.appendingPathComponent("DictationSyncLedger.json")
        self.dictationLedger = DictationSyncLedger.load(from: rootURL.appendingPathComponent("DictationSyncLedger.json"))

        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: serverRecordsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        // Staging holds transient CloudKit asset copies (up to full audio files): never back them up.
        var stagingValues = URLResourceValues()
        stagingValues.isExcludedFromBackup = true
        var mutableStagingDir = stagingDir
        try? mutableStagingDir.setResourceValues(stagingValues)

        let stateURL = rootURL.appendingPathComponent("SyncState.json")
        if fm.fileExists(atPath: stateURL.path) {
            do {
                let data = try Data(contentsOf: stateURL)
                self.state = try JSONDecoder().decode(DurableSyncState.self, from: data)
            } catch {
                // Back up corrupt state instead of silently losing evidence; launch reconciliation will re-queue unsynced items.
                let backup = rootURL.appendingPathComponent("SyncState.corrupt.\(Int(Date().timeIntervalSince1970)).json")
                try? fm.copyItem(at: stateURL, to: backup)
                log.error("SyncState.json decode failed (backed up to \(backup.lastPathComponent)); will reconcile local store: \(error)")
                self.state = DurableSyncState()
            }
        } else {
            self.state = DurableSyncState()
        }
        let loadedState = self.state
        self.paused = loadedState.isPausedForUserPurge || loadedState.isPausedForAccountMismatch
    }

    private func recomputePaused() {
        let wasPaused = paused
        paused = state.isPausedForUserPurge || state.isPausedForAccountMismatch || isSignedOut
        if paused, let timer = importResumeTimer {
            Task.detached { await timer.cancel() }
        } else if wasPaused, !paused, importResumeTimer != nil {
            // Signed back in / resumed: a wake-up cancelled by the pause would otherwise leave paced import
            // uploads waiting for an unrelated trigger. The next batch re-holds and reschedules as needed.
            scheduleImportUploadResume(at: Date())
        }
    }

    /// Schedules (or keeps an earlier) wake-up for the moment a paced import upload may go.
    private func scheduleImportUploadResume(at date: Date) {
        let timer: ImportUploadResumeTimer
        if let existing = importResumeTimer {
            timer = existing
        } else {
            timer = ImportUploadResumeTimer { [weak self] in
                await self?.resumePacedImportUploads()
            }
            importResumeTimer = timer
        }
        // Detached so CKSyncEngineDelegate's private `@TaskLocal` re-entrancy marker never leaks
        // from `nextRecordZoneChangeBatch` / `handleEvent` into the timer or its wake-up pass (CBT-50).
        Task.detached { await timer.schedule(at: date) }
    }

    private func resumePacedImportUploads() async {
        guard !paused else { return }
        log.info("Import upload pacer window open; resuming paced uploads")
        // A full pass, not send-only: overlapping requests coalesce into the running loop, so a send-only wake-up
        // must never absorb a user's Sync Now (or trash expiry) that needs a fresh fetch.
        _ = await syncNow()
    }

    private func pausedStatus() -> CloudSyncStatus {
        if state.isPausedForAccountMismatch { return .accountChanged }
        if state.isPausedForUserPurge { return .pausedAfterUserPurge }
        return .noAccount
    }

    /// Cloud copies can't be relied on anymore (purge, sign-out, account switch, zone reset): nothing may be
    /// evicted until it is confirmed again under the current account.
    private func invalidateAudioConfirmations() {
        state.confirmedAudioUploads.removeAll()
        state.confirmedAudioUploadsAccount = nil
        state.confirmationGeneration &+= 1
    }

    private func confirmAudioUpload(_ id: UUID) {
        guard let account = state.accountRecordName else { return }
        if state.confirmedAudioUploadsAccount != account {
            state.confirmedAudioUploads.removeAll()
            state.confirmedAudioUploadsAccount = account
        }
        state.confirmedAudioUploads.insert(id)
        state.pendingAudioVerifications.remove(id)
    }

    private var confirmationsAreValid: Bool {
        !paused && state.accountRecordName != nil && state.confirmedAudioUploadsAccount == state.accountRecordName
    }

    private static let maxRefetchAttempts = 5

    private var stateURL: URL { rootURL.appendingPathComponent("SyncState.json") }
    private var fetchZones: [CKRecordZone.ID] {
        CloudSyncFetchPolicy.zoneNames(forPhone: role == .phone).map { CKRecordZone.ID(zoneName: $0) }
    }

    // MARK: - Public Coordination API

    /// Audio confirmed to exist in CloudKit under the current account, i.e. safe for iPhone cache eviction,
    /// with the confirmation generation to re-check right before each eviction. Empty whenever sync is paused
    /// (signed out, account switched, iCloud data deleted), since the cloud copy can't be relied on.
    func confirmedAudioSnapshot() -> (ids: Set<UUID>, generation: Int) {
        guard confirmationsAreValid else { return ([], state.confirmationGeneration) }
        return (state.confirmedAudioUploads, state.confirmationGeneration)
    }

    func confirmedAudioUploadIDs() -> Set<UUID> {
        confirmedAudioSnapshot().ids
    }

    /// Re-validates, immediately before an eviction, that this audio is still confirmed in iCloud under the same
    /// generation the eviction was planned with, and isn't waiting to upload.
    func isAudioConfirmedInCloud(recordingID: UUID, generation: Int) -> Bool {
        // Never evict before this launch has confirmed which Apple Account is signed in.
        isAccountVerified
            && confirmationsAreValid
            && state.confirmationGeneration == generation
            && state.confirmedAudioUploads.contains(recordingID)
            && !state.pendingAudioUploads.contains(recordingID)
            && !state.pendingPurges.contains(recordingID)
    }

    func pendingPurgeIDs() -> Set<UUID> {
        state.pendingPurges
    }

    func isAudioUploadPending(recordingID: UUID) -> Bool {
        state.pendingAudioUploads.contains(recordingID)
    }

    func isPausedAfterUserPurge() -> Bool {
        state.isPausedForUserPurge
    }

    /// Explicit user choice after deleting Afterword's iCloud data elsewhere: recreate the zones and
    /// re-upload this device's local library (including tombstones, so deletions stay fenced).
    func resumeAfterUserPurge() async {
        // Never lift an account-mismatch pause from here: that would upload this library to another account.
        guard state.isPausedForUserPurge, !state.isPausedForAccountMismatch else {
            if state.isPausedForAccountMismatch { onStatusChanged(.accountChanged) }
            return
        }
        // Confirm the signed-in account is the one this library belongs to before re-uploading anything.
        do {
            let userID = try await container.userRecordID().recordName
            if let savedAccount = state.accountRecordName, savedAccount != userID {
                state.isPausedForAccountMismatch = true
                isAccountVerified = false
                recomputePaused()
                persistState()
                onStatusChanged(.accountChanged)
                log.warning("Refused to resume sync after purge: a different Apple Account is signed in")
                return
            }
            state.accountRecordName = userID
            isAccountVerified = true
        } catch {
            onStatusChanged(.error("Couldn't confirm the iCloud account: \(error.localizedDescription)"))
            return
        }
        log.warning("User resumed CloudKit sync after iCloud data purge; re-seeding zones from local library")
        state.isPausedForUserPurge = false
        recomputePaused()
        state.createdZones.removeAll()
        invalidateAudioConfirmations()
        state.pendingAudioVerifications.removeAll()
        state.confirmedServerTombstones.removeAll()
        state.pendingRefetches.removeAll()
        state.serverTranscriptModels.removeAll()
        clearServerRecordCache()
        if let recordings = try? await repository.listRecordings(includeTrashed: true, includeTombstones: true) {
            for rec in recordings {
                markRecordingDirty(rec.id)
            }
        }
        await reconcileUnsyncedLocalData(includeTombstones: true)
        persistState()
        onStatusChanged(.idle)
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
    }

    /// Starts `CKSyncEngine` eagerly (including during silent push/background launches) and
    /// reconciles any unsynced local recordings/transcripts left behind by an earlier crash.
    func startIfNeeded() async {
        do {
            let engine = try await ensureEngineStarted()
            await reconcileUnsyncedLocalData()
            await drainIncomingStaging()
            enqueuePendingChanges(on: engine)
            if state.isPausedForUserPurge || state.isPausedForAccountMismatch {
                onStatusChanged(pausedStatus())
            }
        } catch {
            log.warning("Deferred CloudKit startup: \(error.localizedDescription)")
        }
    }

    /// Persists upload intent BEFORE removing intake/draft directories so a mid-capture crash never strands audio.
    func recordLocalUploadIntent(id: UUID) {
        markRecordingDirty(id)
        state.pendingAudioUploads.insert(id)
        persistState()
    }

    /// Call when this device originates or Watch-ingests a new recording.
    /// `afterword-import` added recordings or approved a batch outside the app: rescan the library (as at launch) and
    /// send whatever the upload gate now allows.
    func reconcileAfterExternalImportChange() async {
        await reconcileUnsyncedLocalData()
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
    }

    func markLocalRecordingCreated(id: UUID) async {
        markRecordingDirty(id)
        state.pendingAudioUploads.insert(id)
        persistState()
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
    }

    /// Call when the user renames, trashes, or restores a recording.
    func markManifestUpdated(id: UUID) async {
        markRecordingDirty(id)
        persistState()
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
    }

    /// Call on Mac when a new local transcript is produced for `(recordingID, engineID)`.
    func markTranscriptCreated(recordingID: UUID, engineID: String) async {
        let safeEngine = RecordingStoreLayout.sanitizeEngineKey(engineID)
        let key = "\(recordingID.uuidString.lowercased())|\(safeEngine)"
        markTranscriptDirty(key)
        let recordName = CloudKitSchema.RecordKind.transcript(recordingID: recordingID, engineKey: safeEngine).recordID.recordName
        state.knownTranscriptNames[recordingID, default: []].insert(recordName)
        persistState()
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
    }

    /// Reconciles local personal dictionary & optional per-app profile overrides into the `Library`-zone
    /// sync ledger and queues any changed/tombstoned per-entry records for CloudKit upload (the next
    /// `syncNow` sends them). Returns the ledger, for the caller to show on this device.
    /// `startedFrom`: what a Mac launched with, for its first exchange (`DictationSyncLedger.rebase`).
    func recordLocalDictation(
        vocabulary: DictationVocabulary,
        appProfiles: DictationAppProfiles?,
        atLaunch: Bool,
        startedFrom: (vocabulary: DictationVocabulary, appProfiles: DictationAppProfiles)? = nil
    ) -> (ledger: DictationSyncLedger, hasLocalChanges: Bool) {
        let previous = dictationLedger
        if let startedFrom {
            dictationLedger.rebase(onto: startedFrom.vocabulary, appProfiles: startedFrom.appProfiles)
        } else if atLaunch {
            dictationLedger.forgetMissingFromBase(vocabulary: vocabulary, appProfiles: appProfiles)
        }
        let dirty = dictationLedger.reconcileLocal(vocabulary: vocabulary, appProfiles: appProfiles)
        if !dirty.isEmpty {
            state.dirtyDictationTerms.formUnion(dirty.termKeys)
            state.dirtyDictationReplacements.formUnion(dirty.replacementIDs)
            state.dirtyDictationProfiles.formUnion(dirty.profileKeys)
            // Before the ledger: a crash in between then finds the change again at launch, instead of
            // a ledger that already has it and never uploads it.
            persistState()
        }
        if dictationLedger != previous {
            persistDictationLedger()
        }
        if !dirty.isEmpty, let engine {
            enqueuePendingChanges(on: engine)
        }
        return (dictationLedger, !dirty.isEmpty)
    }

    /// Remembers what this device's preferences hold, now that a ledger's changes are saved in them.
    func setDictationBase(_ base: DictationSyncLedger.Base?) {
        guard dictationLedger.base != base else { return }
        dictationLedger.base = base
        persistDictationLedger()
    }

    /// Mac: publishes the multi-part identifiers this Mac scanned from its pinned project folders
    /// as its own `Library`-zone `DictationProjectSymbols` record (names only, never paths).
    ///
    /// An empty list never creates a record (a Mac without pinned projects publishes nothing);
    /// it only empties this Mac's earlier record (all projects unpinned). An unchanged list is a
    /// no-op, so rescans don't re-upload.
    func publishLocalProjectSymbols(_ symbols: [String], hostLabel: String) async {
        guard role == .mac else { return }
        let sanitized = DictationProjectSymbols.sanitized(symbols)
        if let current = state.localProjectSymbols {
            guard current.symbols != sanitized || current.hostLabel != String(hostLabel.prefix(64)) else { return }
        } else if sanitized.isEmpty {
            return
        }
        state.localProjectSymbols = DictationProjectSymbols(
            hostID: projectSymbolsHostID,
            hostLabel: hostLabel,
            symbols: sanitized,
            updatedAt: Date()
        )
        state.dirtyProjectSymbols = true
        persistState()
        log.info("Queued \(sanitized.count) pinned-project symbols for CloudKit Library sync")
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
    }

    /// Initiates the ordered Mac permanent purge:
    ///   1. Save `rec-` with `deletedAt` to CloudKit and wait for confirmation.
    ///   2. Once `rec-` tombstone is confirmed on CloudKit, delete `audio-` and all known `tx-*` records.
    ///   3. Purge local audio and transcripts into stripped tombstone.
    ///
    /// When `isAutoExpiry == true`, first re-checks the local manifest (which reflects every restore fetched so
    /// far) and aborts unless the recording is still in Trash past the retention window. The same check runs
    /// again when the tombstone batch is built, and a fetched restore cancels the purge.
    /// Returns false when an auto-expiry purge was aborted, either up front or because the sync it triggered
    /// found the recording restored or re-trashed elsewhere. `syncImmediately: false` only records the durable
    /// intent (used before a local-first purge while signed out).
    @discardableResult
    func requestPermanentPurge(recordingID: UUID, isAutoExpiry: Bool = false, syncImmediately: Bool = true) async -> Bool {
        cancelledPurges.remove(recordingID)
        if isAutoExpiry {
            let local = try? await repository.loadRecording(id: recordingID)
            guard let manifest = local?.manifest, Self.isExpiredInTrash(manifest),
                  let revision = Self.trashRevision(of: manifest) else {
                log.info("Aborted auto-expiry purge for \(recordingID): no longer an expired Trash item")
                return false
            }
            state.autoExpiryPurges.insert(recordingID)
            state.autoExpiryTrashRevisions[recordingID] = revision
        } else {
            state.autoExpiryPurges.remove(recordingID)
            state.autoExpiryTrashRevisions.removeValue(forKey: recordingID)
        }
        state.pendingPurges.insert(recordingID)
        markRecordingDirty(recordingID)
        state.pendingAudioUploads.remove(recordingID)
        // Drop any unsent transcripts for this recording.
        dropDirtyTranscripts(for: recordingID)
        let persisted = persistState()
        // Intent-only callers purge locally next, which is only safe once the intent is durably on disk.
        guard syncImmediately else { return persisted }
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
        return cancelledPurges.remove(recordingID) == nil
    }

    private static func trashRevision(of manifest: RecordingManifest) -> Date? {
        (manifest.trashedModifiedAt ?? manifest.trashedAt).map(AfterwordJSONCoding.millisecondRounded)
    }

    /// An auto-expiry purge stays valid only while the recording is still in Trash past the retention window,
    /// with the same trash edit it was requested for (a restore + re-trash makes a new, recent one).
    private func isAutoExpiryStillValid(_ id: UUID, for manifest: RecordingManifest) -> Bool {
        guard let recorded = state.autoExpiryTrashRevisions[id],
              Self.isExpiredInTrash(manifest),
              let current = Self.trashRevision(of: manifest) else { return false }
        return current == recorded
    }

    /// The tombstone is written on top of the cached server change tag; that tag must describe the same Trash
    /// state the auto-expiry was requested for (not a restore or re-trash fetched since).
    private func cachedServerTagMatchesAutoExpiry(_ id: UUID) -> Bool {
        guard let serverRevision = state.serverTrashRevisions[id] else { return true }
        return serverRevision == state.autoExpiryTrashRevisions[id]
    }

    private func cancelAutoExpiryPurge(_ id: UUID, reason: String) {
        state.pendingPurges.remove(id)
        state.autoExpiryPurges.remove(id)
        state.autoExpiryTrashRevisions.removeValue(forKey: id)
        cancelledPurges.insert(id)
        log.info("Cancelled auto-expiry purge for \(id): \(reason)")
    }

    private static func isExpiredInTrash(_ manifest: RecordingManifest, now: Date = Date()) -> Bool {
        guard manifest.isTrashed, let trashedAt = manifest.trashedAt else { return false }
        return now.timeIntervalSince(trashedAt) >= trashRetentionInterval
    }

    /// Awaits an in-progress sync (so background leases don't return prematurely!) or starts a new one.
    /// Returns `true` if a live sync pass completed against CloudKit.
    @discardableResult
    func syncNow(sendOnly: Bool = false) async -> Bool {
        if let active = activeSyncTask {
            needsAnotherSyncPass = true
            let result = await active.value
            if needsAnotherSyncPass && activeSyncTask == nil && !paused {
                return await syncNow(sendOnly: sendOnly)
            }
            return result
        }

        // Detached so any caller spawned downstream of a CKSyncEngineDelegate callback cannot carry
        // CloudKit's private `@TaskLocal` delegate marker into `engine.sendChanges()`/`fetchChanges()` (CBT-50).
        let task = Task<Bool, Never>.detached(priority: Task.currentPriority) { [weak self] in
            guard let self else { return false }
            return await self.runSyncLoop(sendOnly: sendOnly)
        }
        activeSyncTask = task
        let succeeded = await task.value
        activeSyncTask = nil
        if needsAnotherSyncPass && !paused {
            return await syncNow(sendOnly: sendOnly)
        }
        return succeeded
    }

    /// Direct on-demand `AudioFile` download for iPhone playback (never triggered by metadata sync).
    func downloadAudioOnDemand(recordingID: UUID) async throws -> StoredRecording {
        guard let existing = try await repository.loadRecording(id: recordingID) else {
            throw RecordingRepositoryError.recordingNotFound(recordingID)
        }
        guard !existing.manifest.isTombstoned else {
            throw RecordingRepositoryError.recordingNotLive(recordingID)
        }
        if existing.hasLocalAudio {
            return existing
        }
        guard !paused, !state.isPausedForUserPurge else {
            throw SyncEngineError.syncPaused
        }
        let confirmationGeneration = state.confirmationGeneration

        let recordID = CloudKitSchema.RecordKind.audio(recordingID).recordID
        let tempDestination = stagingDir.appendingPathComponent("ondemand-\(recordingID.uuidString)-\(UUID().uuidString).audio")
        defer { try? FileManager.default.removeItem(at: tempDestination) }

        let downloadedSHA: String? = try await withCheckedThrowingContinuation { continuation in
            let operation = CKFetchRecordsOperation(recordIDs: [recordID])
            operation.desiredKeys = ["file", "audioSHA256"]
            operation.qualityOfService = .userInitiated

            let lock = NSLock()
            var fetchedSHA: String?
            var copyError: Error?

            operation.perRecordResultBlock = { _, result in
                switch result {
                case .success(let record):
                    let sha = record["audioSHA256"] as? String
                    guard let assetURL = (record["file"] as? CKAsset)?.fileURL else {
                        lock.lock(); fetchedSHA = sha; copyError = CloudKitSchema.SchemaError.missingAsset; lock.unlock()
                        return
                    }
                    // Synchronously copy CloudKit's ephemeral asset before the callback returns.
                    var failure: Error?
                    do {
                        try? FileManager.default.removeItem(at: tempDestination)
                        try FileManager.default.copyItem(at: assetURL, to: tempDestination)
                    } catch {
                        failure = error
                    }
                    lock.lock(); fetchedSHA = sha; copyError = copyError ?? failure; lock.unlock()
                case .failure(let error):
                    lock.lock(); copyError = copyError ?? error; lock.unlock()
                }
            }

            operation.fetchRecordsResultBlock = { result in
                lock.lock()
                let copyError = copyError
                let fetchedSHA = fetchedSHA
                lock.unlock()
                if let copyError {
                    continuation.resume(throwing: copyError)
                    return
                }
                switch result {
                case .success:
                    continuation.resume(returning: fetchedSHA)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }

            container.privateCloudDatabase.add(operation)
        }

        guard FileManager.default.fileExists(atPath: tempDestination.path) else {
            throw CloudKitSchema.SchemaError.missingAsset
        }

        // Re-check local state in case the recording was tombstoned while downloading.
        guard let latest = try await repository.loadRecording(id: recordingID), !latest.manifest.isTombstoned else {
            throw RecordingRepositoryError.recordingNotLive(recordingID)
        }
        if let downloadedSHA, !downloadedSHA.isEmpty, downloadedSHA.lowercased() != latest.manifest.audioSHA256 {
            throw RecordingRepositoryError.audioDigestMismatch(
                expected: latest.manifest.audioSHA256,
                actual: downloadedSHA.lowercased()
            )
        }

        // Verifies byte count + streaming SHA-256 against the current manifest and attaches the audio without
        // rewriting the manifest, so a rename/trash made during the download is preserved.
        let stored = try await repository.attachLocalAudio(id: recordingID, audioSourceURL: tempDestination)
        // Only confirm if nothing revoked cloud confirmations while downloading.
        if state.confirmationGeneration == confirmationGeneration, !paused {
            confirmAudioUpload(recordingID)
        }
        state.pendingAudioUploads.remove(recordingID)
        persistState()
        onLibraryChanged()
        log.info("Downloaded on-demand AudioFile \(recordingID) (\(latest.manifest.audioByteCount) bytes)")
        return stored
    }

    // MARK: - Sync Loop

    private func runSyncLoop(sendOnly: Bool) async -> Bool {
        var didCompleteLivePass = false
        repeat {
            needsAnotherSyncPass = false
            // Report the outcome of the latest pass, not an earlier one.
            didCompleteLivePass = false
            quotaExceededDuringPass = false
            guard !paused else {
                onStatusChanged(pausedStatus())
                return false
            }
            onStatusChanged(.syncing)
            do {
                let status = try await container.accountStatus()
                guard status == .available else {
                    onStatusChanged(.noAccount)
                    log.info("CloudKit account unavailable (\(status.rawValue)); working offline")
                    return false
                }

                let engine = try await ensureEngineStarted()
                try await verifyAccountIfNeeded()
                if !hasReconciledLocalData {
                    await reconcileUnsyncedLocalData()
                }
                try await ensureZonesQueued(on: engine)
                // Learn the server's model for transcripts we only know by cached system fields, so a weaker
                // model's transcript is never pushed over a stronger one (e.g. after upgrading the app).
                await resolveUnknownServerTranscriptModels()
                enqueuePendingChanges(on: engine)

                // Multi-pass send loop: ensures `Recording` -> `AudioFile` (and Mac purge step 1 -> step 2)
                // can complete inside the same iPhone background task lease.
                // Progress is judged by identity, not counts: a confirmed `Recording` that unlocks its
                // `AudioFile` keeps the pending count at 1 yet is real progress.
                var passes = 0
                while passes < 4 && !paused {
                    passes += 1
                    let recordsBefore = Set(engine.state.pendingRecordZoneChanges)
                    let databaseBefore = engine.state.pendingDatabaseChanges.count
                    guard !recordsBefore.isEmpty || databaseBefore > 0 else { break }
                    try await engine.sendChanges()
                    enqueuePendingChanges(on: engine)
                    let recordsAfter = Set(engine.state.pendingRecordZoneChanges)
                    let databaseAfter = engine.state.pendingDatabaseChanges.count
                    if recordsAfter.isEmpty && databaseAfter == 0 {
                        break
                    }
                    let completedSomething = !recordsBefore.isSubset(of: recordsAfter) || databaseAfter < databaseBefore
                    if !completedSomething {
                        break
                    }
                }

                if !sendOnly && !paused {
                    try await engine.fetchChanges(.init(scope: .zoneIDs(fetchZones)))
                    await retryPendingRefetches(on: engine)
                    await drainIncomingStaging()
                    await verifyPendingAudioConfirmations()
                }

                if !paused {
                    didCompleteLivePass = true
                    if quotaExceededDuringPass || isQuotaBlocked {
                        onStatusChanged(.quotaExceeded)
                        log.info("CloudKit sync pass finished with uploads held back (iCloud storage full)")
                    } else {
                        onStatusChanged(.synced(Date()))
                        log.info("CloudKit sync pass finished")
                    }
                } else {
                    onStatusChanged(pausedStatus())
                }
            } catch let ckError as CKError where ckError.code == .quotaExceeded {
                beginQuotaBackoff()
                onStatusChanged(.quotaExceeded)
                log.error("CloudKit quota exceeded: \(ckError)")
            } catch let ckError as CKError where ckError.code == .notAuthenticated {
                onStatusChanged(.noAccount)
                log.info("CloudKit not authenticated")
            } catch {
                onStatusChanged(.error(error.localizedDescription))
                log.warning("CloudKit sync error: \(error)")
            }
        } while needsAnotherSyncPass && !paused
        return didCompleteLivePass
    }

    /// Scans local storage on launch (and after zone resets) so a crash between local commit and
    /// sync-state persistence never permanently strands a recording, audio file, or transcript.
    private func reconcileUnsyncedLocalData(includeTombstones: Bool = false) async {
        // While paused after an iCloud data purge, nothing on the server can be trusted; `resumeAfterUserPurge()`
        // clears the flag and reconciles from scratch.
        guard !state.isPausedForUserPurge else { return }
        hasReconciledLocalData = true
        if let symbols = state.localProjectSymbols, !state.dirtyProjectSymbols, !hasCachedServerRecord(symbols.recordID) {
            // Never acknowledged by this server (zone reset, purge resume, crash before caching).
            state.dirtyProjectSymbols = true
            persistState()
        }
        guard let recordings = try? await repository.listRecordings(includeTrashed: true, includeTombstones: includeTombstones) else {
            return
        }
        var didMutate = false
        for rec in recordings {
            let parentID = CloudKitSchema.RecordKind.recording(rec.id).recordID
            if rec.manifest.isTombstoned {
                if !hasCachedServerRecord(parentID) {
                    markRecordingDirty(rec.id)
                    didMutate = true
                }
                continue
            }

            // A Recording the server has never acknowledged needs (re-)uploading.
            if !hasCachedServerRecord(parentID) && !state.dirtyRecordings.contains(rec.id) {
                markRecordingDirty(rec.id)
                didMutate = true
            }
            // Local audio whose AudioFile was never confirmed needs uploading, independent of whether the parent
            // Recording reached the server (a crash can land between the two saves).
            // Confirmations recorded under another (or an unknown, pre-upgrade) account don't count.
            let alreadyConfirmed = state.confirmedAudioUploadsAccount != nil
                && state.confirmedAudioUploadsAccount == state.accountRecordName
                && state.confirmedAudioUploads.contains(rec.id)
            if rec.hasLocalAudio && !alreadyConfirmed {
                let audioID = CloudKitSchema.RecordKind.audio(rec.id).recordID
                if hasCachedServerRecord(audioID) {
                    // Uploaded at some point (cached system fields), but that's history: re-confirm against the
                    // server (metadata only) before treating it as safe to evict. No re-upload needed meanwhile.
                    if state.pendingAudioVerifications.insert(rec.id).inserted {
                        didMutate = true
                    }
                } else if !state.pendingAudioUploads.contains(rec.id) {
                    state.pendingAudioUploads.insert(rec.id)
                    didMutate = true
                }
            }

            // Both Mac and iPhone transcribe (and rename speakers) locally, so either may hold an unsent transcript.
            for transcript in rec.transcriptsByEngine.values {
                let safeEngine = RecordingStoreLayout.sanitizeEngineKey(transcript.engine)
                let txID = CloudKitSchema.RecordKind.transcript(recordingID: rec.id, engineKey: safeEngine).recordID
                if !hasCachedServerRecord(txID) {
                    markTranscriptDirty("\(rec.id.uuidString.lowercased())|\(safeEngine)")
                    state.knownTranscriptNames[rec.id, default: []].insert(txID.recordName)
                    didMutate = true
                }
            }
        }
        if didMutate {
            persistState()
            log.info("Reconciled unsynced local data into CloudKit upload queue")
        }
    }

    private func ensureEngineStarted() async throws -> CKSyncEngine {
        if let engine { return engine }

        // Check user record ID when online; tolerate offline creation cleanly if cached account matches.
        if let userID = try? await container.userRecordID().recordName {
            if let savedAccount = state.accountRecordName, savedAccount != userID {
                state.isPausedForAccountMismatch = true
                isAccountVerified = false
                invalidateAudioConfirmations()
                recomputePaused()
                persistState()
                onStatusChanged(.accountChanged)
                throw SyncEngineError.accountChanged
            }
            state.accountRecordName = userID
            isAccountVerified = true
            persistState()
        }

        // Re-check after awaiting `userRecordID()` to prevent actor reentrancy from creating two engines.
        if let engine { return engine }

        let config = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: state.engineState,
            delegate: self
        )
        let engine = CKSyncEngine(config)
        self.engine = engine
        log.info("Started CKSyncEngine (\(role == .phone ? "iPhone Library-only" : "Mac Library+Audio"))")
        return engine
    }

    /// An engine started offline never checked which Apple Account is signed in; check on the first online pass
    /// so a different account's library is never mixed with this one.
    private func verifyAccountIfNeeded() async throws {
        guard !isAccountVerified else { return }
        let userID = try await container.userRecordID().recordName
        if let savedAccount = state.accountRecordName, savedAccount != userID {
            state.isPausedForAccountMismatch = true
            invalidateAudioConfirmations()
            recomputePaused()
            persistState()
            onStatusChanged(.accountChanged)
            throw SyncEngineError.accountChanged
        }
        state.accountRecordName = userID
        isAccountVerified = true
        persistState()
    }

    // MARK: - Metadata-only lookups (never download assets)

    /// Fetches only `desiredKeys` for the given records (never a `CKAsset`, so this never downloads audio).
    private func fetchRecordMetadata(
        _ recordIDs: [CKRecord.ID],
        desiredKeys: [String]
    ) async throws -> (found: [CKRecord.ID: CKRecord], missing: Set<CKRecord.ID>) {
        guard !recordIDs.isEmpty else { return ([:], []) }
        return try await withCheckedThrowingContinuation { continuation in
            let operation = CKFetchRecordsOperation(recordIDs: recordIDs)
            operation.desiredKeys = desiredKeys
            operation.qualityOfService = .utility
            let lock = NSLock()
            var found: [CKRecord.ID: CKRecord] = [:]
            var missing: Set<CKRecord.ID> = []
            var firstError: Error?
            operation.perRecordResultBlock = { recordID, result in
                lock.lock()
                defer { lock.unlock() }
                switch result {
                case .success(let record):
                    found[recordID] = record
                case .failure(let error):
                    if (error as? CKError)?.code == .unknownItem {
                        missing.insert(recordID)
                    } else {
                        firstError = firstError ?? error
                    }
                }
            }
            operation.fetchRecordsResultBlock = { result in
                lock.lock()
                let records = found
                let gone = missing
                let error = firstError
                lock.unlock()
                if records.isEmpty, gone.isEmpty, let error {
                    continuation.resume(throwing: error)
                } else if case .failure(let opError) = result, records.isEmpty, gone.isEmpty {
                    continuation.resume(throwing: opError)
                } else {
                    continuation.resume(returning: (records, gone))
                }
            }
            container.privateCloudDatabase.add(operation)
        }
    }

    /// For dirty transcripts whose server record we know only by cached system fields (e.g. after an app
    /// upgrade), fetch the server's `model` so the quality guard can run before anything is uploaded.
    private func resolveUnknownServerTranscriptModels() async {
        var unknown: [CKRecord.ID] = []
        for compoundKey in state.dirtyTranscriptKeys {
            let parts = compoundKey.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let uuid = UUID(uuidString: String(parts[0])) else { continue }
            let recordID = CloudKitSchema.RecordKind.transcript(recordingID: uuid, engineKey: String(parts[1])).recordID
            if state.serverTranscriptModels[recordID.recordName] == nil, hasCachedServerRecord(recordID) {
                unknown.append(recordID)
            }
        }
        guard !unknown.isEmpty else { return }
        do {
            let (found, missing) = try await fetchRecordMetadata(Array(unknown.prefix(200)), desiredKeys: ["model"])
            for (recordID, record) in found {
                // "" = known to have no ranked model.
                state.serverTranscriptModels[recordID.recordName] = (record["model"] as? String) ?? ""
            }
            for recordID in missing {
                // Gone on the server: upload fresh instead of on top of stale system fields.
                removeCachedServerRecord(recordID)
                state.serverTranscriptModels.removeValue(forKey: recordID.recordName)
            }
            persistState()
        } catch {
            log.warning("Couldn't look up server transcript models; holding lower-quality uploads: \(error.localizedDescription)")
        }
    }

    /// Re-confirms (metadata only) AudioFiles this device uploaded in the past, so the iPhone may evict them
    /// again under the current account. Missing ones are queued for upload.
    private func verifyPendingAudioConfirmations() async {
        guard !paused, state.accountRecordName != nil, !state.pendingAudioVerifications.isEmpty else { return }
        let ids = Array(state.pendingAudioVerifications.prefix(200))
        let recordIDs = ids.map { CloudKitSchema.RecordKind.audio($0).recordID }
        let generation = state.confirmationGeneration
        guard let (found, missing) = try? await fetchRecordMetadata(recordIDs, desiredKeys: ["audioSHA256"]) else {
            return
        }
        for id in ids {
            // A purge/sign-out/account switch during any await here makes these results meaningless.
            guard state.confirmationGeneration == generation, !paused else { break }
            let recordID = CloudKitSchema.RecordKind.audio(id).recordID
            guard let local = try? await repository.loadRecording(id: id), !local.manifest.isTombstoned else {
                state.pendingAudioVerifications.remove(id)
                continue
            }
            guard state.confirmationGeneration == generation, !paused else { break }
            if let record = found[recordID] {
                if (record["audioSHA256"] as? String)?.lowercased() == local.manifest.audioSHA256 {
                    confirmAudioUpload(id)
                } else {
                    state.pendingAudioVerifications.remove(id)
                    if local.hasLocalAudio { state.pendingAudioUploads.insert(id) }
                }
            } else if missing.contains(recordID) {
                removeCachedServerRecord(recordID)
                state.pendingAudioVerifications.remove(id)
                if local.hasLocalAudio { state.pendingAudioUploads.insert(id) }
            }
        }
        persistState()
        if let engine {
            enqueuePendingChanges(on: engine)
        }
    }

    private func ensureZonesQueued(on engine: CKSyncEngine) async throws {
        let missing = [CloudKitSchema.libraryZoneID, CloudKitSchema.audioZoneID].filter {
            !state.createdZones.contains($0.zoneName)
        }
        guard !missing.isEmpty else { return }
        engine.state.add(pendingDatabaseChanges: missing.map { .saveZone(CKRecordZone(zoneID: $0)) })
    }

    private func enqueuePendingChanges(on engine: CKSyncEngine) {
        guard !paused else { return }
        var desired: [CKSyncEngine.PendingRecordZoneChange] = []
        let uploadsAllowed = !isQuotaBlocked

        if uploadsAllowed {
            // 1. Dirty Recording metadata (create, title edit, trash, restore, tombstone)
            for id in state.dirtyRecordings {
                desired.append(.saveRecord(CloudKitSchema.RecordKind.recording(id).recordID))
            }

            // 2. Pending AudioFile uploads — ONLY once parent Recording is confirmed on server (cached system fields)
            for id in state.pendingAudioUploads {
                let parentID = CloudKitSchema.RecordKind.recording(id).recordID
                if !state.dirtyRecordings.contains(id), hasCachedServerRecord(parentID) {
                    desired.append(.saveRecord(CloudKitSchema.RecordKind.audio(id).recordID))
                }
            }

            // 3. Pending per-engine Transcript uploads — ONLY once parent Recording is confirmed and settled on server
            for compoundKey in state.dirtyTranscriptKeys {
                let parts = compoundKey.split(separator: "|", maxSplits: 1)
                guard parts.count == 2, let uuid = UUID(uuidString: String(parts[0])) else { continue }
                let engineKey = String(parts[1])
                let parentID = CloudKitSchema.RecordKind.recording(uuid).recordID
                if !state.dirtyRecordings.contains(uuid), hasCachedServerRecord(parentID) {
                    desired.append(.saveRecord(CloudKitSchema.RecordKind.transcript(recordingID: uuid, engineKey: engineKey).recordID))
                }
            }

            // 3b. Small per-entry dictation dictionary & profile records (Library zone only, never audio).
            for termKey in state.dirtyDictationTerms {
                desired.append(.saveRecord(CloudKitSchema.RecordKind.dictationTerm(termKey).recordID))
            }
            for repID in state.dirtyDictationReplacements {
                desired.append(.saveRecord(CloudKitSchema.RecordKind.dictationReplacement(repID).recordID))
            }
            for profKey in state.dirtyDictationProfiles {
                desired.append(.saveRecord(CloudKitSchema.RecordKind.dictationProfile(profKey).recordID))
            }
            // 3c. This Mac's pinned-project symbols (Library zone only, names only).
            if state.dirtyProjectSymbols, let symbols = state.localProjectSymbols {
                desired.append(.saveRecord(symbols.recordID))
            }
        }

        // 4. Stray deletes (self-cleaning tombstoned audio/transcripts + purge step 2 deletes)
        for entry in state.pendingStrayDeletes {
            let parts = entry.split(separator: "|", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let zoneID = CKRecordZone.ID(zoneName: String(parts[0]))
            let recordID = CKRecord.ID(recordName: String(parts[1]), zoneID: zoneID)
            if let kind = CloudKitSchema.RecordKind(recordID: recordID),
               let recordingID = kind.recordingID,
               !state.confirmedServerTombstones.contains(recordingID) {
                // Waits (kept in `pendingStrayDeletes`) until the parent's tombstone is confirmed on the server.
                continue
            }
            desired.append(.deleteRecord(recordID))
        }

        let existing = Set(engine.state.pendingRecordZoneChanges)
        let additions = desired.filter { !existing.contains($0) }
        if !additions.isEmpty {
            engine.state.add(pendingRecordZoneChanges: additions)
        }
    }

    // MARK: - CKSyncEngineDelegate

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs(paused ? [] : fetchZones.filter { context.options.scope.contains($0) })
        options.prioritizedZoneIDs = [CloudKitSchema.libraryZoneID]
        return options
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard !paused else { return nil }

        let allPending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !allPending.isEmpty else { return nil }

        // Prioritize Library records (metadata, transcripts, deletes) before AudioFile; max 1 AudioFile per batch.
        let ordered = allPending.sorted { lhs, rhs in
            let lhsIsAudio = isAudioChange(lhs)
            let rhsIsAudio = isAudioChange(rhs)
            return !lhsIsAudio && rhsIsAudio
        }

        var recordsToSave: [CKRecord] = []
        var recordIDsToDelete: [CKRecord.ID] = []
        var audioCountInBatch = 0
        let importApprovals = ImportUploadApprovals.load(libraryRoot: repository.layout.rootURL)
        // Uploads the pacer holds are retried when it next allows one, without waiting for another trigger.
        var pacedResume = ImportPacedResume()
        defer {
            if let date = pacedResume.earliest {
                scheduleImportUploadResume(at: date)
            }
        }

        for change in ordered {
            switch change {
            case .deleteRecord(let recordID):
                if let kind = CloudKitSchema.RecordKind(recordID: recordID) {
                    switch kind {
                    case .audio(let id), .transcript(let id, _):
                        // Child records are only ever deleted under a server-confirmed tombstone, including
                        // deletes queued by older builds.
                        guard state.confirmedServerTombstones.contains(id) else {
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            continue
                        }
                    case .recording, .dictationTerm, .dictationReplacement, .dictationProfile:
                        break
                    }
                }
                recordIDsToDelete.append(recordID)

            case .saveRecord(let recordID):
                if let hostID = DictationProjectSymbols.hostID(of: recordID) {
                    if isQuotaBlocked { continue }
                    guard hostID == projectSymbolsHostID, let symbols = state.localProjectSymbols,
                          symbols.hostID == hostID else {
                        // Only this Mac's own record is ever written from here.
                        syncEngine.state.remove(pendingRecordZoneChanges: [change])
                        continue
                    }
                    recordsToSave.append(symbols.apply(to: loadCachedServerRecord(recordID)))
                    continue
                }
                guard let kind = CloudKitSchema.RecordKind(recordID: recordID) else {
                    syncEngine.state.remove(pendingRecordZoneChanges: [change])
                    continue
                }
                if case .audio = kind, audioCountInBatch >= 1 {
                    continue
                }
                if isQuotaBlocked {
                    // Hold uploads while iCloud is full; deletes in this batch still free space. Wake up when the
                    // backoff ends so held uploads (paced imports included) don't wait for an unrelated trigger.
                    pacedResume.note(quotaBlockedUntil)
                    continue
                }
                do {
                    switch kind {
                    case .dictationTerm(let key):
                        guard let entry = dictationLedger.terms[key] else {
                            state.dirtyDictationTerms.remove(key)
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            continue
                        }
                        recordsToSave.append(CloudKitSchema.apply(dictationTerm: entry, to: loadCachedServerRecord(recordID)))
                        continue

                    case .dictationReplacement(let id):
                        guard let entry = dictationLedger.replacements[id] else {
                            state.dirtyDictationReplacements.remove(id)
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            continue
                        }
                        recordsToSave.append(CloudKitSchema.apply(dictationReplacement: entry, to: loadCachedServerRecord(recordID)))
                        continue

                    case .dictationProfile(let key):
                        guard let entry = dictationLedger.appProfiles[key] else {
                            state.dirtyDictationProfiles.remove(key)
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            continue
                        }
                        recordsToSave.append(CloudKitSchema.apply(dictationProfile: entry, to: loadCachedServerRecord(recordID)))
                        continue

                    case .recording, .audio, .transcript:
                        break
                    }

                    // Cheap manifest-only check first: an unapproved bulk import that never reached CloudKit sends
                    // nothing yet, so don't load (and decode the transcripts of) every held import on every pass.
                    if let heldID = kind.recordingID, !state.pendingPurges.contains(heldID),
                       let manifest = try? await repository.manifestState(id: heldID),
                       manifest.isBulkImport, !manifest.isTombstoned,
                       !importApprovals.isApproved(manifest.origin?.importBatchID),
                       !hasCachedServerRecord(CloudKitSchema.RecordKind.recording(heldID).recordID) {
                        continue
                    }
                    guard let recordingID = kind.recordingID,
                          let local = try await repository.loadRecording(id: recordingID) else {
                        // Gone locally (never committed or removed): drop all sync intent so it isn't re-queued forever.
                        syncEngine.state.remove(pendingRecordZoneChanges: [change])
                        if let recordingID = kind.recordingID {
                            pruneSyncState(forMissingRecording: recordingID)
                        }
                        continue
                    }

                    // Bulk imports — and imported transcripts donated to any recording — stay on this Mac until their
                    // import batch is approved for upload; approved imported audio is paced (docs/IMPORT.md).
                    if !state.pendingPurges.contains(recordingID), let gateKind = Self.importGateKind(kind, local: local) {
                        let now = Date()
                        switch ImportUploadGate.decide(
                            manifest: local.manifest, kind: gateKind, approvals: importApprovals,
                            pacer: importUploadPacer,
                            recordInCloud: hasCachedServerRecord(recordID),
                            parentInCloud: hasCachedServerRecord(CloudKitSchema.RecordKind.recording(recordingID).recordID),
                            now: now
                        ) {
                        case .allow:
                            if case .audio(let bytes) = gateKind, local.manifest.isBulkImport {
                                importUploadPacer.record(bytes: bytes, now: now)
                            }
                        case .holdUnapproved:
                            continue
                        case .holdPaced:
                            pacedResume.note(ImportUploadGate.pacedResumeDate(
                                kind: gateKind, approvals: importApprovals, pacer: importUploadPacer, now: now
                            ))
                            continue
                        }
                    }

                    switch kind {
                    case .recording(let id):
                        if state.autoExpiryPurges.contains(id),
                           !isAutoExpiryStillValid(id, for: local.manifest) || !cachedServerTagMatchesAutoExpiry(id) {
                            // Restored, or restored and trashed again, since auto-expiry was requested: never
                            // tombstone it.
                            cancelAutoExpiryPurge(id, reason: "recording is no longer the expired Trash item")
                        }
                        let manifestToSave: RecordingManifest
                        if state.pendingPurges.contains(id) && !local.manifest.isTombstoned {
                            manifestToSave = local.manifest.strippedTombstone(deletedAt: Date())
                        } else {
                            manifestToSave = local.manifest
                        }
                        let base = loadCachedServerRecord(recordID)
                        let record = CloudKitSchema.apply(manifest: manifestToSave, to: base)
                        sentRecordingGeneration[id] = recordingEditGeneration[id, default: 0]
                        recordsToSave.append(record)

                    case .audio(let id):
                        guard !local.manifest.isTombstoned, !state.pendingPurges.contains(id),
                              let audioURL = local.audioURL else {
                            state.pendingAudioUploads.remove(id)
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            continue
                        }
                        let record = CloudKitSchema.makeAudioRecord(manifest: local.manifest, audioFileURL: audioURL)
                        recordsToSave.append(record)
                        audioCountInBatch += 1

                    case .transcript(let id, let engineKey):
                        let compound = "\(id.uuidString.lowercased())|\(engineKey)"
                        guard !local.manifest.isTombstoned, !state.pendingPurges.contains(id),
                              let transcript = local.transcriptsByEngine.values.first(where: {
                                  RecordingStoreLayout.sanitizeEngineKey($0.engine) == engineKey
                              }) else {
                            state.dirtyTranscriptKeys.remove(compound)
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            continue
                        }
                        if state.serverTranscriptModels[recordID.recordName] == nil,
                           hasCachedServerRecord(recordID),
                           TranscriptModelQuality.rank(engine: engineKey, model: transcript.model) != nil {
                            // The server's model is unknown (lookup pending or failed): don't risk overwriting a
                            // stronger transcript. It stays queued until the next pass resolves the model.
                            continue
                        }
                        if let serverModel = state.serverTranscriptModels[recordID.recordName],
                           Self.isLowerQuality(localModel: transcript.model, than: serverModel, engine: transcript.engine) {
                            // Never replace a higher-quality transcript (e.g. the Mac's Large v3 Turbo) with a
                            // lower-quality one (e.g. iPhone Compact). The local copy stays on this device.
                            state.dirtyTranscriptKeys.remove(compound)
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            cleanupTranscriptStagingFile(recordingID: id, engineKey: engineKey)
                            log.info("Kept higher-quality CloudKit Transcript \(id) (\(serverModel)) over local \(transcript.model ?? "unknown")")
                            continue
                        }
                        sentTranscriptGeneration[compound] = transcriptEditGeneration[compound, default: 0]
                        let assetURL = stagingDir.appendingPathComponent("upload-\(id.uuidString.lowercased())-\(engineKey).json.gz")
                        let base = loadCachedServerRecord(recordID)
                        let record = try CloudKitSchema.makeTranscriptRecord(
                            transcript: transcript,
                            assetStagingURL: assetURL,
                            existing: base
                        )
                        recordsToSave.append(record)

                    case .dictationTerm, .dictationReplacement, .dictationProfile:
                        break
                    }
                } catch {
                    log.warning("Deferred CloudKit batch item \(recordID.recordName): \(error)")
                }

            @unknown default:
                break
            }

            if recordsToSave.count + recordIDsToDelete.count >= 25 {
                break
            }
        }

        if recordsToSave.isEmpty && recordIDsToDelete.isEmpty {
            return nil
        }

        return CKSyncEngine.RecordZoneChangeBatch(
            recordsToSave: recordsToSave,
            recordIDsToDelete: recordIDsToDelete,
            atomicByZone: false
        )
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .accountChange(let change):
            await handleAccountChange(change, syncEngine: syncEngine)
            return
        case .stateUpdate(let update):
            // Always persist the engine's latest serialization, even while paused, so a relaunch never
            // replays changes the engine has already processed.
            state.engineState = update.stateSerialization
            persistState()
            return
        default:
            break
        }

        guard !paused else { return }

        switch event {
        case .fetchedDatabaseChanges(let result):
            var didResetZone = false
            for deletion in result.deletions {
                if deletion.reason == .purged {
                    state.isPausedForUserPurge = true
                    recomputePaused()
                    // The cloud copies are gone: nothing local may be evicted on the assumption it's in iCloud.
                    invalidateAudioConfirmations()
                    state.pendingAudioVerifications.removeAll()
                    onStatusChanged(pausedStatus())
                    log.warning("CloudKit zone \(deletion.zoneID.zoneName) was purged by user; pausing sync")
                } else {
                    state.createdZones.remove(deletion.zoneID.zoneName)
                    state.engineState = nil
                    didResetZone = true
                    log.warning("CloudKit zone \(deletion.zoneID.zoneName) reset (\(deletion.reason)); clearing caches and re-seeding")
                }
            }
            if didResetZone && !paused {
                clearServerRecordCache()
                invalidateAudioConfirmations()
                state.pendingAudioVerifications.removeAll()
                state.confirmedServerTombstones.removeAll()
                state.serverTranscriptModels.removeAll()
                await reconcileUnsyncedLocalData(includeTombstones: true)
                enqueuePendingChanges(on: syncEngine)
            }
            persistState()

        case .sentDatabaseChanges(let result):
            for zone in result.savedZones {
                state.createdZones.insert(zone.zoneID.zoneName)
            }
            for failure in result.failedZoneSaves {
                log.warning("CloudKit zone save failed (\(failure.zone.zoneID.zoneName)): \(failure.error)")
            }
            persistState()

        case .fetchedRecordZoneChanges(let result):
            var changed = false
            var removedIDs: Set<UUID> = []
            for modification in result.modifications {
                let recordID = modification.record.recordID
                do {
                    if let removedID = try await acceptFetchedRecord(modification.record, syncEngine: syncEngine) {
                        removedIDs.insert(removedID)
                    }
                    state.pendingRefetches.removeValue(forKey: Self.refetchToken(recordID))
                    changed = true
                } catch {
                    handleAcceptFailure(error, recordID: recordID)
                }
            }
            for deletion in result.deletions {
                removeCachedServerRecord(deletion.recordID)
                switch CloudKitSchema.RecordKind(recordID: deletion.recordID) {
                case .recording(let id):
                    log.warning("Unexpected server deletion of Recording \(id); tombstoning locally and re-uploading tombstone")
                    if (try? await repository.purgeToTombstone(id: id)) != nil {
                        // Re-create the server tombstone so late writers (stale devices, Watch retries via a
                        // reinstalled iPhone) cannot resurrect this UUID (Invariant #4).
                        markRecordingDirty(id)
                        state.pendingAudioUploads.remove(id)
                        state.confirmedAudioUploads.remove(id)
                        dropDirtyTranscripts(for: id)
                    }
                    cleanupIncomingStaging(for: id)
                    removedIDs.insert(id)
                    changed = true
                case .audio(let id):
                    // The cloud copy is gone: never evict local audio on the assumption it can be re-downloaded,
                    // and re-upload it if this device still holds a live recording's audio.
                    state.confirmedAudioUploads.remove(id)
                    state.pendingAudioVerifications.remove(id)
                    if let local = try? await repository.loadRecording(id: id),
                       !local.manifest.isTombstoned, !state.pendingPurges.contains(id), local.hasLocalAudio {
                        state.pendingAudioUploads.insert(id)
                    }
                case .transcript:
                    state.serverTranscriptModels.removeValue(forKey: deletion.recordID.recordName)
                case .dictationTerm, .dictationReplacement, .dictationProfile:
                    break
                case nil:
                    if let hostID = DictationProjectSymbols.hostID(of: deletion.recordID) {
                        if hostID == projectSymbolsHostID {
                            // Deleted elsewhere (iCloud data management): put it back while this Mac has symbols.
                            if state.localProjectSymbols != nil { state.dirtyProjectSymbols = true }
                        } else {
                            onProjectSymbolsChanged?(.removed(hostID: hostID))
                        }
                    }
                }
            }
            publishDictationMerges()
            persistStateAndFlushServerRecords()
            enqueuePendingChanges(on: syncEngine)
            if changed {
                onLibraryChanged()
            }
            if !removedIDs.isEmpty {
                onRecordingsRemoved?(removedIDs)
            }

        case .sentRecordZoneChanges(let result):
            await handleSentRecordZoneChanges(result, syncEngine: syncEngine)

        case .didFetchRecordZoneChanges(let result):
            if let error = result.error {
                log.warning("CloudKit fetch zone \(result.zoneID.zoneName) error: \(error)")
            }

        default:
            break
        }
    }

    // MARK: - Event Handlers

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange, syncEngine: CKSyncEngine) async {
        switch change.changeType {
        case .signIn(let user):
            isSignedOut = false
            if state.accountRecordName == nil || state.accountRecordName == user.recordName {
                state.accountRecordName = user.recordName
                isAccountVerified = true
                // Back on this library's account: only an account mismatch is lifted here. A user-initiated
                // iCloud purge stays paused until `resumeAfterUserPurge()`.
                state.isPausedForAccountMismatch = false
                recomputePaused()
                // Re-derive what the server holds for this account before relying on it again.
                hasReconciledLocalData = false
                persistState()
                if paused {
                    onStatusChanged(pausedStatus())
                    log.info("CloudKit signed in with matching account; still paused after iCloud data purge")
                } else {
                    onStatusChanged(.idle)
                    log.info("CloudKit signed in with matching account; sync active")
                }
            } else {
                state.isPausedForAccountMismatch = true
                isAccountVerified = false
                invalidateAudioConfirmations()
                recomputePaused()
                persistState()
                onStatusChanged(.accountChanged)
                log.warning("CloudKit signed into a different Apple Account; sync paused and local data preserved")
            }
        case .signOut:
            isSignedOut = true
            isAccountVerified = false
            // While signed out nothing can be re-downloaded, so no local audio may be evicted.
            invalidateAudioConfirmations()
            recomputePaused()
            persistState()
            onStatusChanged(pausedStatus())
            log.info("CloudKit signed out; sync paused and local data preserved")
        case .switchAccounts:
            state.isPausedForAccountMismatch = true
            isAccountVerified = false
            invalidateAudioConfirmations()
            recomputePaused()
            persistState()
            syncEngine.state.remove(pendingRecordZoneChanges: syncEngine.state.pendingRecordZoneChanges)
            syncEngine.state.remove(pendingDatabaseChanges: syncEngine.state.pendingDatabaseChanges)
            onStatusChanged(.accountChanged)
            log.warning("CloudKit account switched; sync paused and local data preserved")
        @unknown default:
            break
        }
    }

    private func handleSentRecordZoneChanges(
        _ result: CKSyncEngine.Event.SentRecordZoneChanges,
        syncEngine: CKSyncEngine
    ) async {
        var libraryUpdated = false

        for saved in result.savedRecords {
            queueServerRecordCache(saved)
            if DictationProjectSymbols.hostID(of: saved.recordID) != nil {
                // Only clear when no newer local list replaced the one this save carried.
                if let local = state.localProjectSymbols, local.recordID == saved.recordID,
                   (saved["updatedAt"] as? Date) == local.updatedAt {
                    state.dirtyProjectSymbols = false
                    log.info("CloudKit saved \(local.symbols.count) pinned-project symbols")
                }
                continue
            }
            guard let kind = CloudKitSchema.RecordKind(recordID: saved.recordID) else { continue }
            switch kind {
            case .recording(let id):
                let savedTombstone = saved["deletedAt"] as? Date != nil
                if savedTombstone {
                    state.confirmedServerTombstones.insert(id)
                }
                if state.pendingPurges.contains(id) {
                    if savedTombstone {
                        // Purge step 1 confirmed: the server record carries `deletedAt`. Now enqueue step 2
                        // (delete audio- & known tx-*) and step 3 (local purge).
                        state.dirtyRecordings.remove(id)
                        await enqueuePurgeStepTwoAndPurgeLocally(recordingID: id)
                        libraryUpdated = true
                    } else {
                        // An older in-flight save (e.g. the Trash before Delete Now) was acknowledged; the
                        // tombstone itself still has to reach the server before anything is deleted.
                        markRecordingDirty(id)
                    }
                } else if sentRecordingGeneration[id] == nil
                            || sentRecordingGeneration[id] == recordingEditGeneration[id, default: 0] {
                    state.dirtyRecordings.remove(id)
                    if savedTombstone {
                        // A re-uploaded tombstone (e.g. after a zone reset) is now on the server: its children
                        // can go.
                        enqueueStrayDeletes(forTombstoned: id)
                    }
                } else {
                    log.info("Kept Recording \(id) dirty: a newer local edit was made after this save was sent")
                }
                log.info("CloudKit saved Recording \(id)")

            case .audio(let id):
                state.pendingAudioUploads.remove(id)
                confirmAudioUpload(id)
                log.info("CloudKit confirmed AudioFile \(id)")

            case .transcript(let id, let engineKey):
                let compound = "\(id.uuidString.lowercased())|\(engineKey)"
                if sentTranscriptGeneration[compound] == nil
                    || sentTranscriptGeneration[compound] == transcriptEditGeneration[compound, default: 0] {
                    state.dirtyTranscriptKeys.remove(compound)
                    cleanupTranscriptStagingFile(recordingID: id, engineKey: engineKey)
                }
                if let model = saved["model"] as? String {
                    state.serverTranscriptModels[saved.recordID.recordName] = model
                }
                state.knownTranscriptNames[id, default: []].insert(saved.recordID.recordName)
                log.info("CloudKit saved Transcript \(id) (\(engineKey))")

            case .dictationTerm(let key):
                state.dirtyDictationTerms.remove(key)

            case .dictationReplacement(let id):
                state.dirtyDictationReplacements.remove(id)

            case .dictationProfile(let key):
                state.dirtyDictationProfiles.remove(key)
            }
        }

        for deletedID in result.deletedRecordIDs {
            removeCachedServerRecord(deletedID)
            let token = "\(deletedID.zoneID.zoneName)|\(deletedID.recordName)"
            state.pendingStrayDeletes.remove(token)
            state.serverTranscriptModels.removeValue(forKey: deletedID.recordName)
            if case .transcript(let id, _) = CloudKitSchema.RecordKind(recordID: deletedID) {
                state.knownTranscriptNames[id]?.remove(deletedID.recordName)
            }
            log.info("CloudKit deleted \(deletedID.recordName)")
        }

        var removedIDs: Set<UUID> = []
        for failure in result.failedRecordSaves {
            if let removedID = await handleFailedSave(failure, syncEngine: syncEngine) {
                removedIDs.insert(removedID)
            }
            libraryUpdated = true
        }

        for (recordID, error) in result.failedRecordDeletes {
            if error.code == .unknownItem || error.code == .zoneNotFound {
                // Already deleted on server (or its whole zone is gone) — treat as complete.
                let token = "\(recordID.zoneID.zoneName)|\(recordID.recordName)"
                state.pendingStrayDeletes.remove(token)
                removeCachedServerRecord(recordID)
            } else {
                log.warning("CloudKit delete failed for \(recordID.recordName): \(error.code)")
            }
        }

        publishDictationMerges()
        persistStateAndFlushServerRecords()
        enqueuePendingChanges(on: syncEngine)
        if libraryUpdated {
            onLibraryChanged()
        }
        if !removedIDs.isEmpty {
            onRecordingsRemoved?(removedIDs)
        }
    }

    /// Returns the recording ID when a merge with the server moved a live recording to Trash or tombstoned it.
    private func handleFailedSave(
        _ failure: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave,
        syncEngine: CKSyncEngine
    ) async -> UUID? {
        let recordID = failure.record.recordID
        let code = failure.error.code

        if DictationProjectSymbols.hostID(of: recordID) != nil {
            // Each Mac is the only writer of its own record, so the local list always wins: retry on
            // the server's current change tag, or as a new record when the server lost it.
            switch code {
            case .serverRecordChanged:
                if let serverRecord = failure.error.serverRecord { queueServerRecordCache(serverRecord) }
                if state.localProjectSymbols != nil { state.dirtyProjectSymbols = true }
                return nil
            case .unknownItem:
                removeCachedServerRecord(recordID)
                if state.localProjectSymbols != nil { state.dirtyProjectSymbols = true }
                return nil
            default:
                break
            }
        }

        switch code {
        case .serverRecordChanged:
            guard let serverRecord = failure.error.serverRecord,
                  let kind = CloudKitSchema.RecordKind(recordID: recordID) else { return nil }
            queueServerRecordCache(serverRecord)

            switch kind {
            case .recording(let id):
                guard let serverManifest = try? CloudKitSchema.decodeManifest(from: serverRecord),
                      (try? await repository.loadRecording(id: id)) != nil else { return nil }
                if serverManifest.isTombstoned {
                    state.confirmedServerTombstones.insert(id)
                }

                // If this recording is awaiting permanent purge, never silently drop it from dirtyRecordings!
                if state.pendingPurges.contains(id) {
                    if serverManifest.isTombstoned {
                        state.dirtyRecordings.remove(id)
                        await enqueuePurgeStepTwoAndPurgeLocally(recordingID: id)
                        return nil
                    }
                    if state.autoExpiryPurges.contains(id), !isAutoExpiryStillValid(id, for: serverManifest) {
                        // Restored (or restored and re-trashed) on another device since auto-expiry was requested:
                        // honor the server's state and cancel the purge instead of retrying on its fresh tag.
                        cancelAutoExpiryPurge(id, reason: "the server copy was restored or trashed again")
                        _ = try? await repository.mergeRemoteManifest(serverManifest)
                        state.dirtyRecordings.remove(id)
                        return nil
                    }
                    // Explicit user Delete Now (or the same expired Trash item): retry the tombstone on the fresh tag.
                    markRecordingDirty(id)
                    return nil
                }

                guard let (merged, becameRemoved) = try? await repository.mergeRemoteManifest(serverManifest) else {
                    // Couldn't apply locally (disk): keep it dirty so the next pass retries the merge.
                    markRecordingDirty(id)
                    return nil
                }
                if merged.isTombstoned {
                    state.pendingAudioUploads.remove(id)
                    state.confirmedAudioUploads.remove(id)
                    if serverManifest.isTombstoned {
                        state.dirtyRecordings.remove(id)
                    } else {
                        markRecordingDirty(id)
                    }
                } else {
                    if Self.equivalentManifests(merged, serverManifest) {
                        state.dirtyRecordings.remove(id)
                    } else {
                        markRecordingDirty(id)
                    }
                }
                return becameRemoved ? id : nil

            case .audio(let id):
                if serverRecord["audioSHA256"] as? String == failure.record["audioSHA256"] as? String {
                    state.pendingAudioUploads.remove(id)
                    confirmAudioUpload(id)
                }

            case .transcript(let id, let engineKey):
                let serverCompleted = serverRecord["completedAt"] as? Date ?? .distantPast
                let localCompleted = failure.record["completedAt"] as? Date ?? .distantPast
                let serverModel = serverRecord["model"] as? String
                let localModel = failure.record["model"] as? String
                let engine = failure.record["engine"] as? String ?? engineKey
                let compound = "\(id.uuidString.lowercased())|\(engineKey)"
                if let serverModel {
                    state.serverTranscriptModels[recordID.recordName] = serverModel
                }
                if Self.transcriptWins(
                    localModel: localModel, localCompletedAt: localCompleted,
                    over: serverModel, remoteCompletedAt: serverCompleted,
                    engine: engine
                ) {
                    // Re-enqueue on top of the updated server change tag.
                    markTranscriptDirty(compound)
                } else {
                    state.dirtyTranscriptKeys.remove(compound)
                    cleanupTranscriptStagingFile(recordingID: id, engineKey: engineKey)
                }

            case .dictationTerm(let key):
                if let remote = try? CloudKitSchema.decodeDictationTerm(from: serverRecord) {
                    if dictationLedger.merge(remoteTerm: remote) { hasUnpublishedDictationMerges = true }
                    if dictationLedger.terms[key] == remote {
                        state.dirtyDictationTerms.remove(key)
                    } else {
                        state.dirtyDictationTerms.insert(key)
                    }
                }

            case .dictationReplacement(let id):
                if let remote = try? CloudKitSchema.decodeDictationReplacement(from: serverRecord) {
                    if dictationLedger.merge(remoteReplacement: remote) { hasUnpublishedDictationMerges = true }
                    if dictationLedger.replacements[id] == remote {
                        state.dirtyDictationReplacements.remove(id)
                    } else {
                        state.dirtyDictationReplacements.insert(id)
                    }
                }

            case .dictationProfile(let key):
                if let remote = try? CloudKitSchema.decodeDictationProfile(from: serverRecord) {
                    if dictationLedger.merge(remoteProfile: remote) { hasUnpublishedDictationMerges = true }
                    if dictationLedger.appProfiles[key] == remote {
                        state.dirtyDictationProfiles.remove(key)
                    } else {
                        state.dirtyDictationProfiles.insert(key)
                    }
                }
            }

        case .unknownItem:
            // Never blindly strip system fields for child records! Check parent state first.
            removeCachedServerRecord(recordID)
            if let kind = CloudKitSchema.RecordKind(recordID: recordID) {
                switch kind {
                case .recording(let id):
                    markRecordingDirty(id)
                case .audio(let id), .transcript(let id, _):
                    if let local = try? await repository.loadRecording(id: id), local.manifest.isTombstoned {
                        state.pendingAudioUploads.remove(id)
                        dropDirtyTranscripts(for: id)
                    } else {
                        // Ensure parent Recording exists before retrying child.
                        markRecordingDirty(id)
                    }
                case .dictationTerm(let key):
                    state.dirtyDictationTerms.insert(key)
                case .dictationReplacement(let id):
                    state.dirtyDictationReplacements.insert(id)
                case .dictationProfile(let key):
                    state.dirtyDictationProfiles.insert(key)
                }
            }

        case .zoneNotFound:
            state.createdZones.remove(recordID.zoneID.zoneName)
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: recordID.zoneID))])
            syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])

        case .quotaExceeded:
            beginQuotaBackoff()
            onStatusChanged(.quotaExceeded)
            log.error("CloudKit quotaExceeded saving \(recordID.recordName); retaining locally and holding uploads")

        default:
            log.warning("CloudKit save failed for \(recordID.recordName): \(code.rawValue) \(failure.error.localizedDescription)")
        }
        return nil
    }

    /// Applies a fetched record, then caches its system fields (only once the local apply succeeded, so a
    /// failed apply is re-fetched instead of being masked by a fresh change tag). Returns the recording ID when
    /// the remote change moved a live recording to Trash or tombstoned it.
    private func acceptFetchedRecord(_ record: CKRecord, syncEngine: CKSyncEngine) async throws -> UUID? {
        if let hostID = DictationProjectSymbols.hostID(of: record.recordID) {
            guard fetchZones.contains(record.recordID.zoneID),
                  let snapshot = DictationProjectSymbols(record: record) else { return nil }
            if hostID == projectSymbolsHostID {
                // Our own record: keep its change tag so the next save applies on top of it.
                queueServerRecordCache(record)
            } else {
                onProjectSymbolsChanged?(.updated(snapshot))
            }
            return nil
        }
        guard fetchZones.contains(record.recordID.zoneID),
              let kind = CloudKitSchema.RecordKind(recordID: record.recordID),
              kind.recordType == record.recordType else {
            return nil
        }
        let removedID = try await applyFetchedRecord(record, kind: kind)
        queueServerRecordCache(record)
        return removedID
    }

    private func applyFetchedRecord(_ record: CKRecord, kind: CloudKitSchema.RecordKind) async throws -> UUID? {
        switch kind {
        case .recording(let id):
            let serverManifest = try CloudKitSchema.decodeManifest(from: record)
            // Read-merge-write happens in one repository actor turn, so a local rename or trash can't land in
            // between and be overwritten by the older value.
            let (merged, becameRemoved) = try await repository.mergeRemoteManifest(serverManifest)
            let removedID: UUID? = becameRemoved ? id : nil
            if serverManifest.isTombstoned {
                state.confirmedServerTombstones.insert(id)
            }
            if merged.isTombstoned {
                state.pendingAudioUploads.remove(id)
                state.confirmedAudioUploads.remove(id)
                cleanupIncomingStaging(for: id)
                if !serverManifest.isTombstoned {
                    // Only our local tombstone exists so far: upload it; children wait until it's confirmed.
                    markRecordingDirty(id)
                } else if role == .mac {
                    // The server tombstone is confirmed: self-clean children the purging device may not have
                    // deleted (it could have died between the tombstone and step 2). Re-deleting is harmless.
                    enqueueStrayDeletes(forTombstoned: id)
                }
            } else {
                if !Self.equivalentManifests(merged, serverManifest) {
                    markRecordingDirty(id)
                }
                if state.autoExpiryPurges.contains(id), !isAutoExpiryStillValid(id, for: merged) {
                    // A restore (or restore + re-trash) fetched from another device beats a pending auto-expiry.
                    cancelAutoExpiryPurge(id, reason: "a restore was fetched from another device")
                }
            }

            // Reconcile any audio or transcript records that arrived before `Recording`!
            await applyStagedChildrenIfReady(recordingID: id)
            return removedID

        case .audio(let id):
            confirmAudioUpload(id)
            state.pendingAudioUploads.remove(id)

            if let local = try await repository.loadRecording(id: id) {
                if local.manifest.isTombstoned {
                    // Self-cleaning, but only once the server's parent tombstone is confirmed; until then make
                    // sure our tombstone is uploaded (the delete follows its acknowledgment).
                    if state.confirmedServerTombstones.contains(id) {
                        if role == .mac { enqueueStrayDelete(record.recordID) }
                    } else {
                        markRecordingDirty(id)
                    }
                    return nil
                }
                // Cheap skip on changeTokenExpired re-delivery if matching audio is already stored.
                if local.hasLocalAudio,
                   let remoteSHA = record["audioSHA256"] as? String,
                   remoteSHA.lowercased() == local.manifest.audioSHA256 {
                    return nil
                }
            }

            guard let assetURL = (record["file"] as? CKAsset)?.fileURL else {
                throw CloudKitSchema.SchemaError.missingAsset
            }
            let stagedURL = incomingAudioStagingURL(for: id)
            try FileManager.default.createDirectory(at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: stagedURL)
            try FileManager.default.copyItem(at: assetURL, to: stagedURL)

            await applyStagedChildrenIfReady(recordingID: id)
            return nil

        case .transcript(let id, let engineKey):
            state.knownTranscriptNames[id, default: []].insert(record.recordID.recordName)
            if let model = record["model"] as? String {
                state.serverTranscriptModels[record.recordID.recordName] = model
            }

            if let local = try await repository.loadRecording(id: id), local.manifest.isTombstoned {
                if state.confirmedServerTombstones.contains(id) {
                    enqueueStrayDelete(record.recordID)
                } else {
                    markRecordingDirty(id)
                }
                return nil
            }

            guard let assetURL = (record["file"] as? CKAsset)?.fileURL else {
                throw CloudKitSchema.SchemaError.missingAsset
            }
            let stagedURL = incomingTranscriptStagingURL(for: id, engineKey: engineKey)
            try FileManager.default.createDirectory(at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: stagedURL)
            try FileManager.default.copyItem(at: assetURL, to: stagedURL)

            await applyStagedChildrenIfReady(recordingID: id)
            return nil

        case .dictationTerm(let key):
            let remote = try CloudKitSchema.decodeDictationTerm(from: record)
            if dictationLedger.merge(remoteTerm: remote) { hasUnpublishedDictationMerges = true }
            if let merged = dictationLedger.terms[key], merged != remote {
                state.dirtyDictationTerms.insert(key)
            }
            return nil

        case .dictationReplacement(let id):
            let remote = try CloudKitSchema.decodeDictationReplacement(from: record)
            if dictationLedger.merge(remoteReplacement: remote) { hasUnpublishedDictationMerges = true }
            if let merged = dictationLedger.replacements[id], merged != remote {
                state.dirtyDictationReplacements.insert(id)
            }
            return nil

        case .dictationProfile(let key):
            let remote = try CloudKitSchema.decodeDictationProfile(from: record)
            if dictationLedger.merge(remoteProfile: remote) { hasUnpublishedDictationMerges = true }
            if let merged = dictationLedger.appProfiles[key], merged != remote {
                state.dirtyDictationProfiles.insert(key)
            }
            return nil
        }
    }

    private func applyStagedChildrenIfReady(recordingID: UUID) async {
        guard let stored = try? await repository.loadRecording(id: recordingID) else { return }
        if stored.manifest.isTombstoned {
            cleanupIncomingStaging(for: recordingID)
            return
        }

        let fm = FileManager.default

        // Apply staged AudioFile on Mac (accepts BOTH live and trashed recordings per P0-4!)
        let audioStaged = incomingAudioStagingURL(for: recordingID)
        if role == .mac, fm.fileExists(atPath: audioStaged.path) {
            do {
                _ = try await repository.attachLocalAudio(id: recordingID, audioSourceURL: audioStaged)
                try? fm.removeItem(at: audioStaged)
                log.info("Mac verified and committed CloudKit AudioFile \(recordingID)")
            } catch let repoError as RecordingRepositoryError {
                log.error("Dropped corrupt incoming AudioFile \(recordingID): \(repoError)")
                try? fm.removeItem(at: audioStaged)
            } catch {
                // Retain staged file for retry on transient disk/I/O failures.
                log.warning("Retaining staged AudioFile \(recordingID) after transient error: \(error)")
            }
        }

        // Apply any staged per-engine Transcripts (accepts BOTH live and trashed per P0-4!)
        let txDir = incomingTranscriptsDir(for: recordingID)
        if let files = try? fm.contentsOfDirectory(at: txDir, includingPropertiesForKeys: nil) {
            for file in files {
                do {
                    let incoming = try CloudKitSchema.decodeTranscript(from: file, expectedRecordingID: recordingID)
                    let safeEngine = RecordingStoreLayout.sanitizeEngineKey(incoming.engine)
                    let compound = "\(recordingID.uuidString.lowercased())|\(safeEngine)"
                    // Quality comparison, per-speaker name merge, and write happen in one repository actor turn,
                    // so a local re-transcription or speaker reset saved concurrently can't be clobbered.
                    let (storedTranscript, needsUpload) = try await repository.mergeRemoteTranscript(incoming)
                    if needsUpload {
                        markTranscriptDirty(compound)
                    }
                    try? fm.removeItem(at: file)
                    log.info("Applied CloudKit Transcript \(recordingID) (\(storedTranscript.engine))\(needsUpload ? "; local copy kept and queued for upload" : "")")
                } catch is CloudKitSchema.SchemaError, is DecodingError {
                    log.error("Dropped malformed incoming Transcript \(file.lastPathComponent)")
                    try? fm.removeItem(at: file)
                } catch {
                    log.warning("Retaining staged Transcript \(file.lastPathComponent) after transient error: \(error)")
                }
            }
        }
    }

    private func enqueuePurgeStepTwoAndPurgeLocally(recordingID: UUID) async {
        // Step 2: Delete AudioFile and all known Transcript records on server
        enqueueStrayDelete(CloudKitSchema.RecordKind.audio(recordingID).recordID)
        if let txNames = state.knownTranscriptNames[recordingID] {
            for name in txNames {
                enqueueStrayDelete(CKRecord.ID(recordName: name, zoneID: CloudKitSchema.libraryZoneID))
            }
        }
        // Also check local transcript keys in case any weren't tracked yet
        if let local = try? await repository.loadRecording(id: recordingID) {
            for engineKey in local.transcriptsByEngine.keys {
                let id = CloudKitSchema.RecordKind.transcript(recordingID: recordingID, engineKey: engineKey).recordID
                enqueueStrayDelete(id)
            }
        }

        // Step 3: Purge locally to stripped tombstone; only clear pendingPurges if local purge succeeds.
        do {
            _ = try await repository.purgeToTombstone(id: recordingID)
            cleanupIncomingStaging(for: recordingID)
            state.pendingPurges.remove(recordingID)
            state.autoExpiryPurges.remove(recordingID)
            state.autoExpiryTrashRevisions.removeValue(forKey: recordingID)
            state.pendingAudioUploads.remove(recordingID)
            log.info("Completed Mac purge step 1->2->3 for \(recordingID)")
        } catch RecordingRepositoryError.recordingNotFound {
            cleanupIncomingStaging(for: recordingID)
            state.pendingPurges.remove(recordingID)
            state.autoExpiryPurges.remove(recordingID)
            state.autoExpiryTrashRevisions.removeValue(forKey: recordingID)
            state.pendingAudioUploads.remove(recordingID)
        } catch {
            log.error("Local purge failed for \(recordingID); keeping pendingPurges for retry: \(error)")
        }
    }

    private func enqueueStrayDelete(_ recordID: CKRecord.ID) {
        let token = "\(recordID.zoneID.zoneName)|\(recordID.recordName)"
        state.pendingStrayDeletes.insert(token)
    }

    private func enqueueStrayDeletes(forTombstoned recordingID: UUID) {
        enqueueStrayDelete(CloudKitSchema.RecordKind.audio(recordingID).recordID)
        for name in state.knownTranscriptNames[recordingID] ?? [] {
            enqueueStrayDelete(CKRecord.ID(recordName: name, zoneID: CloudKitSchema.libraryZoneID))
        }
    }

    // MARK: - Dirty-state bookkeeping

    private func markRecordingDirty(_ id: UUID) {
        state.dirtyRecordings.insert(id)
        recordingEditGeneration[id, default: 0] += 1
    }

    private func markTranscriptDirty(_ compound: String) {
        state.dirtyTranscriptKeys.insert(compound)
        transcriptEditGeneration[compound, default: 0] += 1
    }

    private func dropDirtyTranscripts(for recordingID: UUID) {
        let prefix = "\(recordingID.uuidString.lowercased())|"
        state.dirtyTranscriptKeys = state.dirtyTranscriptKeys.filter { !$0.hasPrefix(prefix) }
    }

    /// A recording that no longer exists locally can't be uploaded; forget every pending intent for it.
    private func pruneSyncState(forMissingRecording id: UUID) {
        state.dirtyRecordings.remove(id)
        state.pendingAudioUploads.remove(id)
        state.pendingPurges.remove(id)
        state.autoExpiryPurges.remove(id)
        state.autoExpiryTrashRevisions.removeValue(forKey: id)
        state.pendingAudioVerifications.remove(id)
        dropDirtyTranscripts(for: id)
        recordingEditGeneration.removeValue(forKey: id)
        sentRecordingGeneration.removeValue(forKey: id)
        persistState()
    }

    private var isQuotaBlocked: Bool {
        guard let quotaBlockedUntil else { return false }
        if Date() >= quotaBlockedUntil {
            self.quotaBlockedUntil = nil
            return false
        }
        return true
    }

    private func beginQuotaBackoff() {
        quotaExceededDuringPass = true
        quotaBlockedUntil = Date().addingTimeInterval(Self.quotaBackoffInterval)
    }

    /// Retries staged incoming audio/transcripts whose apply failed transiently or that arrived before their
    /// `Recording`, instead of waiting for another record of the same recording to arrive.
    private func drainIncomingStaging() async {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix("incoming-") {
            let raw = String(entry.lastPathComponent.dropFirst("incoming-".count))
            guard let id = UUID(uuidString: raw) else { continue }
            guard (try? await repository.loadRecording(id: id)) != nil else { continue }
            await applyStagedChildrenIfReady(recordingID: id)
            // Remove the folder once nothing is left in it.
            let remainingAudio = fm.fileExists(atPath: incomingAudioStagingURL(for: id).path)
            let remainingTranscripts = (try? fm.contentsOfDirectory(atPath: incomingTranscriptsDir(for: id).path)) ?? []
            if !remainingAudio && remainingTranscripts.isEmpty {
                cleanupIncomingStaging(for: id)
            }
        }
    }

    /// What the import upload gate needs to know about a record about to be sent (nil for non-recording records).
    private static func importGateKind(_ kind: CloudKitSchema.RecordKind, local: StoredRecording) -> ImportUploadGate.RecordKind? {
        switch kind {
        case .recording:
            return .recording
        case .audio:
            return .audio(bytes: local.manifest.audioByteCount)
        case .transcript(_, let engineKey):
            let transcript = local.transcriptsByEngine.values.first { RecordingStoreLayout.sanitizeEngineKey($0.engine) == engineKey }
            return .transcript(transcript?.provenance)
        case .dictationTerm, .dictationReplacement, .dictationProfile:
            return nil
        }
    }

    /// Manifest equality at CloudKit's millisecond date precision, so sub-millisecond differences from JSON
    /// round-trips never mark a recording dirty and re-upload it on every fetch.
    private static func equivalentManifests(_ lhs: RecordingManifest, _ rhs: RecordingManifest) -> Bool {
        func ms(_ date: Date?) -> Int64? {
            date.map { Int64(($0.timeIntervalSince1970 * 1_000.0).rounded()) }
        }
        return lhs.id == rhs.id
            && ms(lhs.createdAt) == ms(rhs.createdAt)
            && lhs.sourceDevice == rhs.sourceDevice
            && lhs.audioFilename == rhs.audioFilename
            && lhs.durationMs == rhs.durationMs
            && lhs.audioByteCount == rhs.audioByteCount
            && lhs.audioSHA256.lowercased() == rhs.audioSHA256.lowercased()
            && lhs.localeIdentifier == rhs.localeIdentifier
            && lhs.endReason == rhs.endReason
            && lhs.continuationOf == rhs.continuationOf
            && lhs.title == rhs.title
            && ms(lhs.titleModifiedAt) == ms(rhs.titleModifiedAt)
            && ms(lhs.trashedAt) == ms(rhs.trashedAt)
            && ms(lhs.trashedModifiedAt) == ms(rhs.trashedModifiedAt)
            && ms(lhs.deletedAt) == ms(rhs.deletedAt)
            && lhs.origin == rhs.origin
            && lhs.recordedAt == rhs.recordedAt
            && lhs.tags == rhs.tags
            && ms(lhs.tagsModifiedAt) == ms(rhs.tagsModifiedAt)
            && lhs.testing == rhs.testing
            && ms(lhs.testingModifiedAt) == ms(rhs.testingModifiedAt)
            && lhs.captureGroupID == rhs.captureGroupID
    }

    // MARK: - Transcript quality ordering

    private static func modelQuality(engine: String, model: String?) -> Int? {
        TranscriptModelQuality.rank(engine: RecordingStoreLayout.sanitizeEngineKey(engine), model: model)
    }

    private static func isLowerQuality(localModel: String?, than serverModel: String?, engine: String) -> Bool {
        TranscriptModelQuality.isLower(localModel, than: serverModel, engine: RecordingStoreLayout.sanitizeEngineKey(engine))
    }

    /// Whether the local transcript should win over the remote one: higher model quality first, then the newer
    /// `completedAt` (re-transcriptions and speaker renames bump it).
    private static func transcriptWins(
        localModel: String?, localCompletedAt: Date,
        over remoteModel: String?, remoteCompletedAt: Date,
        engine: String
    ) -> Bool {
        TranscriptModelQuality.prefersLocal(
            localModel: localModel, localCompletedAt: localCompletedAt,
            remoteModel: remoteModel, remoteCompletedAt: remoteCompletedAt,
            engine: RecordingStoreLayout.sanitizeEngineKey(engine)
        )
    }


    // MARK: - Server Record System-Fields Cache & Staging Helpers

    private func serverRecordURL(for recordID: CKRecord.ID) -> URL {
        let safe = "\(recordID.zoneID.zoneName)__\(recordID.recordName)"
            .replacingOccurrences(of: "/", with: "_")
        return serverRecordsDir.appendingPathComponent("\(safe).cksys")
    }

    private func hasCachedServerRecord(_ recordID: CKRecord.ID) -> Bool {
        FileManager.default.fileExists(atPath: serverRecordURL(for: recordID).path)
    }

    private func cacheServerRecord(_ record: CKRecord) {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        try? archiver.encodedData.write(to: serverRecordURL(for: record.recordID), options: .atomic)
    }

    private func loadCachedServerRecord(_ recordID: CKRecord.ID) -> CKRecord? {
        guard let data = try? Data(contentsOf: serverRecordURL(for: recordID)),
              let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else {
            return nil
        }
        unarchiver.requiresSecureCoding = true
        let record = CKRecord(coder: unarchiver)
        unarchiver.finishDecoding()
        return record
    }

    private func removeCachedServerRecord(_ recordID: CKRecord.ID) {
        try? FileManager.default.removeItem(at: serverRecordURL(for: recordID))
    }

    private func clearServerRecordCache() {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: serverRecordsDir, includingPropertiesForKeys: nil) {
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
    }

    private func incomingAudioStagingURL(for recordingID: UUID) -> URL {
        stagingDir
            .appendingPathComponent("incoming-\(recordingID.uuidString.lowercased())", isDirectory: true)
            .appendingPathComponent("audio")
    }

    private func incomingTranscriptsDir(for recordingID: UUID) -> URL {
        stagingDir
            .appendingPathComponent("incoming-\(recordingID.uuidString.lowercased())", isDirectory: true)
            .appendingPathComponent("transcripts", isDirectory: true)
    }

    private func incomingTranscriptStagingURL(for recordingID: UUID, engineKey: String) -> URL {
        incomingTranscriptsDir(for: recordingID)
            .appendingPathComponent("\(RecordingStoreLayout.sanitizeEngineKey(engineKey)).json.gz")
    }

    private func cleanupIncomingStaging(for recordingID: UUID) {
        let dir = stagingDir.appendingPathComponent("incoming-\(recordingID.uuidString.lowercased())", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    private func cleanupTranscriptStagingFile(recordingID: UUID, engineKey: String) {
        let url = stagingDir.appendingPathComponent("upload-\(recordingID.uuidString.lowercased())-\(engineKey).json.gz")
        try? FileManager.default.removeItem(at: url)
    }

    private func isAudioChange(_ change: CKSyncEngine.PendingRecordZoneChange) -> Bool {
        if case .saveRecord(let id) = change,
           case .audio = CloudKitSchema.RecordKind(recordID: id) {
            return true
        }
        return false
    }

    // MARK: - Fetched-record apply failures & direct re-fetch

    private static func refetchToken(_ recordID: CKRecord.ID) -> String {
        "\(recordID.zoneID.zoneName)|\(recordID.recordName)"
    }

    private static func isPermanentApplyError(_ error: Error) -> Bool {
        error is CloudKitSchema.SchemaError || error is DecodingError || error is RecordingRepositoryError
    }

    /// Quarantines only malformed records; transient local failures (disk full, I/O) are queued for a
    /// bounded number of direct re-fetches because the engine's change token has already moved past them.
    private func handleAcceptFailure(_ error: Error, recordID: CKRecord.ID) {
        let token = Self.refetchToken(recordID)
        if Self.isPermanentApplyError(error) {
            state.pendingRefetches.removeValue(forKey: token)
            state.quarantinedRecords.insert(recordID.recordName)
            log.error("Quarantined malformed CloudKit record \(recordID.recordName): \(error)")
            return
        }
        let attempts = (state.pendingRefetches[token] ?? 0) + 1
        if attempts > Self.maxRefetchAttempts {
            state.pendingRefetches.removeValue(forKey: token)
            state.quarantinedRecords.insert(recordID.recordName)
            log.error("Giving up on CloudKit record \(recordID.recordName) after \(attempts - 1) local apply failures: \(error)")
        } else {
            state.pendingRefetches[token] = attempts
            log.warning("Transient failure applying CloudKit record \(recordID.recordName) (attempt \(attempts)); will re-fetch: \(error)")
        }
    }

    private func retryPendingRefetches(on engine: CKSyncEngine) async {
        guard !paused, !state.pendingRefetches.isEmpty else { return }
        let recordIDs: [CKRecord.ID] = state.pendingRefetches.keys.compactMap { token in
            let parts = token.split(separator: "|", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let zoneID = CKRecordZone.ID(zoneName: String(parts[0]))
            guard fetchZones.contains(zoneID) else { return nil }
            return CKRecord.ID(recordName: String(parts[1]), zoneID: zoneID)
        }
        let invalidTokens = Set(state.pendingRefetches.keys).subtracting(recordIDs.map(Self.refetchToken))
        for token in invalidTokens {
            state.pendingRefetches.removeValue(forKey: token)
        }
        guard !recordIDs.isEmpty else {
            persistState()
            return
        }

        let fetched: [(CKRecord, URL?)]
        let missing: [CKRecord.ID]
        do {
            (fetched, missing) = try await fetchRecordsCopyingAssets(recordIDs)
        } catch {
            log.warning("Direct re-fetch of \(recordIDs.count) CloudKit record(s) failed; will retry next sync: \(error)")
            return
        }

        var changed = false
        var removedIDs: Set<UUID> = []
        for missingID in missing {
            // Deleted on the server meanwhile: nothing left to apply.
            state.pendingRefetches.removeValue(forKey: Self.refetchToken(missingID))
        }
        for (record, assetCopy) in fetched {
            defer {
                if let assetCopy { try? FileManager.default.removeItem(at: assetCopy) }
            }
            do {
                if let removedID = try await acceptFetchedRecord(record, syncEngine: engine) {
                    removedIDs.insert(removedID)
                }
                state.pendingRefetches.removeValue(forKey: Self.refetchToken(record.recordID))
                changed = true
                log.info("Applied re-fetched CloudKit record \(record.recordID.recordName)")
            } catch {
                handleAcceptFailure(error, recordID: record.recordID)
            }
        }
        publishDictationMerges()
        persistStateAndFlushServerRecords()
        enqueuePendingChanges(on: engine)
        if changed {
            onLibraryChanged()
        }
        if !removedIDs.isEmpty {
            onRecordingsRemoved?(removedIDs)
        }
    }

    /// Fetches records directly and synchronously copies each `file` asset (CloudKit deletes its asset
    /// files when the operation finishes) into staging, re-pointing the record's asset at the copy.
    private func fetchRecordsCopyingAssets(_ recordIDs: [CKRecord.ID]) async throws -> ([(CKRecord, URL?)], [CKRecord.ID]) {
        let staging = stagingDir
        return try await withCheckedThrowingContinuation { continuation in
            let operation = CKFetchRecordsOperation(recordIDs: recordIDs)
            operation.qualityOfService = .utility
            let lock = NSLock()
            var fetched: [(CKRecord, URL?)] = []
            var missing: [CKRecord.ID] = []
            var firstError: Error?

            operation.perRecordResultBlock = { recordID, result in
                switch result {
                case .success(let record):
                    var copyURL: URL?
                    if let assetURL = (record["file"] as? CKAsset)?.fileURL {
                        let destination = staging.appendingPathComponent("refetch-\(UUID().uuidString)")
                        do {
                            try FileManager.default.copyItem(at: assetURL, to: destination)
                            record["file"] = CKAsset(fileURL: destination)
                            copyURL = destination
                        } catch {
                            lock.lock(); firstError = firstError ?? error; lock.unlock()
                            return
                        }
                    }
                    lock.lock(); fetched.append((record, copyURL)); lock.unlock()
                case .failure(let error):
                    if (error as? CKError)?.code == .unknownItem {
                        lock.lock(); missing.append(recordID); lock.unlock()
                    } else {
                        lock.lock(); firstError = firstError ?? error; lock.unlock()
                    }
                }
            }
            operation.fetchRecordsResultBlock = { result in
                lock.lock()
                let records = fetched
                let gone = missing
                let error = firstError
                lock.unlock()
                if case .failure(let opError) = result, records.isEmpty, gone.isEmpty {
                    continuation.resume(throwing: opError)
                    return
                }
                if records.isEmpty, gone.isEmpty, let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: (records, gone))
            }
            container.privateCloudDatabase.add(operation)
        }
    }

    /// Saves the ledger and tells the app once, after every dictionary record of an event is merged.
    private func publishDictationMerges() {
        guard hasUnpublishedDictationMerges else { return }
        hasUnpublishedDictationMerges = false
        persistDictationLedger()
        onDictationLedgerChanged?()
    }

    private func persistDictationLedger() {
        do {
            try dictationLedger.save(to: dictationLedgerURL)
        } catch {
            log.error("Failed persisting DictationSyncLedger: \(error)")
        }
    }

    @discardableResult
    private func persistState() -> Bool {
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: stateURL, options: .atomic)
            return true
        } catch {
            log.error("Failed persisting CloudKit sync state: \(error)")
            return false
        }
    }

    /// Records what a server record says (transcript model, Recording trash revision) and queues its system
    /// fields for caching; `persistStateAndFlushServerRecords()` writes the state first, then the tags.
    private func queueServerRecordCache(_ record: CKRecord) {
        switch CloudKitSchema.RecordKind(recordID: record.recordID) {
        case .transcript:
            state.serverTranscriptModels[record.recordID.recordName] = (record["model"] as? String) ?? ""
        case .recording(let id):
            if let manifest = try? CloudKitSchema.decodeManifest(from: record) {
                state.serverTrashRevisions[id] = manifest.isTrashed ? (Self.trashRevision(of: manifest) ?? .distantPast) : .distantPast
            }
        default:
            break
        }
        pendingServerRecordCacheWrites.append(record)
    }

    private func persistStateAndFlushServerRecords() {
        persistState()
        let records = pendingServerRecordCacheWrites
        pendingServerRecordCacheWrites.removeAll()
        for record in records {
            cacheServerRecord(record)
        }
    }

    private enum SyncEngineError: LocalizedError {
        case missingContainerIdentifier
        case accountChanged
        case syncPaused

        var errorDescription: String? {
            switch self {
            case .missingContainerIdentifier: return "Missing AfterwordCloudKitContainer in Info.plist."
            case .accountChanged: return "Signed into a different Apple Account."
            case .syncPaused: return "iCloud sync is paused, so audio can't be downloaded right now."
            }
        }
    }
}
#endif
