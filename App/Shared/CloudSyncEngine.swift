#if os(iOS) || os(macOS)
import AfterwordCore
import CloudKit
import Foundation
import os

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

/// The cleanup settings every device shares, as the one `dictation-cloud-settings` record of the `Library` zone. Small
/// scalars, never a key and never audio.
extension DictationCloudSettings {
    static var recordID: CKRecord.ID { CKRecord.ID(recordName: recordName, zoneID: CloudKitSchema.libraryZoneID) }

    func apply(to existing: CKRecord?) -> CKRecord {
        let record = existing ?? CKRecord(recordType: Self.recordType, recordID: Self.recordID)
        record["schemaVersion"] = 1 as NSNumber
        record["cleanupTier"] = cleanupTier.rawValue as NSString
        record["cloudModel"] = cloudModel.rawValue as NSString
        record["useCloudInAutomatic"] = (useCloudInAutomatic ? 1 : 0) as NSNumber
        record["sendSurroundingContext"] = (sendSurroundingContext ? 1 : 0) as NSNumber
        record["modifiedAt"] = modifiedAt as NSDate
        return record
    }

    /// Nil for a record this build can't follow: a tier or model a newer one added is left alone, never swapped.
    init?(record: CKRecord) {
        guard record.recordType == Self.recordType, record.recordID == Self.recordID,
              let tier = (record["cleanupTier"] as? String).flatMap(DictationCleanupTier.init(rawValue:)),
              let model = CloudTextModel(saved: record["cloudModel"] as? String, among: CloudTextModel.forCleanup),
              let modifiedAt = record["modifiedAt"] as? Date else { return nil }
        self.init(
            cleanupTier: tier, cloudModel: model,
            useCloudInAutomatic: (record["useCloudInAutomatic"] as? NSNumber)?.boolValue ?? true,
            sendSurroundingContext: (record["sendSurroundingContext"] as? NSNumber)?.boolValue ?? true,
            modifiedAt: AfterwordJSONCoding.millisecondRounded(modifiedAt)
        )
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

/// Sync with the user's private CloudKit database, built on `CKSyncEngine`, over the four zones of `CloudZone`.
/// - `Library` zone: `Recording` (`rec-<uuid>`) + per-engine `Transcript` (`tx-<uuid>-<engineKey>`) + per-preset
///   AI `Summary` (`sum-<uuid>-<preset>`) + notes and their topics (`NotesCloudSync.swift`)
/// - `Audio` zone: immutable `AudioFile` (`audio-<uuid>`) + files attached to notes
/// - `Private` and `PrivateAssets` zones: the same for the Private section, sealed (`PrivateCloudSync.swift`). Losing one
///   half's zones never touches the other half: not its cached change tags, its confirmations or what waits to be sent.
///
/// Key invariants enforced:
/// - iPhone scopes `CKSyncEngine` fetches strictly to the zones without large files (metadata sync never downloads audio).
/// - Mutable fields (`title`, `trashedAt`, `deletedAt`) apply over cached server system fields and
///   merge deterministically on `serverRecordChanged` (`deletedAt` sticky; `title`/`trashedAt` LWW).
/// - Trashed recordings still accept/keep audio, transcripts and summaries; only tombstones are purged/self-cleaned.
/// - Mac purge strictly confirms `deletedAt` on `rec-` BEFORE deleting `audio-` and `tx-*` and purging locally.
/// - Explicit `pendingAudioUploads` & `confirmedAudioUploads` sets govern uploads and iPhone LRU eviction.
actor AfterwordCloudSync: CKSyncEngineDelegate {
    enum Role: Sendable {
        case phone
        case mac
    }

    private struct DurableSyncState: Codable {
        /// The CloudKit database everything below is about. Nil in a file from an older build, which used Development.
        var environment: String?
        var accountRecordName: String?
        var engineState: CKSyncEngine.State.Serialization?
        @OrEmpty var createdZones: Set<String>
        /// Zones CloudKit said don't exist, by name. Nothing is saved to one, and it isn't created again, until a fetch
        /// has shown that the user didn't delete it (`establishZoneLoss`).
        @OrEmpty var lostZones: Set<String>
        @OrEmpty var dirtyRecordings: Set<UUID>
        @OrEmpty var pendingAudioUploads: Set<UUID>
        @OrEmpty var confirmedAudioUploads: Set<UUID>
        @OrEmpty var dirtyTranscriptKeys: Set<String> // "<uuid>|<sanitizedEngine>"
        @OrEmpty var dirtySummaryKeys: Set<String> // "<uuid>|<preset>"
        @OrEmpty var pendingPurges: Set<UUID>
        @OrEmpty var autoExpiryPurges: Set<UUID>
        /// Child record names in the Library zone per recording (transcripts and summaries), deleted with it.
        @OrEmpty var knownTranscriptNames: [UUID: Set<String>]
        @OrEmpty var pendingStrayDeletes: Set<String> // "<zoneName>|<recordName>"
        /// Records given up on until the next launch: "<zoneName>|<recordName>".
        @OrEmpty var quarantinedRecords: Set<String>
        /// Set when the user deleted Afterword's iCloud data or reset their encrypted data. Persisted so a relaunch never
        /// silently recreates zones and re-uploads everything; cleared only by `resumeAfterUserPurge()`.
        @OrEmpty var isPausedForUserPurge: Bool
        /// The same for the Private section alone: only its zones were deleted or reset.
        @OrEmpty var isPrivatePausedForUserPurge: Bool
        /// Bumped whenever a zone, by name, was deleted or is started afresh. An answer about a save sent before that says
        /// nothing about the zone there is now.
        @OrEmpty var zoneGenerations: [String: Int]
        /// Fetched records whose local apply failed transiently (disk/I-O), keyed "<zoneName>|<recordName>"
        /// with an attempt count. Re-fetched directly after each sync pass instead of being lost forever
        /// once the change token advances.
        @OrEmpty var pendingRefetches: [String: Int]
        /// Last known server `Transcript.grade` (the `model`, marked for a call transcribed channel by channel and for a
        /// live preview) per Transcript record name, so a lower-quality model's transcript (e.g. iPhone Compact) is never
        /// pushed over a higher-quality one (e.g. Mac Large v3 Turbo).
        @OrEmpty var serverTranscriptModels: [String: String]
        /// Set when the signed-in Apple Account differs from the one this library syncs with. Kept separate from
        /// `isPausedForUserPurge` so resuming after a purge can never upload one account's library to another.
        @OrEmpty var isPausedForAccountMismatch: Bool
        /// The trash edit (`trashedModifiedAt ?? trashedAt`) an auto-expiry purge was requested for. A restore and
        /// re-trash produces a different revision, which cancels the purge.
        @OrEmpty var autoExpiryTrashRevisions: [UUID: Date]
        /// Bumped whenever cloud copies can no longer be relied on (purge, sign-out, account switch, zone reset).
        @OrEmpty var confirmationGeneration: Int
        /// The account `confirmedAudioUploads` were confirmed under.
        var confirmedAudioUploadsAccount: String?
        /// Recordings whose tombstone is confirmed on the server (fetched, acknowledged, or seen in a conflict).
        /// Child records are only deleted for these.
        @OrEmpty var confirmedServerTombstones: Set<UUID>
        /// Local audio whose AudioFile was uploaded earlier (cached system fields) but must be re-confirmed
        /// against the server before the iPhone may evict it.
        @OrEmpty var pendingAudioVerifications: Set<UUID>
        /// Trash revision of the `rec-` record whose system fields are cached (`.distantPast` = not trashed), so
        /// an auto-expiry tombstone is only written on top of the same Trash state it was requested for.
        @OrEmpty var serverTrashRevisions: [UUID: Date]
        /// Dirty per-entry dictation dictionary / profile records in the `Library` zone, on disk as older builds keep
        /// them so a device put back on one still uploads them.
        @OrEmpty private var dirtyDictationTerms: Set<String>
        @OrEmpty private var dirtyDictationReplacements: Set<UUID>
        @OrEmpty private var dirtyDictationProfiles: Set<String>
        var dirtyDictation: Set<String> {
            get { dirtyDictationTerms.union(dirtyDictationReplacements.map(SyncedDictationEntry.replacementID)).union(dirtyDictationProfiles) }
            set {
                dirtyDictationTerms = newValue.filter { $0.hasPrefix("dterm-") }
                dirtyDictationReplacements = Set(newValue.compactMap(SyncedDictationEntry.replacementUUID))
                dirtyDictationProfiles = newValue.filter { $0.hasPrefix("dprof-") }
            }
        }
        /// This Mac's pinned-project symbols as last published, and whether CloudKit still needs them.
        var localProjectSymbols: DictationProjectSymbols?
        @OrEmpty var dirtyProjectSymbols: Bool
        /// The shared cleanup settings as this device knows them, and whether CloudKit still needs them.
        var cloudSettings: DictationCloudSettingsLedger?
        @OrEmpty var dirtyCloudSettings: Bool
        /// Builds without notes read past every note record and kept a change token that says so. A build that finds
        /// this false goes back for them once (`findSkippedNotes`).
        @OrEmpty var hasFoundSkippedNotes: Bool
        /// The same for the Private section.
        @OrEmpty var hasFoundSkippedPrivateItems: Bool
        /// Private items changed both here and in iCloud, which only the key can bring together: "<zoneName>|<recordName>".
        /// They are fetched again once the section is unlocked, and nothing is saved over them before.
        @OrEmpty var awaitingUnlock: Set<String>
        /// How far Sync Now's own look at each zone has read (`catchUp`), by zone name: an archived `CKServerChangeToken`.
        /// Apart from `engineState`, which only `CKSyncEngine` writes.
        @OrEmpty var catchUpTokens: [String: Data]
    }

    let role: Role
    private let container: CKContainer
    private let repository: FileRecordingRepository
    let notes: NoteRepository
    private let rootURL: URL
    private let serverRecordsDir: URL
    let stagingDir: URL
    let log: AppLog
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
    /// Fired when another device's edit of the shared cleanup settings arrives.
    private let onCloudSettingsChanged: (@Sendable () -> Void)?
    /// Fired once per fetch or send event that changed notes, topics or attachments here.
    let onNotesChanged: (@Sendable () -> Void)?
    /// Fired once per fetch or send event that changed something in the Private section.
    private let onPrivateChanged: (@Sendable () -> Void)?
    /// This install's `DictationProjectSymbols` host ID.
    private let projectSymbolsHostID: String

    private var engine: CKSyncEngine?
    private var state: DurableSyncState
    private var dictationLedger: DictationSyncLedger
    private let dictationLedgerURL: URL
    /// Remote records were merged into the ledger since it was last published (`publishDictationMerges`).
    private var hasUnpublishedDictationMerges = false
    var noteUploads = NoteUploads()
    var hasUnpublishedNoteChanges = false
    /// The Private section's files, as they can be handled without its key.
    let replica: PrivateReplica
    let moves: PrivateMoveJournal
    /// Set while the Private section is unlocked on this device.
    var privateStores: PrivateStores?
    /// What this launch has found to differ from iCloud in the Private section.
    var privateUploads: Set<PrivateItem> = []
    /// Files taken off private notes whose deletion this launch has queued.
    var sentPrivateDeletes: Set<PrivateItem> = []
    /// What goes from the Private section because its 30 days in Recently Deleted are over.
    var expiredPrivateItems: [PrivateItem: ExpiredPrivateItem] = [:]
    var hasUnpublishedPrivateChanges = false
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
    /// Sync Now was pressed, and no pass has looked at iCloud for it since (`catchUp`).
    private var needsCatchUp = false
    private var hasReconciledLocalData = false
    /// Records this launch already gave another try after an earlier one gave up on them.
    private var hasRetriedQuarantined = false
    /// False when the engine was started offline without checking the signed-in Apple Account.
    private var isAccountVerified = false
    /// Set by a `quotaExceeded` save failure during the current pass so it isn't masked as "synced".
    private var quotaExceededDuringPass = false
    /// While set, uploads are held back (deletes still go out and free space) instead of retrying in a loop.
    private var quotaBlockedUntil: Date?
    /// Spreads approved bulk-import audio uploads out (in memory; a relaunch at most allows one more early upload).
    private var importUploadPacer = ImportUploadPacer()
    /// Wakes a send pass when the pacer next allows a held import upload, or when the full-storage backoff ends:
    /// CloudKit asks for batches only when something triggers sync, so without it paced uploads stop after the
    /// first file (CBT-39).
    private var uploadResumeTimer: ImportUploadResumeTimer?

    /// Local edit generations: an acknowledgment only clears a dirty flag when no newer local edit was made
    /// after the acknowledged batch was built (otherwise the newer edit would never be uploaded).
    private var recordingEditGeneration: [UUID: Int] = [:]
    private var sentRecordingGeneration: [UUID: Int] = [:]
    /// The generation of its zone when a save was built.
    private var sentZoneGenerations: [CKRecord.ID: Int] = [:]
    /// Audio confirmation generation at the moment an `AudioFile` save was built; a late ACK or conflict from before an
    /// `Audio` zone loss/invalidation must never re-confirm the missing audio as evictable.
    private var sentAudioConfirmationGeneration: [UUID: Int] = [:]
    private var transcriptEditGeneration: [String: Int] = [:]
    private var sentTranscriptGeneration: [String: Int] = [:]
    private var summaryEditGeneration: [String: Int] = [:]
    private var sentSummaryGeneration: [String: Int] = [:]
    /// Summaries `saveSummary` has announced but not stored yet: what is stored now must not go up in their place.
    private var savingSummaryKeys: Set<String> = []

    private static let trashRetentionInterval: TimeInterval = 30 * 24 * 60 * 60
    private static let quotaBackoffInterval: TimeInterval = 15 * 60

    init(
        role: Role,
        repository: FileRecordingRepository,
        notes: NoteRepository,
        rootURL: URL,
        log: AppLog,
        onLibraryChanged: @escaping @Sendable () -> Void,
        onStatusChanged: @escaping @Sendable (CloudSyncStatus) -> Void,
        onRecordingsRemoved: (@Sendable (Set<UUID>) -> Void)? = nil,
        onDictationLedgerChanged: (@Sendable () -> Void)? = nil,
        onProjectSymbolsChanged: (@Sendable (DictationProjectSymbolsChange) -> Void)? = nil,
        onCloudSettingsChanged: (@Sendable () -> Void)? = nil,
        onNotesChanged: (@Sendable () -> Void)? = nil,
        onPrivateChanged: (@Sendable () -> Void)? = nil
    ) throws {
        self.role = role
        guard let identifier = Bundle.main.object(forInfoDictionaryKey: "AfterwordCloudKitContainer") as? String,
              identifier.hasPrefix("iCloud.") else {
            throw SyncEngineError.missingContainerIdentifier
        }
        self.container = CKContainer(identifier: identifier)
        self.repository = repository
        self.notes = notes
        self.rootURL = rootURL
        self.serverRecordsDir = rootURL.appendingPathComponent("ServerRecords", isDirectory: true)
        self.stagingDir = rootURL.appendingPathComponent("Staging", isDirectory: true)
        self.log = log
        self.onLibraryChanged = onLibraryChanged
        self.onStatusChanged = onStatusChanged
        self.onRecordingsRemoved = onRecordingsRemoved
        self.onDictationLedgerChanged = onDictationLedgerChanged
        self.onProjectSymbolsChanged = onProjectSymbolsChanged
        self.onCloudSettingsChanged = onCloudSettingsChanged
        self.onNotesChanged = onNotesChanged
        self.onPrivateChanged = onPrivateChanged
        replica = PrivateReplica(libraryRoot: repository.layout.rootURL)
        moves = PrivateMoveJournal(libraryRoot: repository.layout.rootURL)
        self.projectSymbolsHostID = DictationProjectSymbols.localHostID()
        self.dictationLedgerURL = rootURL.appendingPathComponent("DictationSyncLedger.json")
        self.dictationLedger = DictationSyncLedger.load(from: dictationLedgerURL)

        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: serverRecordsDir, withIntermediateDirectories: true)
        // Staging holds transient CloudKit asset copies (up to full audio files): never back them up.
        try stagingDir.createBackupExcludedDirectory()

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
        let environment = Bundle.main.object(forInfoDictionaryKey: "AfterwordCloudKitEnvironment") as? String ?? "Development"
        if fm.fileExists(atPath: stateURL.path), environment != (state.environment ?? "Development") {
            // The first Production build over a daily one, or back. The other database's records, account ID and
            // confirmations say nothing about this one, so the launch reconciliation queues the whole library.
            // An account-mismatch pause goes too: only the library's own account lifts it, and its ID may differ here.
            log.warning("CloudKit environment is now \(environment); starting sync afresh")
            let old = state
            state = DurableSyncState()
            // Without its mark a Trash expiry would pass for a Delete Now; the hub asks for it again.
            state.pendingPurges = old.pendingPurges.subtracting(old.autoExpiryPurges)
            state.isPausedForUserPurge = old.isPausedForUserPurge
            state.isPrivatePausedForUserPurge = old.isPrivatePausedForUserPurge
            state.localProjectSymbols = old.localProjectSymbols
            try fm.removeItem(at: serverRecordsDir)
            try fm.createDirectory(at: serverRecordsDir, withIntermediateDirectories: true)
        }
        state.environment = environment
        // Nothing fetched yet, so nothing skipped.
        if state.engineState == nil { (state.hasFoundSkippedNotes, state.hasFoundSkippedPrivateItems) = (true, true) }
        // Older builds saved most of these without their zone, and then never found them again.
        state.quarantinedRecords = Set(state.quarantinedRecords.map { name in
            guard !name.contains("|") else { return name }
            return "\(name.hasPrefix("audio-") || name.hasPrefix("natt-") ? CloudZone.audio.rawValue : CloudZone.library.rawValue)|\(name)"
        })
        let loadedState = self.state
        self.paused = loadedState.isPausedForUserPurge || loadedState.isPausedForAccountMismatch
    }

    private func recomputePaused() {
        let wasPaused = paused
        paused = state.isPausedForUserPurge || state.isPausedForAccountMismatch || isSignedOut
        if paused, let timer = uploadResumeTimer {
            Task.detached { await timer.cancel() }
        } else if wasPaused, !paused, uploadResumeTimer != nil {
            // Signed back in / resumed: a wake-up cancelled by the pause would otherwise leave held uploads
            // waiting for an unrelated trigger. The next batch re-holds and reschedules as needed.
            scheduleUploadResume(at: Date())
        }
    }

    /// Schedules (or keeps an earlier) wake-up for the moment a held upload may go.
    private func scheduleUploadResume(at date: Date) {
        let timer = uploadResumeTimer ?? ImportUploadResumeTimer { [weak self] in await self?.resumeHeldUploads() }
        uploadResumeTimer = timer
        // Detached so CKSyncEngineDelegate's private `@TaskLocal` re-entrancy marker never leaks
        // from `nextRecordZoneChangeBatch` / `handleEvent` into the timer or its wake-up pass (CBT-50).
        Task.detached { await timer.schedule(at: date) }
    }

    private func resumeHeldUploads() async {
        guard !paused else { return }
        log.info("Resuming held uploads")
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
    /// evicted until it is confirmed again under the current account, and the next Sync Now reads every zone from the start.
    private func invalidateAudioConfirmations() {
        state.catchUpTokens.removeAll()
        state.confirmedAudioUploads.removeAll()
        state.confirmedAudioUploadsAccount = nil
        state.confirmationGeneration &+= 1
    }

    private func generation(of zoneID: CKRecordZone.ID) -> Int { state.zoneGenerations[zoneID.zoneName, default: 0] }

    /// What this device knew about a zone's records no longer holds.
    private func forgetZone(_ zone: CloudZone) {
        state.zoneGenerations[zone.rawValue, default: 0] &+= 1
        state.catchUpTokens[zone.rawValue] = nil
        removeCachedServerRecords(in: zone.id)
        if zone.isPrivate { hasReconciledLocalData = false }
    }

    /// Whether nothing is exchanged with a zone, while others may go on.
    private func isPaused(_ zoneID: CKRecordZone.ID) -> Bool {
        paused || (state.isPrivatePausedForUserPurge && CloudZone(zoneID)?.isPrivate == true)
    }

    /// Whether the Apple Account signed in now is known to be the one this library belongs to.
    func isAccountConfirmed() -> Bool { isAccountVerified && !state.isPausedForAccountMismatch && !isSignedOut }

    /// Whether the user deleted the Private section's iCloud data, and hasn't asked for it to be sent again.
    func isPrivateSyncPaused() -> Bool { state.isPrivatePausedForUserPurge }

    /// The user deleted Afterword's iCloud data, or reset their encrypted data. Either way CloudKit's rule is not to send
    /// it all again unasked: sync stops, and every recording here stays, until `resumeAfterUserPurge()`. When only the
    /// Private section's data is gone, only that stops.
    private func pauseAfterUserDeletion(of zoneID: CKRecordZone.ID, reason: String) {
        if CloudZone(zoneID)?.isPrivate == true {
            state.isPrivatePausedForUserPurge = true
            for zone in CloudZone.allCases where zone.isPrivate { forgetZone(zone) }
            hasUnpublishedPrivateChanges = true
            log.warning("CloudKit zone \(zoneID.zoneName) was deleted by the user (\(reason)); pausing sync of the Private section")
            return
        }
        state.isPausedForUserPurge = true
        recomputePaused()
        // The cloud copies are gone: nothing local may be evicted on the assumption it's in iCloud.
        invalidateAudioConfirmations()
        state.pendingAudioVerifications.removeAll()
        onStatusChanged(pausedStatus())
        log.warning("CloudKit zone \(zoneID.zoneName) was deleted by the user (\(reason)); pausing sync")
    }

    private static func isZoneMissing(_ error: CKError) -> Bool {
        error.code == .zoneNotFound || error.code == .userDeletedZone
    }

    /// CloudKit answered that a whole zone isn't there. The iPhone may learn it no other way, as it never fetches `Audio`.
    private func noteZoneLoss(_ zoneID: CKRecordZone.ID, _ error: CKError) {
        guard !isPaused(zoneID) else { return }
        state.catchUpTokens[zoneID.zoneName] = nil
        if let zone = CloudZone(zoneID), zone.isPrivate {
            forgetZone(zone)
        } else if zoneID == CloudKitSchema.libraryZoneID {
            forgetZone(.library)
            state.confirmedServerTombstones.removeAll()
            state.serverTranscriptModels.removeAll()
            hasReconciledLocalData = false
        } else if zoneID == CloudKitSchema.audioZoneID {
            // Every copy in it may be gone, not just this one: no local audio is evictable until the next pass has
            // compared it with the server again.
            invalidateAudioConfirmations()
            state.zoneGenerations[zoneID.zoneName, default: 0] &+= 1
            removeCachedServerRecords(named: "natt-", in: zoneID)
            hasReconciledLocalData = false
        }
        // A zone this device hasn't created (again) yet, e.g. right after `resumeAfterUserPurge()`, says nothing new.
        let wasThere = state.createdZones.contains(zoneID.zoneName)
        let didResetEncryptedData = (error.userInfo[CKErrorUserDidResetEncryptedDataKey] as? NSNumber)?.boolValue == true
        if wasThere, error.code == .userDeletedZone || didResetEncryptedData {
            pauseAfterUserDeletion(of: zoneID, reason: didResetEncryptedData ? "encrypted data reset" : "deleted in Settings")
        } else {
            log.warning("CloudKit zone \(zoneID.zoneName) not found; holding its uploads until it's clear why")
            state.createdZones.remove(zoneID.zoneName)
            state.lostZones.insert(zoneID.zoneName)
            if wasThere { scheduleUploadResume(at: Date()) }
        }
        persistState()
    }

    /// Finds out why a zone is gone before `ensureZonesQueued` may create it again. The fetch reports a deletion with its
    /// reason (`.fetchedDatabaseChanges`), which pauses sync if it was the user's.
    private func establishZoneLoss(on engine: CKSyncEngine) async throws {
        let lost = state.lostZones
        guard !lost.isEmpty else { return }
        do {
            try await engine.fetchChanges(.init(scope: .allExcluding(excludedFetchZones)))
        } catch let error as CKError where Self.isZoneMissing(error)
            || (error.code == .partialFailure && error.partialErrorsByItemID?.values.allSatisfy { ($0 as? CKError).map(Self.isZoneMissing) ?? false } == true) {
            // The lost zone's own changes. Its deletion, if there was one, came before them.
        }
        guard !paused else { return }
        state.lostZones.subtract(lost)
        persistState()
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
        CloudZone.fetched(
            byPhone: role == .phone,
            createdZones: state.createdZones,
            privatePaused: state.isPrivatePausedForUserPurge
        ).map(\.id)
    }

    /// Zones excluded from `CKSyncEngine` `.allExcluding` fetches: always excludes `Audio` and `PrivateAssets` on iPhone
    /// (Invariant 3), any Private zone not yet created or paused for a user purge, and CloudKit's default zone.
    /// Even so the engine asks iCloud for nothing unless a push told it of changes, so Sync Now looks for itself (`catchUp`).
    private var excludedFetchZones: [CKRecordZone.ID] {
        var excluded = CloudZone.excludedFromFetch(
            byPhone: role == .phone,
            createdZones: state.createdZones,
            privatePaused: state.isPrivatePausedForUserPurge
        ).map(\.id)
        excluded.append(CKRecordZone.default().zoneID)
        return excluded
    }

    // MARK: - Public Coordination API

    /// Audio confirmed to exist in CloudKit under the current account, i.e. safe for iPhone cache eviction,
    /// with the confirmation generation to re-check right before each eviction. Empty whenever sync is paused
    /// (signed out, account switched, iCloud data deleted), since the cloud copy can't be relied on.
    func confirmedAudioSnapshot() -> (ids: Set<UUID>, generation: Int) {
        guard confirmationsAreValid else { return ([], state.confirmationGeneration) }
        return (state.confirmedAudioUploads, state.confirmationGeneration)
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

    /// Explicit user choice after deleting Afterword's iCloud data elsewhere: recreate the zones and
    /// re-upload this device's local library (including tombstones, so deletions stay fenced). The Private section has a
    /// choice of its own (`resumePrivateAfterUserPurge`).
    func resumeAfterUserPurge() async {
        // Never lift an account-mismatch pause from here: that would upload this library to another account.
        guard state.isPausedForUserPurge, !state.isPausedForAccountMismatch else {
            if state.isPausedForAccountMismatch { onStatusChanged(.accountChanged) }
            return
        }
        // Confirm the signed-in account is the one this library belongs to before re-uploading anything.
        do {
            try await verifyAccount()
        } catch SyncEngineError.accountChanged {
            log.warning("Refused to resume sync after purge: a different Apple Account is signed in")
            return
        } catch {
            onStatusChanged(.error("Couldn't confirm the iCloud account: \(error.localizedDescription)"))
            return
        }
        log.warning("User resumed CloudKit sync after iCloud data purge; re-seeding zones from local library")
        state.isPausedForUserPurge = false
        recomputePaused()
        for zone in CloudZone.allCases where !zone.isPrivate {
            forgetZone(zone)
            state.createdZones.remove(zone.rawValue)
            state.lostZones.remove(zone.rawValue)
        }
        invalidateAudioConfirmations()
        state.pendingAudioVerifications.removeAll()
        state.confirmedServerTombstones.removeAll()
        state.pendingRefetches = state.pendingRefetches.filter { token, _ in
            Self.recordID(fromToken: token).flatMap { CloudZone($0.zoneID) }?.isPrivate == true
        }
        state.serverTranscriptModels.removeAll()
        if let recordings = try? await repository.listRecordings(includeTrashed: true, includeTombstones: true) {
            for rec in recordings {
                markRecordingDirty(rec.id)
            }
        }
        await reconcileUnsyncedLocalData(includeTombstones: true)
        persistState()
        onStatusChanged(.idle)
        // The zones first: a record sent to one that isn't back yet is refused.
        if let engine { try? await ensureZonesQueued(on: engine) }
        await sendPending()
    }

    /// The same for the Private section: its zones are made again and everything in it goes up. While the open library is
    /// paused too, that waits until it isn't.
    func resumePrivateAfterUserPurge() async {
        guard state.isPrivatePausedForUserPurge else { return }
        log.warning("User resumed sync of the Private section after its iCloud data was deleted")
        state.isPrivatePausedForUserPurge = false
        for zone in CloudZone.allCases where zone.isPrivate {
            forgetZone(zone)
            state.createdZones.remove(zone.rawValue)
            state.lostZones.remove(zone.rawValue)
        }
        state.awaitingUnlock.removeAll()
        // Another device may have sent its half already.
        state.hasFoundSkippedPrivateItems = false
        persistState()
        onPrivateChanged?()
        guard !paused else { return onStatusChanged(pausedStatus()) }
        if let engine { try? await ensureZonesQueued(on: engine) }
        await sendPending()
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
        queueForAutomaticSync()
    }

    /// Hands what is pending to `CKSyncEngine`, which sends it by itself once it can. `syncNow` stops before that
    /// while offline or signed out, and then nothing else would send it when the network is back.
    func queueForAutomaticSync() {
        if let engine { enqueuePendingChanges(on: engine) }
    }

    /// A second copy of the app added recordings: rescan the library (as at launch) and send whatever the upload gate
    /// allows.
    func reconcileAfterExternalImportChange() async {
        await reconcileUnsyncedLocalData()
        await sendPending()
    }

    /// Call when this device originates or Watch-ingests a new recording.
    func markLocalRecordingCreated(id: UUID) async {
        recordLocalUploadIntent(id: id)
        await sendPending()
    }

    /// Call once with every recording the user just renamed, tagged, trashed, or restored.
    func markManifestsUpdated(ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        ids.forEach(markRecordingDirty)
        persistState()
        await sendPending()
    }

    /// Call when this device made or changed the transcript for `(recordingID, engineID)`. Only records that it
    /// has to be uploaded; the next `syncNow` does it, so no caller waits for iCloud.
    func recordTranscriptCreated(recordingID: UUID, engineID: String) {
        markTranscriptDirty(recordingID, engineID)
        persistState()
        queueForAutomaticSync()
    }

    /// Stores a summary this device made and records that it has to be uploaded, like `recordTranscriptCreated`.
    ///
    /// The upload intent is on disk before the summary is, so a quit between the two can't leave it unsynced
    /// (reconciliation only finds summaries the server has never seen). It is sent only once the summary is stored:
    /// until then a batch would carry the one being replaced, and its acknowledgment would settle the new one too.
    func saveSummary(_ summary: RecordingSummary) async throws {
        let key = Self.summaryKey(summary.recordingId, summary.preset)
        savingSummaryKeys.insert(key)
        defer { savingSummaryKeys.remove(key) }
        markSummaryDirty(summary.recordingId, summary.preset)
        persistState()
        // If this is refused, the intent sends what's stored, if anything.
        try await repository.saveSummary(summary)
        markSummaryDirty(summary.recordingId, summary.preset)
        persistState()
        queueForAutomaticSync()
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
            state.dirtyDictation.formUnion(dirty)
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
    func setDictationBase(_ base: [String: DictationValue]?) {
        guard dictationLedger.base != base else { return }
        dictationLedger.base = base
        persistDictationLedger()
    }

    /// Records an edit of the shared cleanup settings made on this device, for upload by the next `syncNow`, and
    /// returns what another device chose that `local` doesn't have yet (nil: in step).
    func exchangeCloudSettings(_ local: DictationCloudSettings) -> (pending: DictationCloudSettings?, hasLocalChanges: Bool) {
        var ledger = state.cloudSettings ?? DictationCloudSettingsLedger()
        let isEdited = ledger.reconcileForSync(local)
        if ledger != state.cloudSettings {
            state.cloudSettings = ledger
            if isEdited { state.dirtyCloudSettings = true }
            persistState()
        }
        if isEdited, let engine { enqueuePendingChanges(on: engine) }
        return (ledger.pending, isEdited)
    }

    /// The preferences now hold `settings`.
    func didApplyCloudSettings(_ settings: DictationCloudSettings) {
        state.cloudSettings?.didApply(settings)
        persistState()
    }

    /// Mac: publishes the multi-part identifiers this Mac scanned from its pinned project folders
    /// as its own `Library`-zone `DictationProjectSymbols` record (names only, never paths).
    ///
    /// An empty list never creates a record (a Mac without pinned projects publishes nothing);
    /// it only empties this Mac's earlier record (all projects unpinned). An unchanged list goes up
    /// again only after a day, so an iPhone that passed over the record (before CBT-118 it ignored
    /// these) gets it without waiting for a project to change.
    func publishLocalProjectSymbols(_ symbols: [String], hostLabel: String) async {
        guard role == .mac else { return }
        let sanitized = DictationProjectSymbols.sanitized(symbols)
        if let current = state.localProjectSymbols {
            guard current.symbols != sanitized || current.hostLabel != String(hostLabel.prefix(64))
                    || (!sanitized.isEmpty && Date().timeIntervalSince(current.updatedAt) > 86_400) else { return }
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
        await sendPending()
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
        // Drop any unsent transcripts and summaries for this recording.
        dropDirtyChildren(for: recordingID)
        let persisted = persistState()
        queueForAutomaticSync()
        // Intent-only callers purge locally next, which is only safe once the intent is durably on disk.
        guard syncImmediately else { return persisted }
        await sendPending()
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
        forgetPurge(id)
        cancelledPurges.insert(id)
        log.info("Cancelled auto-expiry purge for \(id): \(reason)")
    }

    static func isExpiredInTrash(_ manifest: RecordingManifest, now: Date = Date()) -> Bool {
        guard manifest.isTrashed, let trashedAt = manifest.trashedAt else { return false }
        return now.timeIntervalSince(trashedAt) >= trashRetentionInterval
    }

    /// Awaits an in-progress sync (so background leases don't return prematurely!) or starts a new one.
    /// Returns `true` if a live sync pass completed against CloudKit. `userInitiated`: a Sync Now button, which also
    /// looks for what no push announced (`catchUp`), and ends the wait after a full iCloud storage, as the user may just
    /// have made room.
    @discardableResult
    func syncNow(userInitiated: Bool = false) async -> Bool {
        if userInitiated {
            quotaBlockedUntil = nil
            needsCatchUp = true
        }
        if let active = activeSyncTask {
            needsAnotherSyncPass = true
            let result = await active.value
            if needsAnotherSyncPass && activeSyncTask == nil && !paused {
                return await syncNow()
            }
            return result
        }

        // Detached so any caller spawned downstream of a CKSyncEngineDelegate callback cannot carry
        // CloudKit's private `@TaskLocal` delegate marker into `engine.sendChanges()`/`fetchChanges()` (CBT-50).
        let task = Task<Bool, Never>.detached(priority: Task.currentPriority) { [weak self] in
            guard let self else { return false }
            return await self.runSyncLoop()
        }
        activeSyncTask = task
        let succeeded = await task.value
        activeSyncTask = nil
        if needsAnotherSyncPass && !paused {
            return await syncNow()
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
        guard let record = try await fetchRecords([recordID], keys: ["file", "audioSHA256"], quality: .userInitiated, copyingAssets: true).found[recordID],
              let copy = (record["file"] as? CKAsset)?.fileURL else {
            throw CloudKitSchema.SchemaError.missingAsset
        }
        defer { try? FileManager.default.removeItem(at: copy) }
        let downloadedSHA = record["audioSHA256"] as? String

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
        let stored = try await repository.attachLocalAudio(id: recordingID, audioSourceURL: copy)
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

    /// Throws while nothing can be fetched from iCloud: signed out, another Apple Account, or its data deleted.
    func requireNotPaused() throws {
        guard !paused else { throw SyncEngineError.syncPaused }
    }

    func sendPending() async {
        if let engine { enqueuePendingChanges(on: engine) }
        _ = await syncNow()
    }

    // MARK: - Sync Loop

    private func runSyncLoop() async -> Bool {
        var didCompleteLivePass = false
        repeat {
            needsAnotherSyncPass = false
            // Report the outcome of the latest pass, not an earlier one.
            didCompleteLivePass = false
            quotaExceededDuringPass = false
            // Lifts the pause when the library's own Apple Account is signed in again.
            if state.isPausedForAccountMismatch { try? await verifyAccount() }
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
                try await establishZoneLoss(on: engine)
                guard !paused else {
                    onStatusChanged(pausedStatus())
                    return false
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
                for _ in 1...4 {
                    guard !paused else { break }
                    let recordsBefore = Set(engine.state.pendingRecordZoneChanges)
                    let databaseBefore = engine.state.pendingDatabaseChanges.count
                    guard !recordsBefore.isEmpty || databaseBefore > 0 else { break }
                    try await engine.sendChanges()
                    enqueuePendingChanges(on: engine)
                    let recordsAfter = Set(engine.state.pendingRecordZoneChanges)
                    let databaseAfter = engine.state.pendingDatabaseChanges.count
                    guard !recordsBefore.isSubset(of: recordsAfter) || databaseAfter < databaseBefore else { break }
                }

                if !paused {
                    try await engine.fetchChanges(.init(scope: .allExcluding(excludedFetchZones)))
                    requeueQuarantinedOnce()
                    try await findSkippedRecords()
                    let isCatchingUp = needsCatchUp
                    if isCatchingUp {
                        // Before it starts: pressed again meanwhile, it is due again. So it is without an answer from iCloud.
                        needsCatchUp = false
                        do { try await catchUp(on: engine) } catch {
                            needsCatchUp = true
                            throw error
                        }
                    }
                    try await retryPendingRefetches(
                        on: engine,
                        quality: isCatchingUp ? .userInitiated : .utility,
                        throwOnFetchError: isCatchingUp
                    )
                    await drainIncomingStaging()
                    await retryConfirmedPurges()
                    await verifyPendingAudioConfirmations()
                }

                if !paused {
                    didCompleteLivePass = true
                    if quotaExceededDuringPass || isQuotaBlocked {
                        onStatusChanged(.quotaExceeded)
                        if let quotaBlockedUntil { scheduleUploadResume(at: quotaBlockedUntil) }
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
        if state.cloudSettings?.current != nil, !state.dirtyCloudSettings, !hasCachedServerRecord(DictationCloudSettings.recordID) {
            state.dirtyCloudSettings = true
            persistState()
        }
        let unsentDictation = dictationLedger.entries.keys.filter {
            !state.dirtyDictation.contains($0) && !hasCachedServerRecord(CloudKitSchema.RecordKind.dictation($0).recordID)
        }
        if !unsentDictation.isEmpty {
            state.dirtyDictation.formUnion(unsentDictation)
            persistState()
        }
        reconcileNotes()
        reconcilePrivateItems()
        await retryConfirmedPurges()
        guard let recordings = try? await repository.listRecordings(includeTrashed: true, includeTombstones: true) else {
            return
        }
        var didMutate = false
        for rec in recordings {
            let parentID = CloudKitSchema.RecordKind.recording(rec.id).recordID
            // An edit saved here that never got as far as `dirtyRecordings` (the app quit in between, or a second copy
            // made it) shows as a difference from what the server last held.
            if hasCachedServerRecord(parentID), !state.dirtyRecordings.contains(rec.id), !state.pendingPurges.contains(rec.id) {
                let server = cachedServerManifest(rec.id)
                if let server, server.isTombstoned == rec.manifest.isTombstoned {
                    if !server.isTombstoned, !rec.manifest.isSameContent(as: server) {
                        markRecordingDirty(rec.id)
                        didMutate = true
                    }
                } else if server?.isTombstoned == false {
                    // Deleted here only.
                    markRecordingDirty(rec.id)
                    didMutate = true
                } else if state.pendingRefetches[Self.token(parentID)] == nil {
                    // Deleted on the server only, or cached by a build that didn't keep the manifest: the next pass
                    // fetches the record and merges it, which finds any difference.
                    state.pendingRefetches[Self.token(parentID)] = 0
                    didMutate = true
                }
            }
            if rec.manifest.isTombstoned {
                if includeTombstones, !hasCachedServerRecord(parentID) {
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

            // Both Mac and iPhone transcribe (and rename speakers) locally, so either may hold an unsent transcript
            // (including a full transcript that replaced a cached server preview before its dirty bit was persisted).
            for transcript in rec.transcriptsByEngine.values {
                let txID = CloudKitSchema.RecordKind.transcript(recordingID: rec.id, engineKey: transcript.engine).recordID
                let serverGrade = state.serverTranscriptModels[txID.recordName]
                let upgradesServer = serverGrade.map {
                    TranscriptModelQuality.isLower($0, than: transcript.grade, engine: transcript.engine)
                } ?? false
                if !hasCachedServerRecord(txID) || upgradesServer {
                    markTranscriptDirty(rec.id, transcript.engine)
                    didMutate = true
                }
            }
            for preset in rec.summaries.keys
            where !hasCachedServerRecord(CloudKitSchema.RecordKind.summary(recordingID: rec.id, preset: preset).recordID) {
                markSummaryDirty(rec.id, preset)
                didMutate = true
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
        do {
            try await verifyAccount()
        } catch SyncEngineError.accountChanged {
            throw SyncEngineError.accountChanged
        } catch {}

        // Re-check after awaiting `userRecordID()` to prevent actor reentrancy from creating two engines.
        if let engine { return engine }

        let config = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: state.engineState,
            delegate: self
        )
        let engine = CKSyncEngine(config)
        self.engine = engine
        log.info("Started CKSyncEngine (\(CloudZone.fetched(byPhone: role == .phone).map(\.rawValue).joined(separator: ", ")))")
        return engine
    }

    /// An engine started offline never checked which Apple Account is signed in; check on the first online pass
    /// so a different account's library is never mixed with this one.
    private func verifyAccountIfNeeded() async throws {
        if !isAccountVerified { try await verifyAccount() }
    }

    private func verifyAccount() async throws {
        let userID = try await container.userRecordID().recordName
        guard (state.accountRecordName ?? userID) == userID else {
            pauseForOtherAccount()
            throw SyncEngineError.accountChanged
        }
        acceptAccount(userID)
    }

    /// This library's Apple Account is signed in (again). Only an account mismatch is lifted here: a user-initiated
    /// iCloud purge stays paused until `resumeAfterUserPurge()`.
    private func acceptAccount(_ userID: String) {
        state.accountRecordName = userID
        isAccountVerified = true
        state.isPausedForAccountMismatch = false
        recomputePaused()
        // Re-derive what the server holds for this account before relying on it again.
        hasReconciledLocalData = false
        persistState()
    }

    private func pauseForOtherAccount() {
        state.isPausedForAccountMismatch = true
        isAccountVerified = false
        invalidateAudioConfirmations()
        recomputePaused()
        persistState()
        onStatusChanged(.accountChanged)
    }

    // MARK: - Direct fetches

    /// Fetches these records now. Pass `keys` without `file` for metadata only (never downloads audio). With
    /// `copyingAssets`, each file is copied into staging before CloudKit deletes its own copy (when the operation
    /// finishes) and the record points at the copy, which the caller removes.
    func fetchRecords(
        _ recordIDs: [CKRecord.ID], keys: [String]? = nil, quality: QualityOfService = .utility, copyingAssets: Bool = false
    ) async throws -> (found: [CKRecord.ID: CKRecord], missing: Set<CKRecord.ID>) {
        guard !recordIDs.isEmpty else { return ([:], []) }
        let staging = stagingDir
        let outcome = OSAllocatedUnfairLock(uncheckedState: (found: [CKRecord.ID: CKRecord](), missing: Set<CKRecord.ID>(), error: Error?.none))
        let lostZones = OSAllocatedUnfairLock(uncheckedState: [CKRecordZone.ID: CKError]())
        defer {
            for (zoneID, error) in lostZones.withLockUnchecked({ $0 }) { noteZoneLoss(zoneID, error) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            let operation = CKFetchRecordsOperation(recordIDs: recordIDs)
            operation.desiredKeys = keys
            operation.qualityOfService = quality
            operation.perRecordResultBlock = { recordID, result in
                do {
                    let record = try result.get()
                    for key in copyingAssets ? CloudKitSchema.assetKeys : [] {
                        guard let asset = (record[key] as? CKAsset)?.fileURL else { continue }
                        let copy = staging.appendingPathComponent("fetched-\(UUID().uuidString)")
                        try FileManager.default.copyItem(at: asset, to: copy)
                        record[key] = CKAsset(fileURL: copy)
                    }
                    outcome.withLockUnchecked { $0.found[recordID] = record }
                } catch let error as CKError where error.code == .unknownItem {
                    outcome.withLockUnchecked { _ = $0.missing.insert(recordID) }
                } catch {
                    if let error = error as? CKError, Self.isZoneMissing(error) {
                        lostZones.withLockUnchecked { $0[recordID.zoneID] = error }
                    }
                    outcome.withLockUnchecked { $0.error = $0.error ?? error }
                }
            }
            operation.fetchRecordsResultBlock = { result in
                let (found, missing, recordError) = outcome.withLockUnchecked { $0 }
                if found.isEmpty, missing.isEmpty {
                    continuation.resume(with: Result { try result.get(); if let recordError { throw recordError }; return (found, missing) })
                } else {
                    continuation.resume(returning: (found, missing))
                }
            }
            container.privateCloudDatabase.add(operation)
        }
    }

    /// Queues every note and private record in iCloud for a direct fetch, once: an older build on this device may have read
    /// past them, and its change token never brings them again (CBT-118 was the same trap). Names only, no files. One read
    /// before that is fetched again, since it may have changed or be deleted; a large file never changes.
    private func findSkippedRecords() async throws {
        let zones = fetchZones.filter {
            CloudZone($0)?.isPrivate == true ? !state.hasFoundSkippedPrivateItems : !state.hasFoundSkippedNotes
        }
        guard !zones.isEmpty else { return }
        for zoneID in zones {
            var token: CKServerChangeToken?
            var isMoreComing = true
            while isMoreComing {
                let page = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: zoneID, since: token, desiredKeys: [])
                for recordID in page.modificationResultsByID.keys {
                    switch CloudKitSchema.RecordKind(recordID: recordID) {
                    case .notes(.attachment)? where hasCachedServerRecord(recordID): continue
                    case .privateItem(let item)? where item.isAsset && hasCachedServerRecord(recordID): continue
                    case .notes?, .privateItem?: break
                    default: continue
                    }
                    state.pendingRefetches[Self.token(recordID)] = state.pendingRefetches[Self.token(recordID)] ?? 0
                }
                (token, isMoreComing) = (page.changeToken, page.moreComing)
            }
        }
        state.hasFoundSkippedNotes = true
        if zones.contains(where: { CloudZone($0)?.isPrivate == true }) { state.hasFoundSkippedPrivateItems = true }
        persistState()
    }

    /// Sync Now's own look at iCloud (CBT-203). `CKSyncEngine` fetches nothing until a push tells it of changes, so what a
    /// dropped push announced would wait for the next one. This reads what changed in each zone this device follows (never
    /// an iPhone's large files: Invariant 3) since the last look, change tags only, and queues what isn't here for
    /// `retryPendingRefetches`, which applies it like anything else that is fetched. The engine's own state is left alone:
    /// it brings the same changes again with its next push, and they change nothing.
    private func catchUp(on engine: CKSyncEngine) async throws {
        // Scan metadata zones (Library, Private) and fetch their queued records before scanning asset zones (Audio,
        // PrivateAssets), so a Recording tombstone is applied locally before its Audio deletion is processed.
        let metadataZones = fetchZones.filter { CloudZone($0)?.holdsLargeFiles != true }
        let assetZones = fetchZones.filter { CloudZone($0)?.holdsLargeFiles == true }
        for zoneID in metadataZones {
            try await catchUpZone(zoneID, on: engine)
        }
        if !assetZones.isEmpty {
            try await retryPendingRefetches(on: engine, quality: .userInitiated, throwOnFetchError: true)
            for zoneID in assetZones {
                try await catchUpZone(zoneID, on: engine)
            }
        }
    }

    private func catchUpZone(_ zoneID: CKRecordZone.ID, on engine: CKSyncEngine) async throws {
        let zone = zoneID.zoneName
        let generations = (state.confirmationGeneration, generation(of: zoneID))
        /// Sync wasn't paused, nor the zone lost or started afresh, while an answer was on its way.
        func isCurrent() -> Bool {
            !isPaused(zoneID) && !state.lostZones.contains(zone) && generations == (state.confirmationGeneration, generation(of: zoneID))
        }
        var token = state.catchUpTokens[zone].flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        var isMoreComing = true
        while isMoreComing, isCurrent() {
            do {
                let page = try await container.privateCloudDatabase.recordZoneChanges(inZoneWith: zoneID, since: token, desiredKeys: [])
                guard isCurrent() else { break }
                var missed = 0
                for (recordID, result) in page.modificationResultsByID {
                    guard await !isUpToDate(recordID, changeTag: try? result.get().record.recordChangeTag) else { continue }
                    state.pendingRefetches[Self.token(recordID)] = state.pendingRefetches[Self.token(recordID)] ?? 0
                    missed += 1
                }
                var removedIDs: Set<UUID> = []
                // One this device deleted itself, or never had, is old news.
                for deletion in page.deletions where hasCachedServerRecord(deletion.recordID) {
                    missed += 1
                    if let removedID = try await applyFetchedDeletion(of: deletion.recordID) { removedIDs.insert(removedID) }
                }
                // Saved together with what it is past.
                if isCurrent() {
                    state.catchUpTokens[zone] = try? NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
                }
                finishRecordChanges(on: engine, libraryChanged: !removedIDs.isEmpty, removedIDs: removedIDs)
                log.info("Sync Now read \(page.modificationResultsByID.count + page.deletions.count) change(s) in \(zone); \(missed) not here yet")
                (token, isMoreComing) = (page.changeToken, page.moreComing)
            } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
                // Once more from the start, where there is no token to expire.
                (token, state.catchUpTokens[zone]) = (nil, nil)
            } catch let error as CKError where Self.isZoneMissing(error) {
                noteZoneLoss(zoneID, error)
            }
        }
    }

    /// Whether this device has a record as iCloud has it now. A large file never changes, so one that is here is never
    /// downloaded again, whatever is known of its record.
    private func isUpToDate(_ recordID: CKRecord.ID, changeTag: String?) async -> Bool {
        guard CloudZone(recordID.zoneID)?.holdsLargeFiles == true else {
            return changeTag != nil && loadCachedServerRecord(recordID)?.recordChangeTag == changeTag
        }
        if hasCachedServerRecord(recordID) { return true }
        switch CloudKitSchema.RecordKind(recordID: recordID) {
        case .audio(let id): return (try? await repository.loadRecording(id: id))?.hasLocalAudio == true
        // Every attached file that is here and not known to be in iCloud is queued to go there.
        case .notes(.attachment(let id)): return noteUploads.attachments[id] != nil
        case .privateItem(let item): return replica.fileURL(of: item) != nil
        default: return true // Nothing this build knows.
        }
    }

    /// For dirty transcripts whose server record we know only by cached system fields (e.g. after an app
    /// upgrade), fetch the server's `model` so the quality guard can run before anything is uploaded.
    private func resolveUnknownServerTranscriptModels() async {
        let unknown = state.dirtyTranscriptKeys.compactMap(Self.transcript(fromKey:)).map(\.recordID).filter {
            state.serverTranscriptModels[$0.recordName] == nil && hasCachedServerRecord($0)
        }
        guard !unknown.isEmpty else { return }
        do {
            let (found, missing) = try await fetchRecords(Array(unknown.prefix(200)), keys: CloudKitSchema.transcriptGradeKeys)
            for (recordID, record) in found {
                // "" = known to have no ranked model.
                state.serverTranscriptModels[recordID.recordName] = CloudKitSchema.transcriptGrade(of: record) ?? ""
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
        guard let (found, missing) = try? await fetchRecords(recordIDs, keys: ["audioSHA256"]) else {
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
            guard found[recordID] != nil || missing.contains(recordID) else { continue } // Not answered: ask again later.
            if let sha = found[recordID]?["audioSHA256"] as? String, sha.lowercased() == local.manifest.audioSHA256 {
                confirmAudioUpload(id)
                continue
            }
            if found[recordID] == nil { removeCachedServerRecord(recordID) }
            state.pendingAudioVerifications.remove(id)
            if local.hasLocalAudio { state.pendingAudioUploads.insert(id) }
        }
        persistState()
        if let engine {
            enqueuePendingChanges(on: engine)
        }
    }

    private func ensureZonesQueued(on engine: CKSyncEngine) async throws {
        let missing = CloudZone.allCases.map(\.id).filter {
            !isPaused($0) && !state.createdZones.contains($0.zoneName) && !state.lostZones.contains($0.zoneName)
        }
        guard !missing.isEmpty else { return }
        engine.state.add(pendingDatabaseChanges: missing.map { .saveZone(CKRecordZone(zoneID: $0)) })
    }

    private func enqueuePendingChanges(on engine: CKSyncEngine) {
        guard !paused else { return }
        releaseFinishedMoves()
        var desired: [CKSyncEngine.PendingRecordZoneChange] = []
        /// The server has the Recording's latest version, so its children may follow.
        func isSettledOnServer(_ id: UUID) -> Bool {
            !state.dirtyRecordings.contains(id) && hasCachedServerRecord(CloudKitSchema.RecordKind.recording(id).recordID)
        }

        if !isQuotaBlocked {
            // 1. Dirty Recording metadata (create, title edit, trash, restore, tombstone)
            for id in state.dirtyRecordings {
                desired.append(.saveRecord(CloudKitSchema.RecordKind.recording(id).recordID))
            }

            // 2. Pending AudioFile uploads — ONLY once parent Recording is confirmed on server (cached system fields)
            for id in state.pendingAudioUploads where isSettledOnServer(id) {
                desired.append(.saveRecord(CloudKitSchema.RecordKind.audio(id).recordID))
            }

            // 3. Pending per-engine Transcript uploads — ONLY once parent Recording is confirmed and settled on server
            for transcript in state.dirtyTranscriptKeys.compactMap(Self.transcript(fromKey:)) where isSettledOnServer(transcript.recordingID) {
                desired.append(.saveRecord(transcript.recordID))
            }
            // 3a. Summaries, likewise only under a settled Recording.
            for summary in state.dirtySummaryKeys.compactMap(Self.summary(fromKey:)) where isSettledOnServer(summary.recordingID) {
                desired.append(.saveRecord(summary.recordID))
            }

            // 3b. Small per-entry dictation dictionary & profile records (Library zone only, never audio).
            desired += state.dirtyDictation.map { .saveRecord(CloudKitSchema.RecordKind.dictation($0).recordID) }
            // 3c. This Mac's pinned-project symbols (Library zone only, names only).
            if state.dirtyProjectSymbols, let symbols = state.localProjectSymbols {
                desired.append(.saveRecord(symbols.recordID))
            }
            // 3d. The shared cleanup settings (Library zone only).
            if state.dirtyCloudSettings, state.cloudSettings?.current != nil {
                desired.append(.saveRecord(DictationCloudSettings.recordID))
            }
            // 3e. Notes, their topics, and files attached to them.
            desired += noteChangesToSend().map { .saveRecord($0) }
            // 3f. The Private section.
            if !state.isPrivatePausedForUserPurge { desired += privateUploads.map { .saveRecord(CloudKitSchema.RecordKind.privateItem($0).recordID) } }
        }

        // 4. Stray deletes (self-cleaning tombstoned audio/transcripts + purge step 2 deletes)
        for recordID in state.pendingStrayDeletes.compactMap(Self.recordID(fromToken:)) {
            if let kind = CloudKitSchema.RecordKind(recordID: recordID),
               let recordingID = kind.recordingID,
               !state.confirmedServerTombstones.contains(recordingID) {
                // Waits (kept in `pendingStrayDeletes`) until the parent's tombstone is confirmed on the server.
                continue
            }
            if isPaused(recordID.zoneID) { continue }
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
        if paused {
            options.scope = .zoneIDs([])
        } else {
            switch context.options.scope {
            case .all:
                options.scope = .allExcluding(excludedFetchZones)
            case .allExcluding(let callerExcluded):
                var excluded = Set(callerExcluded)
                excluded.formUnion(excludedFetchZones)
                options.scope = .allExcluding(Array(excluded))
            case .zoneIDs(let requested):
                let allowed = Set(fetchZones)
                options.scope = .zoneIDs(requested.filter { allowed.contains($0) })
            @unknown default:
                options.scope = .allExcluding(excludedFetchZones)
            }
        }
        options.prioritizedZoneIDs = [CloudZone.library.id, CloudZone.privateItems.id]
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
                scheduleUploadResume(at: date)
            }
        }

        for change in ordered {
            // CloudKit refuses the whole of a batch that is too large. Few records share one with an audio file,
            // so they aren't held up by its upload.
            guard recordsToSave.count + recordIDsToDelete.count < (isAudioChange(change) ? 25 : 100) else { break }
            switch change {
            case .deleteRecord(let recordID):
                if let kind = CloudKitSchema.RecordKind(recordID: recordID) {
                    switch kind {
                    case .audio(let id), .transcript(let id, _), .summary(let id, _):
                        // Child records are only ever deleted under a server-confirmed tombstone, including
                        // deletes queued by older builds.
                        guard state.confirmedServerTombstones.contains(id) else {
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            continue
                        }
                    case .recording, .dictation, .notes, .privateItem:
                        break
                    }
                }
                if isPaused(recordID.zoneID) { continue }
                recordIDsToDelete.append(recordID)

            case .saveRecord(let recordID):
                let isAudio = isAudioChange(change)
                if isAudio, audioCountInBatch >= 1 { continue }
                do {
                    switch try await outgoingRecord(for: recordID, approvals: importApprovals, resume: &pacedResume) {
                    case .send(let record):
                        sentZoneGenerations[recordID] = generation(of: recordID.zoneID)
                        recordsToSave.append(record)
                        if isAudio { audioCountInBatch += 1 }
                    case .hold:
                        break
                    case .drop:
                        syncEngine.state.remove(pendingRecordZoneChanges: [change])
                    }
                } catch {
                    log.warning("Deferred CloudKit batch item \(recordID.recordName): \(error)")
                }

            @unknown default:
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

    private enum OutgoingRecord {
        case send(CKRecord)
        /// Stays queued for a later batch.
        case hold
        /// Nothing to save anymore: leaves the engine's queue.
        case drop
    }

    /// Builds the record to save for a queued change, from what this device holds now.
    private func outgoingRecord(
        for recordID: CKRecord.ID, approvals: ImportUploadApprovals, resume: inout ImportPacedResume
    ) async throws -> OutgoingRecord {
        if state.lostZones.contains(recordID.zoneID.zoneName) || isPaused(recordID.zoneID) { return .hold }
        if let hostID = DictationProjectSymbols.hostID(of: recordID) {
            if isQuotaBlocked { return .hold }
            // Only this Mac's own record is ever written from here.
            guard hostID == projectSymbolsHostID, let symbols = state.localProjectSymbols,
                  symbols.hostID == hostID else { return .drop }
            return .send(symbols.apply(to: loadCachedServerRecord(recordID)))
        }
        if recordID == DictationCloudSettings.recordID {
            if isQuotaBlocked { return .hold }
            guard let settings = state.cloudSettings?.current else { return .drop }
            return .send(settings.apply(to: loadCachedServerRecord(recordID)))
        }
        guard let kind = CloudKitSchema.RecordKind(recordID: recordID) else { return .drop }
        if isQuotaBlocked {
            // Hold uploads while iCloud is full; deletes in this batch still free space. Wake up when the
            // backoff ends so held uploads (paced imports included) don't wait for an unrelated trigger.
            resume.note(quotaBlockedUntil)
            return .hold
        }
        if case .dictation(let name) = kind {
            guard let entry = dictationLedger.entries[name] else {
                state.dirtyDictation.remove(name)
                return .drop
            }
            return .send(CloudKitSchema.apply(dictation: entry, to: loadCachedServerRecord(recordID)))
        }
        // An original that was moved into or out of the Private section stays in iCloud until its copy is there.
        if movesAway(of: kind).contains(where: { $0.step != .deletingInCloud }) { return .hold }
        switch kind {
        case .notes(let note):
            // Not over a copy that isn't merged here yet, nor over one from a newer build that can't be read.
            if isAwaitingServerCopy(recordID, kind: kind) { return .hold }
            return try outgoingNoteRecord(note).map { .send($0) } ?? .drop
        case .privateItem(let item):
            // A file waits for its note as well, which may have come to be without it.
            if isAwaitingServerCopy(recordID, kind: kind)
                || item.isAsset && isAwaitingServerCopy(CloudKitSchema.RecordKind.privateItem(item.owner).recordID, kind: kind) { return .hold }
            return try outgoingPrivateRecord(item).map { .send($0) } ?? .drop
        case .recording, .audio, .transcript, .summary, .dictation:
            break
        }
        guard let id = kind.recordingID else { return .drop }
        let parentID = CloudKitSchema.RecordKind.recording(id).recordID

        // Cheap manifest-only check first: an unapproved bulk import that never reached CloudKit sends
        // nothing yet, so don't load (and decode the transcripts of) every held import on every pass.
        if !state.pendingPurges.contains(id),
           let manifest = try? await repository.manifestState(id: id),
           manifest.isBulkImport, !manifest.isTombstoned,
           !approvals.isApproved(manifest.origin?.importBatchID),
           !hasCachedServerRecord(parentID) {
            return .hold
        }
        // Counted before the content is read: an edit saved while it loads is newer than what this batch carries.
        let recordingGeneration = recordingEditGeneration[id, default: 0]
        let transcriptGenerations = transcriptEditGeneration
        let summaryGenerations = summaryEditGeneration
        guard let local = try await repository.loadRecording(id: id) else {
            // Gone locally (never committed or removed): drop all sync intent so it isn't re-queued forever.
            pruneSyncState(forMissingRecording: id)
            return .drop
        }

        // Bulk imports — and imported transcripts donated to any recording — stay on this Mac until their
        // import batch is approved for upload; approved imported audio is paced (docs/IMPORT.md).
        if !state.pendingPurges.contains(id), let gateKind = Self.importGateKind(kind, local: local) {
            let now = Date()
            switch ImportUploadGate.decide(
                manifest: local.manifest, kind: gateKind, approvals: approvals,
                pacer: importUploadPacer,
                recordInCloud: hasCachedServerRecord(recordID),
                parentInCloud: hasCachedServerRecord(parentID),
                now: now
            ) {
            case .allow:
                if case .audio(let bytes) = gateKind, local.manifest.isBulkImport {
                    importUploadPacer.record(bytes: bytes, now: now)
                }
            case .holdUnapproved:
                return .hold
            case .holdPaced:
                resume.note(ImportUploadGate.pacedResumeDate(
                    kind: gateKind, approvals: approvals, pacer: importUploadPacer, now: now
                ))
                return .hold
            }
        }

        if !state.pendingPurges.contains(id), isAwaitingServerCopy(recordID, kind: kind) { return .hold }

        switch kind {
        case .recording:
            if state.autoExpiryPurges.contains(id),
               !isAutoExpiryStillValid(id, for: local.manifest) || !cachedServerTagMatchesAutoExpiry(id) {
                // Restored, or restored and trashed again, since auto-expiry was requested: never
                // tombstone it.
                cancelAutoExpiryPurge(id, reason: "recording is no longer the expired Trash item")
            }
            var manifest = local.manifest
            if state.pendingPurges.contains(id), !manifest.isTombstoned {
                manifest = manifest.strippedTombstone(deletedAt: Date())
            }
            guard manifest.isTombstoned || !state.confirmedServerTombstones.contains(id) else {
                // Deleted for good on the server; only our copy doesn't say so yet (its write failed). Never save it as
                // live over the tombstone (Invariant 4).
                return .hold
            }
            sentRecordingGeneration[id] = recordingGeneration
            return .send(CloudKitSchema.apply(manifest: manifest, to: loadCachedServerRecord(recordID)))

        case .audio:
            guard !state.confirmedServerTombstones.contains(id) else {
                // Confirmed deleted on the server; never upload a child over a tombstone even if local purge failed.
                return .hold
            }
            guard !local.manifest.isTombstoned, !state.pendingPurges.contains(id),
                  let audioURL = local.audioURL else {
                state.pendingAudioUploads.remove(id)
                return .drop
            }
            sentAudioConfirmationGeneration[id] = state.confirmationGeneration
            return .send(CloudKitSchema.makeAudioRecord(manifest: local.manifest, audioFileURL: audioURL))

        case .transcript(_, let engineKey):
            let compound = Self.transcriptKey(id, engineKey)
            guard !state.confirmedServerTombstones.contains(id) else {
                return .hold
            }
            guard state.dirtyTranscriptKeys.contains(compound) else {
                // Already settled (e.g. a fetched server copy won a conflict without local edits to merge).
                return .drop
            }
            guard !local.manifest.isTombstoned, !state.pendingPurges.contains(id),
                  let transcript = Self.transcript(engineKey, in: local) else {
                state.dirtyTranscriptKeys.remove(compound)
                return .drop
            }
            let serverModel = state.serverTranscriptModels[recordID.recordName]
            if serverModel == nil, hasCachedServerRecord(recordID),
               TranscriptModelQuality.rank(engine: engineKey, model: transcript.model) != nil {
                // The server's model is unknown (lookup pending or failed): don't risk overwriting a
                // stronger transcript. It stays queued until the next pass resolves the model.
                return .hold
            }
            if let serverModel, TranscriptModelQuality.isLower(transcript.grade, than: serverModel, engine: engineKey) {
                // Never replace a higher-quality transcript (e.g. the Mac's Large v3 Turbo) with a
                // lower-quality one (e.g. iPhone Compact), nor any full one with a live preview. The local copy stays on
                // this device.
                settleTranscript(id, engineKey)
                log.info("Kept higher-quality CloudKit Transcript \(id) (\(serverModel)) over local \(transcript.model ?? "unknown")")
                return .drop
            }
            sentTranscriptGeneration[compound] = transcriptGenerations[compound, default: 0]
            return .send(try CloudKitSchema.makeTranscriptRecord(
                transcript: transcript,
                assetStagingURL: outgoingTranscriptURL(for: id, engineKey: engineKey),
                existing: loadCachedServerRecord(recordID)
            ))

        case .summary(_, let preset):
            let key = Self.summaryKey(id, preset)
            guard !state.confirmedServerTombstones.contains(id) else {
                return .hold
            }
            if savingSummaryKeys.contains(key) { return .hold }
            guard state.dirtySummaryKeys.contains(key) else {
                return .drop
            }
            // Never for a deleted recording (Invariant 4). One in Trash still sends it, like its transcripts.
            guard !local.manifest.isTombstoned, !state.pendingPurges.contains(id), let summary = local.summaries[preset] else {
                state.dirtySummaryKeys.remove(key)
                return .drop
            }
            sentSummaryGeneration[key] = summaryGenerations[key, default: 0]
            return .send(try CloudKitSchema.makeSummaryRecord(summary: summary, existing: loadCachedServerRecord(recordID)))

        case .dictation, .notes, .privateItem:
            return .drop // Handled above.
        }
    }

    /// The server's copy of this record changed and isn't merged here yet: applying it failed, it was quarantined due to
    /// an unreadable/newer schema, or it is still to be fetched. Until it is merged, a save would replace it unseen.
    private func isAwaitingServerCopy(_ recordID: CKRecord.ID, kind: CloudKitSchema.RecordKind) -> Bool {
        let token = Self.token(recordID)
        if state.pendingRefetches[token, default: 0] > 0 || state.quarantinedRecords.contains(token) || state.awaitingUnlock.contains(token) {
            return true
        }
        switch kind {
        case .transcript(let id, let engineKey):
            return FileManager.default.fileExists(atPath: incomingTranscriptStagingURL(for: id, engineKey: engineKey).path)
        case .summary(let id, let preset):
            return FileManager.default.fileExists(atPath: incomingSummaryStagingURL(for: id, preset: preset).path)
        case .recording, .audio, .dictation, .notes, .privateItem:
            return false
        }
    }

    /// The server's copy is merged (or gone). An upload that waited for it (`isAwaitingServerCopy`) is already in the
    /// engine's queue, where nothing would send it, so another pass does.
    private func didApplyServerCopy(of recordID: CKRecord.ID) {
        state.quarantinedRecords.remove(Self.token(recordID))
        guard state.pendingRefetches.removeValue(forKey: Self.token(recordID)) ?? 0 > 0 else { return }
        if activeSyncTask != nil { needsAnotherSyncPass = true } else { scheduleUploadResume(at: Date()) }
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
            var reset: Set<CloudZone> = []
            for deletion in result.deletions {
                guard let zone = CloudZone(deletion.zoneID) else { continue }
                if deletion.reason == .purged || deletion.reason == .encryptedDataReset {
                    pauseAfterUserDeletion(of: deletion.zoneID, reason: "\(deletion.reason)")
                } else {
                    state.createdZones.remove(zone.rawValue)
                    state.lostZones.remove(zone.rawValue)
                    reset.insert(zone)
                    log.warning("CloudKit zone \(zone.rawValue) reset (\(deletion.reason)); clearing caches and re-seeding")
                }
            }
            if !reset.isEmpty && !paused {
                // Each half answers for its own zones only: nothing about the open library is in doubt because the
                // Private section's zones are gone.
                for zone in reset where zone.isPrivate { forgetZone(zone) }
                let didResetLibrary = reset.contains { !$0.isPrivate }
                if didResetLibrary {
                    state.engineState = nil
                    for zone in CloudZone.allCases where !zone.isPrivate { forgetZone(zone) }
                    invalidateAudioConfirmations()
                    state.pendingAudioVerifications.removeAll()
                    state.confirmedServerTombstones.removeAll()
                    state.serverTranscriptModels.removeAll()
                }
                await reconcileUnsyncedLocalData(includeTombstones: didResetLibrary)
                try? await ensureZonesQueued(on: syncEngine)
                enqueuePendingChanges(on: syncEngine)
            }
            persistState()
            publishPrivateChanges()

        case .sentDatabaseChanges(let result):
            for zone in result.savedZones {
                state.createdZones.insert(zone.zoneID.zoneName)
                state.lostZones.remove(zone.zoneID.zoneName)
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
                    didApplyServerCopy(of: recordID)
                    changed = changed || isLibraryRecord(recordID)
                } catch {
                    handleAcceptFailure(error, recordID: recordID)
                }
            }
            for deletion in result.deletions {
                do {
                    guard let removedID = try await applyFetchedDeletion(of: deletion.recordID) else { continue }
                    removedIDs.insert(removedID)
                    changed = true
                } catch {
                    log.warning("Couldn't apply server deletion of \(deletion.recordID.recordName): \(error)")
                }
            }
            finishRecordChanges(on: syncEngine, libraryChanged: changed, removedIDs: removedIDs)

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
                resumeAccount(user.recordName)
            } else {
                pauseForOtherAccount()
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
        case .switchAccounts(_, let user) where user.recordName == state.accountRecordName:
            resumeAccount(user.recordName)
        case .switchAccounts:
            pauseForOtherAccount()
            syncEngine.state.remove(pendingRecordZoneChanges: syncEngine.state.pendingRecordZoneChanges)
            syncEngine.state.remove(pendingDatabaseChanges: syncEngine.state.pendingDatabaseChanges)
            log.warning("CloudKit account switched; sync paused and local data preserved")
        @unknown default:
            break
        }
    }

    private func resumeAccount(_ userID: String) {
        acceptAccount(userID)
        if paused {
            onStatusChanged(pausedStatus())
            log.info("CloudKit signed in with matching account; still paused after iCloud data purge")
        } else {
            onStatusChanged(.idle)
            log.info("CloudKit signed in with matching account; sync active")
        }
    }

    private func handleSentRecordZoneChanges(
        _ result: CKSyncEngine.Event.SentRecordZoneChanges,
        syncEngine: CKSyncEngine
    ) async {
        var libraryUpdated = false

        for saved in result.savedRecords {
            // Saved to a zone that has been deleted since: it is still to be sent to the one there is now.
            guard sentZoneGenerations.removeValue(forKey: saved.recordID) == generation(of: saved.recordID.zoneID) else {
                log.warning("Ignored CloudKit's answer about \(saved.recordID.recordName): its zone was started afresh since")
                continue
            }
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
            if let settings = DictationCloudSettings(record: saved) {
                // Edited again while this save was on its way: the newer edit still has to go.
                if state.cloudSettings?.acknowledgesCurrentEdit(settings) == true { state.dirtyCloudSettings = false }
                log.info("CloudKit saved the shared cleanup settings")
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
                } else if sentRecordingGeneration[id] == recordingEditGeneration[id, default: 0] {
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
                let sentGeneration = sentAudioConfirmationGeneration.removeValue(forKey: id)
                if sentGeneration == state.confirmationGeneration,
                   !state.lostZones.contains(CloudKitSchema.audioZoneID.zoneName) {
                    state.pendingAudioUploads.remove(id)
                    confirmAudioUpload(id)
                    log.info("CloudKit confirmed AudioFile \(id)")
                } else {
                    // An Audio zone loss/invalidation happened while this upload was in flight: keep pending so it is
                    // re-uploaded/re-verified under the current generation before cache eviction can touch it.
                    state.pendingAudioUploads.insert(id)
                    log.warning("Ignored stale AudioFile \(id) confirmation from prior zone generation")
                }

            case .transcript(let id, let engineKey):
                let compound = Self.transcriptKey(id, engineKey)
                if sentTranscriptGeneration[compound] == transcriptEditGeneration[compound, default: 0] {
                    settleTranscript(id, engineKey)
                }
                if let grade = CloudKitSchema.transcriptGrade(of: saved) {
                    state.serverTranscriptModels[saved.recordID.recordName] = grade
                }
                state.knownTranscriptNames[id, default: []].insert(saved.recordID.recordName)
                log.info("CloudKit saved Transcript \(id) (\(engineKey))")

            case .summary(let id, let preset):
                let key = Self.summaryKey(id, preset)
                if sentSummaryGeneration[key] == summaryEditGeneration[key, default: 0] {
                    state.dirtySummaryKeys.remove(key)
                }
                state.knownTranscriptNames[id, default: []].insert(saved.recordID.recordName)
                log.info("CloudKit saved Summary \(id) (\(preset.rawValue))")

            case .dictation(let name):
                // Edited again while this save was on its way: the newer version still has to go.
                let savedAt = (saved["modifiedAt"] as? Date).map(AfterwordJSONCoding.millisecondRounded)
                if dictationLedger.entries[name]?.modifiedAt == savedAt { state.dirtyDictation.remove(name) }

            case .notes(let kind):
                // iCloud has what is here. A copy still on its way from before must not come over it.
                state.pendingRefetches.removeValue(forKey: Self.token(saved.recordID))
                didSaveNoteRecord(saved, kind)

            case .privateItem(let item):
                state.pendingRefetches.removeValue(forKey: Self.token(saved.recordID))
                didSavePrivateRecord(saved, item)
            }
        }

        for deletedID in result.deletedRecordIDs {
            removeCachedServerRecord(deletedID)
            state.pendingStrayDeletes.remove(Self.token(deletedID))
            state.serverTranscriptModels.removeValue(forKey: deletedID.recordName)
            switch CloudKitSchema.RecordKind(recordID: deletedID) {
            case .transcript(let id, _), .summary(let id, _):
                state.knownTranscriptNames[id]?.remove(deletedID.recordName)
            default:
                break
            }
            log.info("CloudKit deleted \(deletedID.recordName)")
        }

        var removedIDs: Set<UUID> = []
        for failure in result.failedRecordSaves {
            if let removedID = await handleFailedSave(failure) {
                removedIDs.insert(removedID)
            }
            libraryUpdated = libraryUpdated || isLibraryRecord(failure.record.recordID)
        }

        for (recordID, error) in result.failedRecordDeletes {
            if Self.isZoneMissing(error) { noteZoneLoss(recordID.zoneID, error) }
            if error.code == .unknownItem || Self.isZoneMissing(error) {
                // Already deleted on server (or its whole zone is gone) — treat as complete.
                state.pendingStrayDeletes.remove(Self.token(recordID))
                removeCachedServerRecord(recordID)
            } else {
                log.warning("CloudKit delete failed for \(recordID.recordName): \(error.code)")
            }
        }

        finishRecordChanges(on: syncEngine, libraryChanged: libraryUpdated, removedIDs: removedIDs)
    }

    /// Returns the recording ID when a merge with the server moved a live recording to Trash or tombstoned it.
    private func handleFailedSave(_ failure: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave) async -> UUID? {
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

        if recordID == DictationCloudSettings.recordID {
            switch code {
            case .serverRecordChanged:
                // Another device got there first: the later edit wins, ours again on the fresh change tag if it's that.
                if let serverRecord = failure.error.serverRecord {
                    queueServerRecordCache(serverRecord)
                    mergeCloudSettings(serverRecord)
                }
                return nil
            case .unknownItem:
                removeCachedServerRecord(recordID)
                state.dirtyCloudSettings = true
                return nil
            default:
                break
            }
        }

        switch code {
        case .serverRecordChanged:
            guard let serverRecord = failure.error.serverRecord,
                  let kind = CloudKitSchema.RecordKind(recordID: recordID) else { return nil }

            // The server's change tag lets the next save replace what the server holds, so it is cached only once that is
            // merged here.
            switch kind {
            case .recording(let id):
                guard (try? await repository.loadRecording(id: id)) != nil else { return nil }
                let isDeleteNow = state.pendingPurges.contains(id) && !state.autoExpiryPurges.contains(id)
                let serverManifest: RecordingManifest
                do {
                    serverManifest = try CloudKitSchema.decodeManifest(from: serverRecord)
                } catch {
                    if isDeleteNow {
                        // Whatever it says, the user is deleting it.
                        queueServerRecordCache(serverRecord)
                        markRecordingDirty(id)
                    } else {
                        // Written by a newer build. The edit here stays, and the next launch tries both again.
                        handleAcceptFailure(error, recordID: recordID)
                        state.dirtyRecordings.remove(id)
                    }
                    return nil
                }
                if serverManifest.isTombstoned {
                    state.confirmedServerTombstones.insert(id)
                }

                // If this recording is awaiting permanent purge, never silently drop it from dirtyRecordings!
                if state.pendingPurges.contains(id) {
                    if serverManifest.isTombstoned {
                        state.dirtyRecordings.remove(id)
                        if await enqueuePurgeStepTwoAndPurgeLocally(recordingID: id) { queueServerRecordCache(serverRecord) }
                        return nil
                    }
                    if isDeleteNow || isAutoExpiryStillValid(id, for: serverManifest) {
                        // Explicit user Delete Now (or the same expired Trash item): retry the tombstone on the fresh tag.
                        queueServerRecordCache(serverRecord)
                        markRecordingDirty(id)
                        return nil
                    }
                    // Restored (or restored and re-trashed) on another device since auto-expiry was requested:
                    // honor the server's state and cancel the purge instead of retrying on its fresh tag.
                    cancelAutoExpiryPurge(id, reason: "the server copy was restored or trashed again")
                }

                let merged: RecordingManifest, becameRemoved: Bool
                do {
                    (merged, becameRemoved) = try await repository.mergeRemoteManifest(serverManifest)
                } catch {
                    // Couldn't apply locally (disk). Still dirty, and held until the next pass has fetched and merged it.
                    handleAcceptFailure(error, recordID: recordID)
                    return nil
                }
                queueServerRecordCache(serverRecord)
                if merged.isTombstoned {
                    state.pendingAudioUploads.remove(id)
                    state.confirmedAudioUploads.remove(id)
                    if serverManifest.isTombstoned {
                        state.dirtyRecordings.remove(id)
                    } else {
                        markRecordingDirty(id)
                    }
                } else {
                    if merged.isSameContent(as: serverManifest) {
                        state.dirtyRecordings.remove(id)
                    } else {
                        markRecordingDirty(id)
                    }
                }
                return becameRemoved ? id : nil

            case .audio(let id):
                let sentGeneration = sentAudioConfirmationGeneration.removeValue(forKey: id)
                guard sentGeneration == state.confirmationGeneration,
                      !state.lostZones.contains(CloudKitSchema.audioZoneID.zoneName) else {
                    state.pendingAudioUploads.insert(id)
                    log.warning("Ignored stale AudioFile \(id) conflict confirmation from prior zone generation")
                    return nil
                }
                queueServerRecordCache(serverRecord)
                if serverRecord["audioSHA256"] as? String == failure.record["audioSHA256"] as? String {
                    state.pendingAudioUploads.remove(id)
                    confirmAudioUpload(id)
                }

            case .notes(.attachment(let id)):
                // The same file is there already: what an ID names never changes.
                queueServerRecordCache(serverRecord)
                didSaveNoteRecord(serverRecord, .attachment(id))

            case .privateItem(let item) where item.isAsset:
                queueServerRecordCache(serverRecord)
                didSavePrivateRecord(serverRecord, item)

            case .transcript, .notes, .privateItem:
                // Another device's speaker names and fix-ups, or its note, are in the file, which the error doesn't carry. Ours is held
                // (`isAwaitingServerCopy`) until the next pass has fetched that file and merged it (`applyFetchedRecord`).
                state.pendingRefetches[Self.token(recordID)] = max(1, state.pendingRefetches[Self.token(recordID), default: 0])
                scheduleUploadResume(at: Date())

            case .summary(let id, let preset):
                // Keep whichever is newer locally, then send it again on the server's fresh change tag if it's ours.
                do {
                    let (_, needsUpload) = try await repository.mergeRemoteSummary(CloudKitSchema.decodeSummary(from: serverRecord))
                    queueServerRecordCache(serverRecord)
                    if needsUpload {
                        markSummaryDirty(id, preset)
                    } else {
                        state.dirtySummaryKeys.remove(Self.summaryKey(id, preset))
                    }
                } catch is CloudKitSchema.SchemaError, is DecodingError, is RecordingRepositoryError {
                    // Unreadable server copy, or the recording is gone or deleted here: nothing to send.
                    queueServerRecordCache(serverRecord)
                    state.dirtySummaryKeys.remove(Self.summaryKey(id, preset))
                } catch {
                    handleAcceptFailure(error, recordID: recordID)
                }

            case .dictation:
                queueServerRecordCache(serverRecord)
                if let remote = try? CloudKitSchema.decodeDictation(from: serverRecord) { mergeDictation(remote) }
            }

        case .unknownItem:
            // Never blindly strip system fields for child records! Check parent state first.
            removeCachedServerRecord(recordID)
            if let kind = CloudKitSchema.RecordKind(recordID: recordID) {
                switch kind {
                case .recording(let id):
                    markRecordingDirty(id)
                case .audio(let id), .transcript(let id, _), .summary(let id, _):
                    if let local = try? await repository.loadRecording(id: id), local.manifest.isTombstoned {
                        state.pendingAudioUploads.remove(id)
                        dropDirtyChildren(for: id)
                    } else {
                        // Ensure parent Recording exists before retrying child.
                        markRecordingDirty(id)
                    }
                case .dictation(let name):
                    state.dirtyDictation.insert(name)
                case .notes, .privateItem:
                    break // Still queued; it goes up as a new record.
                }
            }

        case .zoneNotFound, .userDeletedZone:
            noteZoneLoss(recordID.zoneID, failure.error)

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
        if record.recordID == DictationCloudSettings.recordID {
            mergeCloudSettings(record)
            queueServerRecordCache(record)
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

    /// Applies that a record is gone from iCloud. Returns the ID of a Recording, which is then deleted here too.
    /// Throws if a local Recording tombstone fails to write, keeping the cached server record intact so catch-up
    /// will not advance past an unapplied server deletion.
    private func applyFetchedDeletion(of recordID: CKRecord.ID) async throws -> UUID? {
        switch CloudKitSchema.RecordKind(recordID: recordID) {
        case .recording(let id):
            log.warning("Unexpected server deletion of Recording \(id); tombstoning locally and re-uploading tombstone")
            var tombstonedLocally = false
            do {
                _ = try await repository.purgeToTombstone(id: id)
                tombstonedLocally = true
            } catch RecordingRepositoryError.recordingNotFound {
                // Already absent locally; nothing to tombstone on disk.
            }
            removeCachedServerRecord(recordID)
            if tombstonedLocally {
                // Re-create the server tombstone so late writers (stale devices, Watch retries via a
                // reinstalled iPhone) cannot resurrect this UUID (Invariant #4).
                markRecordingDirty(id)
                state.pendingAudioUploads.remove(id)
                state.confirmedAudioUploads.remove(id)
                dropDirtyChildren(for: id)
            }
            cleanupIncomingStaging(for: id)
            return id
        case .audio(let id):
            removeCachedServerRecord(recordID)
            // The cloud copy is gone: never evict local audio on the assumption it can be re-downloaded,
            // and re-upload it only if this device still holds a live recording with no pending Recording refetch
            // (which could itself carry a tombstone).
            state.confirmedAudioUploads.remove(id)
            state.pendingAudioVerifications.remove(id)
            let recordingToken = Self.token(CloudKitSchema.RecordKind.recording(id).recordID)
            if state.pendingRefetches[recordingToken] == nil,
               let local = try? await repository.loadRecording(id: id),
               !local.manifest.isTombstoned, !state.pendingPurges.contains(id), local.hasLocalAudio {
                state.pendingAudioUploads.insert(id)
            }
        case .transcript:
            removeCachedServerRecord(recordID)
            state.serverTranscriptModels.removeValue(forKey: recordID.recordName)
        case .summary, .dictation:
            removeCachedServerRecord(recordID)
        case .notes(let kind):
            removeCachedServerRecord(recordID)
            didFindNoteRecordDeleted(kind)
        case .privateItem(let item):
            removeCachedServerRecord(recordID)
            didFindPrivateRecordDeleted(item)
        case nil:
            removeCachedServerRecord(recordID)
            if let hostID = DictationProjectSymbols.hostID(of: recordID) {
                if hostID == projectSymbolsHostID {
                    // Deleted elsewhere (iCloud data management): put it back while this Mac has symbols.
                    if state.localProjectSymbols != nil { state.dirtyProjectSymbols = true }
                } else {
                    onProjectSymbolsChanged?(.removed(hostID: hostID))
                }
            } else if recordID == DictationCloudSettings.recordID, state.cloudSettings?.current != nil {
                // Deleted elsewhere (iCloud data management): put it back.
                state.dirtyCloudSettings = true
            }
        }
        return nil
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
                if !merged.isSameContent(as: serverManifest) {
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
                    selfClean(record.recordID, ofTombstoned: id)
                    return nil
                }
                // Cheap skip on changeTokenExpired re-delivery if matching audio is already stored.
                if local.hasLocalAudio,
                   let remoteSHA = record["audioSHA256"] as? String,
                   remoteSHA.lowercased() == local.manifest.audioSHA256 {
                    return nil
                }
            }

            try stageFile(of: record, at: incomingAudioStagingURL(for: id))
            await applyStagedChildrenIfReady(recordingID: id)
            return nil

        case .transcript(let id, let engineKey):
            state.knownTranscriptNames[id, default: []].insert(record.recordID.recordName)
            if let grade = CloudKitSchema.transcriptGrade(of: record) {
                state.serverTranscriptModels[record.recordID.recordName] = grade
            }

            if let local = try await repository.loadRecording(id: id), local.manifest.isTombstoned {
                selfClean(record.recordID, ofTombstoned: id)
                return nil
            }

            let staged = incomingTranscriptStagingURL(for: id, engineKey: engineKey)
            try stageFile(of: record, at: staged)
            do {
                // Validate decodability before `acceptFetchedRecord` caches the fresh change tag or clears the
                // conflict refetch hold; an unreadable/newer-schema transcript must quarantine instead of letting a
                // dirty local transcript overwrite it unmerged.
                _ = try CloudKitSchema.decodeTranscript(from: staged, expectedRecordingID: id)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                throw error
            }
            await applyStagedChildrenIfReady(recordingID: id)
            return nil

        case .summary(let id, let preset):
            state.knownTranscriptNames[id, default: []].insert(record.recordID.recordName)
            if let local = try await repository.loadRecording(id: id), local.manifest.isTombstoned {
                selfClean(record.recordID, ofTombstoned: id)
                return nil
            }
            // Staged like a transcript: it may arrive before its Recording.
            let summary = try CloudKitSchema.decodeSummary(from: record)
            let staged = incomingSummaryStagingURL(for: id, preset: preset)
            try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AfterwordJSONCoding.makeEncoder().encode(summary).write(to: staged, options: .atomic)
            await applyStagedChildrenIfReady(recordingID: id)
            return nil

        case .dictation:
            mergeDictation(try CloudKitSchema.decodeDictation(from: record))
            return nil

        case .notes(let kind):
            try applyFetchedNoteRecord(record, kind)
            return nil

        case .privateItem(let item):
            try await applyFetchedPrivateRecord(record, item)
            return nil
        }
    }

    /// Merges a fetched entry; it is uploaded again only if this device's version won.
    private func mergeDictation(_ remote: SyncedDictationEntry) {
        if dictationLedger.merge(remote) { hasUnpublishedDictationMerges = true }
        if dictationLedger.entries[remote.id] == remote {
            state.dirtyDictation.remove(remote.id)
        } else {
            state.dirtyDictation.insert(remote.id)
        }
    }

    /// Merges the shared cleanup settings another device saved; they go up again only if this device's edit is later.
    private func mergeCloudSettings(_ record: CKRecord) {
        guard let remote = DictationCloudSettings(record: record) else { return }
        var ledger = state.cloudSettings ?? DictationCloudSettingsLedger()
        let before = ledger.current
        state.dirtyCloudSettings = !ledger.merge(remote)
        state.cloudSettings = ledger
        if ledger.current != before { onCloudSettingsChanged?() }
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
                    // Quality comparison, per-speaker name merge, and write happen in one repository actor turn,
                    // so a local re-transcription or speaker reset saved concurrently can't be clobbered.
                    let key = Self.transcriptKey(recordingID, incoming.engine)
                    let generation = transcriptEditGeneration[key]
                    let (storedTranscript, needsUpload) = try await repository.mergeRemoteTranscript(incoming)
                    if needsUpload {
                        markTranscriptDirty(recordingID, incoming.engine)
                    } else if transcriptEditGeneration[key] == generation {
                        // What's stored is now the server's copy (after a conflict, ours was still waiting to go).
                        settleTranscript(recordingID, incoming.engine)
                    }
                    try? fm.removeItem(at: file)
                    log.info("Applied CloudKit Transcript \(recordingID) (\(storedTranscript.engine))\(needsUpload ? "; local copy kept and queued for upload" : "")")
                } catch is CloudKitSchema.SchemaError, is DecodingError {
                    let engineKey = file.deletingPathExtension().lastPathComponent
                    let token = Self.token(CloudKitSchema.RecordKind.transcript(recordingID: recordingID, engineKey: engineKey).recordID)
                    state.quarantinedRecords.insert(token)
                    log.error("Quarantined malformed incoming Transcript \(file.lastPathComponent)")
                    try? fm.removeItem(at: file)
                } catch {
                    log.warning("Retaining staged Transcript \(file.lastPathComponent) after transient error: \(error)")
                }
            }
        }

        // Staged Summaries, like Transcripts (a recording in Trash keeps them; a deleted one never gets them).
        if let files = try? fm.contentsOfDirectory(at: incomingSummariesDir(for: recordingID), includingPropertiesForKeys: nil) {
            for file in files {
                do {
                    let incoming = try AfterwordJSONCoding.makeDecoder().decode(RecordingSummary.self, from: Data(contentsOf: file))
                    guard incoming.recordingId == recordingID else { throw CloudKitSchema.SchemaError.invalidRecord(file.lastPathComponent) }
                    let (_, needsUpload) = try await repository.mergeRemoteSummary(incoming)
                    if needsUpload {
                        markSummaryDirty(recordingID, incoming.preset)
                    }
                    try? fm.removeItem(at: file)
                    log.info("Applied CloudKit Summary \(recordingID) (\(incoming.preset.rawValue))\(needsUpload ? "; local copy kept and queued for upload" : "")")
                } catch is CloudKitSchema.SchemaError, is DecodingError, is RecordingRepositoryError {
                    log.error("Dropped incoming Summary \(file.lastPathComponent) that can't be applied")
                    try? fm.removeItem(at: file)
                } catch {
                    log.warning("Retaining staged Summary \(file.lastPathComponent) after transient error: \(error)")
                }
            }
        }
    }

    /// Deletions the server has confirmed whose local half failed (a full disk, a file that couldn't be removed). Nothing
    /// else comes back to them: once the server has the tombstone there is nothing left to upload.
    private func retryConfirmedPurges() async {
        let unfinished = state.pendingPurges.intersection(state.confirmedServerTombstones)
        guard !unfinished.isEmpty else { return }
        var didPurge = false
        for id in unfinished where await enqueuePurgeStepTwoAndPurgeLocally(recordingID: id) {
            state.dirtyRecordings.remove(id)
            didPurge = true
        }
        persistState()
        if let engine { enqueuePendingChanges(on: engine) }
        if didPurge { onLibraryChanged() }
    }

    /// Returns whether the local half is done too; until it is, the recording stays in `pendingPurges`.
    @discardableResult
    private func enqueuePurgeStepTwoAndPurgeLocally(recordingID: UUID) async -> Bool {
        // Step 2: Delete AudioFile and all known Transcript and Summary records on server
        enqueueStrayDeletes(forTombstoned: recordingID)
        // Also check local transcript keys in case any weren't tracked yet
        if let local = try? await repository.loadRecording(id: recordingID) {
            for engineKey in local.transcriptsByEngine.keys {
                enqueueStrayDelete(CloudKitSchema.RecordKind.transcript(recordingID: recordingID, engineKey: engineKey).recordID)
            }
            for preset in local.summaries.keys {
                enqueueStrayDelete(CloudKitSchema.RecordKind.summary(recordingID: recordingID, preset: preset).recordID)
            }
        }

        // Step 3: Purge locally to stripped tombstone; only clear pendingPurges if local purge succeeds.
        do {
            _ = try await repository.purgeToTombstone(id: recordingID)
            log.info("Completed Mac purge step 1->2->3 for \(recordingID)")
        } catch RecordingRepositoryError.recordingNotFound {
            // Nothing left to purge here.
        } catch {
            log.error("Local purge failed for \(recordingID); keeping pendingPurges for retry: \(error)")
            return false
        }
        cleanupIncomingStaging(for: recordingID)
        forgetPurge(recordingID)
        state.pendingAudioUploads.remove(recordingID)
        return true
    }

    private func forgetPurge(_ id: UUID) {
        state.pendingPurges.remove(id)
        state.autoExpiryPurges.remove(id)
        state.autoExpiryTrashRevisions.removeValue(forKey: id)
    }

    /// Deletes a child fetched for a tombstoned recording, but only once the server's parent tombstone is confirmed;
    /// until then makes sure our tombstone is uploaded (the delete follows its acknowledgment).
    private func selfClean(_ recordID: CKRecord.ID, ofTombstoned id: UUID) {
        if state.confirmedServerTombstones.contains(id) {
            enqueueStrayDelete(recordID)
        } else {
            markRecordingDirty(id)
        }
    }

    func enqueueStrayDelete(_ recordID: CKRecord.ID) {
        state.pendingStrayDeletes.insert(Self.token(recordID))
    }

    private func enqueueStrayDeletes(forTombstoned recordingID: UUID) {
        enqueueStrayDelete(CloudKitSchema.RecordKind.audio(recordingID).recordID)
        for name in state.knownTranscriptNames[recordingID] ?? [] {
            enqueueStrayDelete(CKRecord.ID(recordName: name, zoneID: CloudKitSchema.libraryZoneID))
        }
        // Every preset's name, known here or not: an older build on this device skipped `sum-` records it fetched,
        // and the server keeps a tombstone forever, so `.deleteSelf` never removes them. A missing one is fine.
        for preset in SummaryPreset.allCases {
            enqueueStrayDelete(CloudKitSchema.RecordKind.summary(recordingID: recordingID, preset: preset).recordID)
        }
    }

    // MARK: - Dirty-state bookkeeping

    private func markRecordingDirty(_ id: UUID) {
        state.dirtyRecordings.insert(id)
        recordingEditGeneration[id, default: 0] += 1
    }

    private func markTranscriptDirty(_ recordingID: UUID, _ engine: String) {
        let key = Self.transcriptKey(recordingID, engine)
        state.dirtyTranscriptKeys.insert(key)
        transcriptEditGeneration[key, default: 0] += 1
        let name = CloudKitSchema.RecordKind.transcript(recordingID: recordingID, engineKey: engine).recordID.recordName
        state.knownTranscriptNames[recordingID, default: []].insert(name)
    }

    /// How the saved state names a transcript: "<recording>|<engine>".
    private static func transcriptKey(_ recordingID: UUID, _ engine: String) -> String {
        "\(recordingID.uuidString.lowercased())|\(RecordingStoreLayout.sanitizeEngineKey(engine))"
    }

    private static func transcript(fromKey key: String) -> (recordingID: UUID, recordID: CKRecord.ID)? {
        let parts = key.split(separator: "|", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])) else { return nil }
        return (id, CloudKitSchema.RecordKind.transcript(recordingID: id, engineKey: String(parts[1])).recordID)
    }

    private func markSummaryDirty(_ recordingID: UUID, _ preset: SummaryPreset) {
        let key = Self.summaryKey(recordingID, preset)
        state.dirtySummaryKeys.insert(key)
        summaryEditGeneration[key, default: 0] += 1
        let name = CloudKitSchema.RecordKind.summary(recordingID: recordingID, preset: preset).recordID.recordName
        state.knownTranscriptNames[recordingID, default: []].insert(name)
    }

    /// How the saved state names a summary: "<recording>|<preset>".
    private static func summaryKey(_ recordingID: UUID, _ preset: SummaryPreset) -> String {
        "\(recordingID.uuidString.lowercased())|\(preset.rawValue)"
    }

    private static func summary(fromKey key: String) -> (recordingID: UUID, recordID: CKRecord.ID)? {
        let parts = key.split(separator: "|", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
              let preset = SummaryPreset(rawValue: String(parts[1])) else { return nil }
        return (id, CloudKitSchema.RecordKind.summary(recordingID: id, preset: preset).recordID)
    }

    /// How the saved state names a server record: "<zone>|<record name>".
    private static func token(_ recordID: CKRecord.ID) -> String {
        "\(recordID.zoneID.zoneName)|\(recordID.recordName)"
    }

    private static func recordID(fromToken token: String) -> CKRecord.ID? {
        let parts = token.split(separator: "|", maxSplits: 1).map(String.init)
        return parts.count == 2 ? CKRecord.ID(recordName: parts[1], zoneID: CKRecordZone.ID(zoneName: parts[0])) : nil
    }

    /// Forgets every unsent transcript and summary of a recording, with the transcript copies staged for upload.
    private func dropDirtyChildren(for recordingID: UUID) {
        let prefix = "\(recordingID.uuidString.lowercased())|"
        state.dirtyTranscriptKeys = state.dirtyTranscriptKeys.filter { !$0.hasPrefix(prefix) }
        state.dirtySummaryKeys = state.dirtySummaryKeys.filter { !$0.hasPrefix(prefix) }
        let staged = "upload-\(recordingID.uuidString.lowercased())-"
        for file in (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? [] where file.hasPrefix(staged) {
            try? FileManager.default.removeItem(at: stagingDir.appendingPathComponent(file))
        }
    }

    /// A recording that no longer exists locally can't be uploaded; forget every pending intent for it.
    private func pruneSyncState(forMissingRecording id: UUID) {
        state.dirtyRecordings.remove(id)
        state.pendingAudioUploads.remove(id)
        forgetPurge(id)
        state.pendingAudioVerifications.remove(id)
        dropDirtyChildren(for: id)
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
        let until = Date().addingTimeInterval(Self.quotaBackoffInterval)
        quotaBlockedUntil = until
        scheduleUploadResume(at: until)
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
            let remainingSummaries = (try? fm.contentsOfDirectory(atPath: incomingSummariesDir(for: id).path)) ?? []
            if !remainingAudio && remainingTranscripts.isEmpty && remainingSummaries.isEmpty {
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
            return .transcript(transcript(engineKey, in: local)?.provenance)
        case .summary, .dictation, .notes, .privateItem:
            return nil
        }
    }

    private static func transcript(_ engineKey: String, in local: StoredRecording) -> Transcript? {
        local.transcriptsByEngine.values.first { RecordingStoreLayout.sanitizeEngineKey($0.engine) == engineKey }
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

    func hasCachedServerRecord(_ kind: CloudKitSchema.RecordKind) -> Bool { hasCachedServerRecord(kind.recordID) }

    private static let cachedContentKey = "AfterwordManifest"

    /// The manifest of a Recording or note, or the topic, that a record holds.
    private static func cachedContent(of record: CKRecord) throws -> Data? {
        let encoder = AfterwordJSONCoding.makeEncoder()
        switch CloudKitSchema.RecordKind(recordID: record.recordID) {
        case .recording: return try encoder.encode(CloudKitSchema.decodeManifest(from: record))
        case .notes(.note): return try encoder.encode(CloudKitSchema.decodeNoteManifest(from: record))
        case .notes(.topic): return try encoder.encode(CloudKitSchema.decodeTopic(from: record))
        case .privateItem(let item) where !item.isAsset: return try encoder.encode(CloudKitSchema.exchangedPrivateItem(from: record, item))
        default: return nil
        }
    }

    /// `cachedContent` goes in the same file as the change tag, so that `reconcileUnsyncedLocalData` can tell what has
    /// changed here since. Older builds ignore it.
    private func cacheServerRecord(_ record: CKRecord) {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        if let content = try? Self.cachedContent(of: record) {
            archiver.encode(content as NSData, forKey: Self.cachedContentKey)
        }
        archiver.finishEncoding()
        try? archiver.encodedData.write(to: serverRecordURL(for: record.recordID), options: .atomic)
    }

    func loadCachedServerRecord(_ recordID: CKRecord.ID) -> CKRecord? {
        guard let data = try? Data(contentsOf: serverRecordURL(for: recordID)),
              let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else {
            return nil
        }
        unarchiver.requiresSecureCoding = true
        let record = CKRecord(coder: unarchiver)
        unarchiver.finishDecoding()
        return record
    }

    /// The manifest the server held when its record was cached; nil when an older build cached it.
    private func cachedServerManifest(_ id: UUID) -> RecordingManifest? {
        cachedServerContent(RecordingManifest.self, of: .recording(id))
    }

    /// What the server's record of this said when it was cached.
    func cachedServerContent<T: Decodable>(_ type: T.Type, of kind: CloudKitSchema.RecordKind) -> T? {
        guard let data = try? Data(contentsOf: serverRecordURL(for: kind.recordID)),
              let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        defer { unarchiver.finishDecoding() }
        guard let content = unarchiver.decodeObject(of: NSData.self, forKey: Self.cachedContentKey) else { return nil }
        return try? AfterwordJSONCoding.makeDecoder().decode(type, from: content as Data)
    }

    private func removeCachedServerRecord(_ recordID: CKRecord.ID) {
        try? FileManager.default.removeItem(at: serverRecordURL(for: recordID))
    }

    private func removeCachedServerRecords(named prefix: String = "", in zoneID: CKRecordZone.ID) {
        for file in (try? FileManager.default.contentsOfDirectory(atPath: serverRecordsDir.path)) ?? []
        where file.hasPrefix("\(zoneID.zoneName)__\(prefix)") {
            try? FileManager.default.removeItem(at: serverRecordsDir.appendingPathComponent(file))
        }
    }

    private func incomingStagingDir(for recordingID: UUID) -> URL {
        stagingDir.appendingPathComponent("incoming-\(recordingID.uuidString.lowercased())", isDirectory: true)
    }

    private func incomingAudioStagingURL(for recordingID: UUID) -> URL {
        incomingStagingDir(for: recordingID).appendingPathComponent("audio")
    }

    private func incomingTranscriptsDir(for recordingID: UUID) -> URL {
        incomingStagingDir(for: recordingID).appendingPathComponent("transcripts", isDirectory: true)
    }

    private func incomingTranscriptStagingURL(for recordingID: UUID, engineKey: String) -> URL {
        incomingTranscriptsDir(for: recordingID)
            .appendingPathComponent("\(RecordingStoreLayout.sanitizeEngineKey(engineKey)).json.gz")
    }

    private func incomingSummariesDir(for recordingID: UUID) -> URL {
        incomingStagingDir(for: recordingID).appendingPathComponent("summaries", isDirectory: true)
    }

    private func incomingSummaryStagingURL(for recordingID: UUID, preset: SummaryPreset) -> URL {
        incomingSummariesDir(for: recordingID).appendingPathComponent("\(preset.rawValue).json")
    }

    /// Copies a fetched record's file to its place in staging, over any earlier copy.
    private func stageFile(of record: CKRecord, at stagedURL: URL) throws {
        guard let assetURL = (record["file"] as? CKAsset)?.fileURL else { throw CloudKitSchema.SchemaError.missingAsset }
        let fm = FileManager.default
        try fm.createDirectory(at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: stagedURL)
        try fm.copyItem(at: assetURL, to: stagedURL)
    }

    private func cleanupIncomingStaging(for recordingID: UUID) {
        try? FileManager.default.removeItem(at: incomingStagingDir(for: recordingID))
    }

    private func outgoingTranscriptURL(for recordingID: UUID, engineKey: String) -> URL {
        stagingDir.appendingPathComponent("upload-\(recordingID.uuidString.lowercased())-\(engineKey).json.gz")
    }

    /// The transcript this device no longer has to send.
    private func settleTranscript(_ recordingID: UUID, _ engineKey: String) {
        state.dirtyTranscriptKeys.remove(Self.transcriptKey(recordingID, engineKey))
        try? FileManager.default.removeItem(at: outgoingTranscriptURL(for: recordingID, engineKey: engineKey))
    }

    /// A recording's audio, or a file attached to a note: large, and in a zone for such files.
    private func isAudioChange(_ change: CKSyncEngine.PendingRecordZoneChange) -> Bool {
        if case .saveRecord(let id) = change { return CloudZone(id.zoneID)?.holdsLargeFiles == true }
        return false
    }

    /// Whether the app shows it among the open library's recordings.
    private func isLibraryRecord(_ recordID: CKRecord.ID) -> Bool {
        switch CloudKitSchema.RecordKind(recordID: recordID) {
        case .notes, .privateItem: false
        default: true
        }
    }

    /// The names of the server records this device knows in a zone.
    func cachedServerRecordNames(in zone: CloudZone) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: serverRecordsDir.path)) ?? []).compactMap {
            $0.hasPrefix("\(zone.rawValue)__") && $0.hasSuffix(".cksys") ? String($0.dropFirst(zone.rawValue.count + 2).dropLast(6)) : nil
        }
    }

    // MARK: - Fetched-record apply failures & direct re-fetch

    private static func isPermanentApplyError(_ error: Error) -> Bool {
        error is CloudKitSchema.SchemaError || error is DecodingError || error is RecordingRepositoryError || error is SealedFileError
    }

    /// Quarantines only malformed records; transient local failures (disk full, I/O) are queued for a
    /// bounded number of direct re-fetches because the engine's change token has already moved past them.
    private func handleAcceptFailure(_ error: Error, recordID: CKRecord.ID) {
        let token = Self.token(recordID)
        if Self.needsUnlock(error) {
            state.pendingRefetches.removeValue(forKey: token)
            state.awaitingUnlock.insert(token)
            log.info("Private item changed here and in iCloud; merging once the section is unlocked")
            return
        }
        if Self.isPermanentApplyError(error) {
            state.pendingRefetches.removeValue(forKey: token)
            state.quarantinedRecords.insert(token)
            log.error("Quarantined malformed CloudKit record \(recordID.recordName): \(error)")
            return
        }
        let attempts = (state.pendingRefetches[token] ?? 0) + 1
        if attempts > Self.maxRefetchAttempts {
            state.pendingRefetches.removeValue(forKey: token)
            state.quarantinedRecords.insert(token)
            log.error("Giving up on CloudKit record \(recordID.recordName) after \(attempts - 1) local apply failures: \(error)")
        } else {
            state.pendingRefetches[token] = attempts
            log.warning("Transient failure applying CloudKit record \(recordID.recordName) (attempt \(attempts)); will re-fetch: \(error)")
        }
    }

    /// Gives every record this device gave up on (written by a newer build, a full disk) one more try per launch.
    private func requeueQuarantinedOnce() {
        guard !hasRetriedQuarantined else { return }
        hasRetriedQuarantined = true
        for token in state.quarantinedRecords { state.pendingRefetches[token] = 0 }
        state.quarantinedRecords.removeAll()
    }

    func isAwaitingUnlock(_ item: PrivateItem) -> Bool {
        state.awaitingUnlock.contains(Self.token(CloudKitSchema.RecordKind.privateItem(item).recordID))
    }

    func awaitUnlock(_ item: PrivateItem) {
        state.awaitingUnlock.insert(Self.token(CloudKitSchema.RecordKind.privateItem(item).recordID))
    }

    /// Fetched again before anything is saved over it.
    func requeueFetch(of item: PrivateItem) {
        state.pendingRefetches[Self.token(CloudKitSchema.RecordKind.privateItem(item).recordID)] = 1
    }

    // MARK: - Moves into and out of the Private section

    /// Brings in what other devices changed a moment ago, new transcripts and summaries included, before something is moved
    /// out of the section or into it. Without an answer from iCloud it moves as it is here.
    func fetchLatest(inPrivate: Bool) async {
        guard let engine, !paused else { return }
        let target = (inPrivate ? CloudZone.privateItems : .library).id
        guard fetchZones.contains(target) else { return }
        var excluded = Set(excludedFetchZones)
        for zone in CloudZone.allCases where zone.id != target { excluded.insert(zone.id) }
        do {
            try await engine.fetchChanges(.init(scope: .allExcluding(Array(excluded))))
        } catch {
            log.warning("Couldn't fetch the latest changes before a move: \(error)")
        }
        try? await retryPendingRefetches(on: engine, quality: .userInitiated)
    }

    /// A move has copied everything and deleted the originals here: both halves go up, the copies first.
    func didMove(_ move: PrivateMove) async {
        switch move.direction {
        case .intoPrivate:
            reconcilePrivateItems()
            for id in move.recordings.keys {
                state.pendingAudioUploads.remove(id)
                state.confirmedAudioUploads.remove(id)
                // Also the copies of its transcripts and audio that were on their way.
                dropDirtyChildren(for: id)
                cleanupIncomingStaging(for: id)
            }
            move.notes.keys.forEach(removeOutgoingText)
        case .outOfPrivate:
            await reconcileUnsyncedLocalData()
        }
        persistState()
        await sendPending()
    }

    /// The moves that took this original away here, until iCloud has its deletion too. More than one for a note that came
    /// back in between (`bringBack`).
    func movesAway(of kind: CloudKitSchema.RecordKind) -> [PrivateMove] {
        moves.moves().filter { move in
            guard move.step != .copying else { return false }
            switch (kind, move.direction) {
            case (.recording(let id), .intoPrivate), (.privateItem(.recording(let id)), .outOfPrivate): return move.recordings[id] != nil
            case (.notes(.note(let id)), .intoPrivate), (.privateItem(.note(let id)), .outOfPrivate): return move.notes[id] != nil
            default: return false
            }
        }
    }

    /// Lets the originals' deletion go once iCloud has everything of their copies, and forgets a move once it has that too.
    private func releaseFinishedMoves() {
        for move in moves.moves() where move.step == .deletingInCloud ? hasDeletedOriginals(of: move) : move.step == .waitingForCloud && isInCloud(move) {
            let isOver = move.step == .deletingInCloud
            do { try isOver ? moves.finish(move) : moves.release(move) } catch {
                log.error("Couldn't write down how far a move is; trying again later: \(error)")
                continue
            }
            if isOver { continue }
            switch move.direction {
            case .intoPrivate:
                move.recordings.keys.forEach(markRecordingDirty)
                noteUploads.notes.formUnion(move.notes.keys)
            case .outOfPrivate:
                privateUploads.formUnion(move.recordings.keys.map { .recording($0) } + move.notes.keys.map { .note($0) })
            }
            persistState()
            log.info("iCloud has the copies of \(move.recordings.count) recording(s) and \(move.notes.count) note(s) that were moved")
        }
    }

    /// Nothing of the originals is left to send: iCloud has their deletion, or a note that is kept (`bringBack`).
    private func hasDeletedOriginals(of move: PrivateMove) -> Bool {
        guard hasReconciledLocalData else { return false }
        return switch move.direction {
        case .intoPrivate: state.dirtyRecordings.isDisjoint(with: move.recordings.keys) && noteUploads.notes.isDisjoint(with: move.notes.keys)
        case .outOfPrivate: privateUploads.isDisjoint(with: move.recordings.keys.map { .recording($0) } + move.notes.keys.map { .note($0) })
        }
    }

    /// A copy that was deleted or moved on since counts once its own deletion is there.
    private func isInCloud(_ move: PrivateMove) -> Bool {
        switch move.direction {
        case .intoPrivate:
            let items = move.recordings.values.flatMap { [.recording($0)] + replica.items(ofRecording: $0) }
                + move.notes.values.flatMap { [.note($0)] + replica.items(ofNote: $0) }
            return items.allSatisfy { !privateUploads.contains($0) && hasCachedServerRecord(.privateItem($0)) }
        case .outOfPrivate:
            return move.recordings.values.allSatisfy(isWholeRecordingInCloud) && move.notes.values.allSatisfy { id in
                // One that can't be read isn't known to be there.
                guard let note = try? notes.loadNote(id) else { return false }
                return !noteUploads.notes.contains(id) && hasCachedServerRecord(.notes(.note(id)))
                    && note.localAttachmentIDs.allSatisfy { hasCachedServerRecord(.notes(.attachment($0))) }
            }
        }
    }

    private func isWholeRecordingInCloud(_ id: UUID) -> Bool {
        func names(_ folder: URL) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
        }
        guard !state.dirtyRecordings.contains(id), hasCachedServerRecord(.recording(id)) else { return false }
        if cachedServerManifest(id)?.isTombstoned == true { return true }
        let prefix = "\(id.uuidString.lowercased())|"
        return !state.pendingAudioUploads.contains(id) && hasCachedServerRecord(.audio(id))
            && !state.dirtyTranscriptKeys.contains { $0.hasPrefix(prefix) } && !state.dirtySummaryKeys.contains { $0.hasPrefix(prefix) }
            && names(repository.layout.transcriptsDirectoryURL(for: id)).allSatisfy { hasCachedServerRecord(.transcript(recordingID: id, engineKey: $0)) }
            && names(repository.layout.summariesDirectoryURL(for: id)).compactMap(SummaryPreset.init(rawValue:))
            .allSatisfy { hasCachedServerRecord(.summary(recordingID: id, preset: $0)) }
    }

    /// The Private section's keys, while it is unlocked here. What waited for them is brought together now.
    func setPrivateStores(_ stores: PrivateStores?) async {
        privateStores = stores
        guard stores != nil else { return }
        var files: [PrivateItem] = []
        for token in state.awaitingUnlock {
            if let recordID = Self.recordID(fromToken: token), case .privateItem(let item)? = CloudKitSchema.RecordKind(recordID: recordID), item.isAsset {
                files.append(item)
            } else {
                state.pendingRefetches[token] = 1
            }
        }
        state.awaitingUnlock.removeAll()
        persistState()
        deleteRemovedPrivateAttachments()
        settleAwaitedAttachments(files)
        await sendPending()
    }

    private func retryPendingRefetches(
        on engine: CKSyncEngine,
        quality: QualityOfService = .utility,
        throwOnFetchError: Bool = false
    ) async throws {
        guard !paused, !state.pendingRefetches.isEmpty else { return }
        let accountGeneration = state.confirmationGeneration
        let zoneGenerations = Dictionary(uniqueKeysWithValues: fetchZones.map { ($0.zoneName, generation(of: $0)) })
        func isZoneCurrent(_ zoneID: CKRecordZone.ID) -> Bool {
            !paused
                && state.confirmationGeneration == accountGeneration
                && !isPaused(zoneID)
                && !state.lostZones.contains(zoneID.zoneName)
                && fetchZones.contains(zoneID)
                && zoneGenerations[zoneID.zoneName] == generation(of: zoneID)
        }

        let recordIDs = state.pendingRefetches.keys.compactMap(Self.recordID(fromToken:)).filter { isZoneCurrent($0.zoneID) }
        let zones = CloudZone.fetched(byPhone: role == .phone)
        state.pendingRefetches = state.pendingRefetches.filter { token, _ in
            Self.recordID(fromToken: token).flatMap { CloudZone($0.zoneID) }.map(zones.contains) == true
        }
        guard !recordIDs.isEmpty else {
            persistState()
            return
        }

        var changed = false
        var removedIDs: Set<UUID> = []
        var fetchError: Error?
        // CloudKit refuses a request for too many records at once.
        for start in stride(from: 0, to: recordIDs.count, by: 200) {
            guard !paused, state.confirmationGeneration == accountGeneration else { break }
            let chunk = Array(recordIDs[start..<min(start + 200, recordIDs.count)]).filter { isZoneCurrent($0.zoneID) }
            guard !chunk.isEmpty else { continue }
            let fetched: [CKRecord.ID: CKRecord]
            let missing: Set<CKRecord.ID>
            do {
                (fetched, missing) = try await fetchRecords(chunk, quality: quality, copyingAssets: true)
            } catch {
                log.warning("Direct re-fetch of \(chunk.count) CloudKit record(s) failed; will retry next sync: \(error)")
                fetchError = error
                break
            }
            guard !paused, state.confirmationGeneration == accountGeneration else {
                for record in fetched.values { CloudKitSchema.removeFiles(of: record) }
                break
            }
            for missingID in missing where isZoneCurrent(missingID.zoneID) {
                // Deleted on the server meanwhile: nothing left to apply.
                didApplyServerCopy(of: missingID)
            }
            for record in fetched.values {
                defer { CloudKitSchema.removeFiles(of: record) }
                guard isZoneCurrent(record.recordID.zoneID) else { continue }
                // A sync event brought it while this was on its way. This copy may be the older one.
                guard state.pendingRefetches[Self.token(record.recordID)] != nil else { continue }
                do {
                    if let removedID = try await acceptFetchedRecord(record, syncEngine: engine) {
                        removedIDs.insert(removedID)
                    }
                    didApplyServerCopy(of: record.recordID)
                    changed = changed || isLibraryRecord(record.recordID)
                } catch {
                    handleAcceptFailure(error, recordID: record.recordID)
                }
            }
            persistStateAndFlushServerRecords()
            log.info("Applied \(fetched.count) re-fetched CloudKit record(s)")
        }
        finishRecordChanges(on: engine, libraryChanged: changed, removedIDs: removedIDs)
        if let fetchError, throwOnFetchError {
            throw fetchError
        }
    }

    /// After every record of an event is handled: saves what changed, queues what that made sendable, tells the app.
    private func finishRecordChanges(on engine: CKSyncEngine, libraryChanged: Bool, removedIDs: Set<UUID>) {
        publishDictationMerges()
        persistStateAndFlushServerRecords()
        enqueuePendingChanges(on: engine)
        if libraryChanged { onLibraryChanged() }
        if hasUnpublishedNoteChanges {
            hasUnpublishedNoteChanges = false
            onNotesChanged?()
        }
        if !removedIDs.isEmpty { onRecordingsRemoved?(removedIDs) }
        publishPrivateChanges()
    }

    private func publishPrivateChanges() {
        guard hasUnpublishedPrivateChanges else { return }
        hasUnpublishedPrivateChanges = false
        onPrivateChanged?()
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
    func queueServerRecordCache(_ record: CKRecord) {
        switch CloudKitSchema.RecordKind(recordID: record.recordID) {
        case .transcript:
            state.serverTranscriptModels[record.recordID.recordName] = CloudKitSchema.transcriptGrade(of: record) ?? ""
        case .recording(let id):
            if let manifest = try? CloudKitSchema.decodeManifest(from: record) {
                state.serverTrashRevisions[id] = manifest.isTrashed ? (Self.trashRevision(of: manifest) ?? .distantPast) : .distantPast
            }
        default:
            break
        }
        pendingServerRecordCacheWrites.append(record)
    }

    func persistStateAndFlushServerRecords() {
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
