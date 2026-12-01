#if os(iOS) || os(macOS)
import AfterwordCore
import CloudKit
import Foundation

enum CloudSyncStatus: Equatable, Sendable {
    case idle
    case syncing
    case synced(Date)
    case noAccount
    case quotaExceeded
    case accountChanged
    case error(String)

    var label: String {
        switch self {
        case .idle: return "iCloud · Waiting to sync"
        case .syncing: return "Syncing…"
        case .synced(let date): return "Library synced \(date.formatted(date: .omitted, time: .shortened))"
        case .noAccount: return "Sign in to iCloud to sync"
        case .quotaExceeded: return "iCloud storage full"
        case .accountChanged: return "iCloud account changed (sync paused)"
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

    private var engine: CKSyncEngine?
    private var state: DurableSyncState
    private var paused = false
    private var activeSyncTask: Task<Bool, Never>?
    private var needsAnotherSyncPass = false
    private var hasReconciledLocalData = false

    init(
        role: Role,
        repository: FileRecordingRepository,
        rootURL: URL,
        log: AppLog,
        onLibraryChanged: @escaping @Sendable () -> Void,
        onStatusChanged: @escaping @Sendable (CloudSyncStatus) -> Void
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
        self.paused = state.isPausedForUserPurge
    }

    private static let maxRefetchAttempts = 5

    private var stateURL: URL { rootURL.appendingPathComponent("SyncState.json") }
    private var fetchZones: [CKRecordZone.ID] {
        role == .phone
            ? [CloudKitSchema.libraryZoneID]
            : [CloudKitSchema.libraryZoneID, CloudKitSchema.audioZoneID]
    }

    // MARK: - Public Coordination API

    func confirmedAudioUploadIDs() -> Set<UUID> {
        state.confirmedAudioUploads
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
        guard state.isPausedForUserPurge else { return }
        log.warning("User resumed CloudKit sync after iCloud data purge; re-seeding zones from local library")
        state.isPausedForUserPurge = false
        paused = false
        state.createdZones.removeAll()
        state.confirmedAudioUploads.removeAll()
        state.pendingRefetches.removeAll()
        clearServerRecordCache()
        if let recordings = try? await repository.listRecordings(includeTrashed: true, includeTombstones: true) {
            for rec in recordings {
                state.dirtyRecordings.insert(rec.id)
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
            enqueuePendingChanges(on: engine)
        } catch {
            log.warning("Deferred CloudKit startup: \(error.localizedDescription)")
        }
    }

    /// Persists upload intent BEFORE removing intake/draft directories so a mid-capture crash never strands audio.
    func recordLocalUploadIntent(id: UUID) {
        state.dirtyRecordings.insert(id)
        state.pendingAudioUploads.insert(id)
        persistState()
    }

    /// Call when this device originates or Watch-ingests a new recording.
    func markLocalRecordingCreated(id: UUID) async {
        state.dirtyRecordings.insert(id)
        state.pendingAudioUploads.insert(id)
        persistState()
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
    }

    /// Call when the user renames, trashes, or restores a recording.
    func markManifestUpdated(id: UUID) async {
        state.dirtyRecordings.insert(id)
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
        state.dirtyTranscriptKeys.insert(key)
        let recordName = CloudKitSchema.RecordKind.transcript(recordingID: recordingID, engineKey: safeEngine).recordID.recordName
        state.knownTranscriptNames[recordingID, default: []].insert(recordName)
        persistState()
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
    /// When `isAutoExpiry == true`, re-checks cached server state first and aborts if the recording was
    /// restored live on another device.
    func requestPermanentPurge(recordingID: UUID, isAutoExpiry: Bool = false) async {
        if isAutoExpiry {
            let parentID = CloudKitSchema.RecordKind.recording(recordingID).recordID
            if let cached = loadCachedServerRecord(parentID),
               let serverManifest = try? CloudKitSchema.decodeManifest(from: cached),
               serverManifest.isLive {
                log.info("Aborted auto-expiry purge for \(recordingID): server shows recording was restored")
                return
            }
            state.autoExpiryPurges.insert(recordingID)
        } else {
            state.autoExpiryPurges.remove(recordingID)
        }
        state.pendingPurges.insert(recordingID)
        state.dirtyRecordings.insert(recordingID)
        state.pendingAudioUploads.remove(recordingID)
        // Drop any unsent transcripts for this recording.
        let prefix = "\(recordingID.uuidString.lowercased())|"
        state.dirtyTranscriptKeys = state.dirtyTranscriptKeys.filter { !$0.hasPrefix(prefix) }
        persistState()
        if let engine {
            enqueuePendingChanges(on: engine)
        }
        _ = await syncNow(sendOnly: false)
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

        let task = Task<Bool, Never> { [weak self] in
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

        let recordID = CloudKitSchema.RecordKind.audio(recordingID).recordID
        let tempDestination = stagingDir.appendingPathComponent("ondemand-\(recordingID.uuidString)-\(UUID().uuidString).audio")
        defer { try? FileManager.default.removeItem(at: tempDestination) }

        let downloadedSHA: String? = try await withCheckedThrowingContinuation { continuation in
            let operation = CKFetchRecordsOperation(recordIDs: [recordID])
            operation.desiredKeys = ["file", "audioSHA256"]
            operation.qualityOfService = .userInitiated

            var fetchedSHA: String?
            var copyError: Error?

            operation.perRecordResultBlock = { _, result in
                switch result {
                case .success(let record):
                    fetchedSHA = record["audioSHA256"] as? String
                    guard let assetURL = (record["file"] as? CKAsset)?.fileURL else {
                        copyError = CloudKitSchema.SchemaError.missingAsset
                        return
                    }
                    // Synchronously copy CloudKit's ephemeral asset before the callback returns.
                    do {
                        try? FileManager.default.removeItem(at: tempDestination)
                        try FileManager.default.copyItem(at: assetURL, to: tempDestination)
                    } catch {
                        copyError = error
                    }
                case .failure(let error):
                    copyError = error
                }
            }

            operation.fetchRecordsResultBlock = { result in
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

        // saveRecording validates byte count + streaming SHA-256 before committing.
        let stored = try await repository.saveRecording(manifest: latest.manifest, audioSourceURL: tempDestination)
        state.confirmedAudioUploads.insert(recordingID)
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
            guard !paused else {
                if state.isPausedForUserPurge {
                    onStatusChanged(.error("iCloud data was deleted; sync is paused to protect local recordings."))
                }
                return didCompleteLivePass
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
                if !hasReconciledLocalData {
                    await reconcileUnsyncedLocalData()
                }
                try await ensureZonesQueued(on: engine)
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
                }

                if !paused {
                    didCompleteLivePass = true
                    onStatusChanged(.synced(Date()))
                    log.info("CloudKit sync pass finished")
                }
            } catch let ckError as CKError where ckError.code == .quotaExceeded {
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
        hasReconciledLocalData = true
        guard let recordings = try? await repository.listRecordings(includeTrashed: true, includeTombstones: includeTombstones) else {
            return
        }
        var didMutate = false
        for rec in recordings {
            let parentID = CloudKitSchema.RecordKind.recording(rec.id).recordID
            if rec.manifest.isTombstoned {
                if !hasCachedServerRecord(parentID) {
                    state.dirtyRecordings.insert(rec.id)
                    didMutate = true
                }
                continue
            }

            // Any local recording with audio that has neither a cached server Recording nor confirmed AudioFile needs upload.
            if rec.hasLocalAudio && !state.confirmedAudioUploads.contains(rec.id) && !hasCachedServerRecord(parentID) {
                state.dirtyRecordings.insert(rec.id)
                state.pendingAudioUploads.insert(rec.id)
                didMutate = true
            }

            // Both Mac and iPhone transcribe (and rename speakers) locally, so either may hold an unsent transcript.
            for transcript in rec.transcriptsByEngine.values {
                let safeEngine = RecordingStoreLayout.sanitizeEngineKey(transcript.engine)
                let txID = CloudKitSchema.RecordKind.transcript(recordingID: rec.id, engineKey: safeEngine).recordID
                if !hasCachedServerRecord(txID) {
                    state.dirtyTranscriptKeys.insert("\(rec.id.uuidString.lowercased())|\(safeEngine)")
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
                paused = true
                onStatusChanged(.accountChanged)
                throw SyncEngineError.accountChanged
            }
            state.accountRecordName = userID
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

        // 3. Pending per-engine Transcript uploads — ONLY once parent Recording is confirmed on server
        for compoundKey in state.dirtyTranscriptKeys {
            let parts = compoundKey.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let uuid = UUID(uuidString: String(parts[0])) else { continue }
            let engineKey = String(parts[1])
            let parentID = CloudKitSchema.RecordKind.recording(uuid).recordID
            if hasCachedServerRecord(parentID) {
                desired.append(.saveRecord(CloudKitSchema.RecordKind.transcript(recordingID: uuid, engineKey: engineKey).recordID))
            }
        }

        // 4. Stray deletes (self-cleaning tombstoned audio/transcripts + purge step 2 deletes)
        for entry in state.pendingStrayDeletes {
            let parts = entry.split(separator: "|", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let zoneID = CKRecordZone.ID(zoneName: String(parts[0]))
            desired.append(.deleteRecord(CKRecord.ID(recordName: String(parts[1]), zoneID: zoneID)))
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

        for change in ordered {
            switch change {
            case .deleteRecord(let recordID):
                recordIDsToDelete.append(recordID)

            case .saveRecord(let recordID):
                guard let kind = CloudKitSchema.RecordKind(recordID: recordID) else {
                    syncEngine.state.remove(pendingRecordZoneChanges: [change])
                    continue
                }
                if case .audio = kind, audioCountInBatch >= 1 {
                    continue
                }
                do {
                    guard let local = try await repository.loadRecording(id: kind.recordingID) else {
                        syncEngine.state.remove(pendingRecordZoneChanges: [change])
                        continue
                    }

                    switch kind {
                    case .recording(let id):
                        let manifestToSave: RecordingManifest
                        if state.pendingPurges.contains(id) && !local.manifest.isTombstoned {
                            manifestToSave = local.manifest.strippedTombstone(deletedAt: Date())
                        } else {
                            manifestToSave = local.manifest
                        }
                        let base = loadCachedServerRecord(recordID)
                        let record = CloudKitSchema.apply(manifest: manifestToSave, to: base)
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
                        guard !local.manifest.isTombstoned, !state.pendingPurges.contains(id),
                              let transcript = local.transcriptsByEngine.values.first(where: {
                                  RecordingStoreLayout.sanitizeEngineKey($0.engine) == engineKey
                              }) else {
                            let compound = "\(id.uuidString.lowercased())|\(engineKey)"
                            state.dirtyTranscriptKeys.remove(compound)
                            syncEngine.state.remove(pendingRecordZoneChanges: [change])
                            continue
                        }
                        let assetURL = stagingDir.appendingPathComponent("upload-\(id.uuidString.lowercased())-\(engineKey).json.gz")
                        let base = loadCachedServerRecord(recordID)
                        let record = try CloudKitSchema.makeTranscriptRecord(
                            transcript: transcript,
                            assetStagingURL: assetURL,
                            existing: base
                        )
                        recordsToSave.append(record)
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
        default:
            break
        }

        guard !paused else { return }

        switch event {
        case .stateUpdate(let update):
            state.engineState = update.stateSerialization
            persistState()

        case .fetchedDatabaseChanges(let result):
            var didResetZone = false
            for deletion in result.deletions {
                if deletion.reason == .purged {
                    paused = true
                    state.isPausedForUserPurge = true
                    onStatusChanged(.error("iCloud data was purged; sync paused to protect local recordings."))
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
                state.confirmedAudioUploads.removeAll()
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
            for modification in result.modifications {
                let recordID = modification.record.recordID
                do {
                    try await acceptFetchedRecord(modification.record, syncEngine: syncEngine)
                    state.pendingRefetches.removeValue(forKey: Self.refetchToken(recordID))
                    changed = true
                } catch {
                    handleAcceptFailure(error, recordID: recordID)
                }
            }
            for deletion in result.deletions {
                if case .recording(let id) = CloudKitSchema.RecordKind(recordID: deletion.recordID) {
                    log.warning("Unexpected server deletion of Recording \(id); tombstoning locally and re-uploading tombstone")
                    removeCachedServerRecord(deletion.recordID)
                    if (try? await repository.purgeToTombstone(id: id)) != nil {
                        // Re-create the server tombstone so late writers (stale devices, Watch retries via a
                        // reinstalled iPhone) cannot resurrect this UUID (Invariant #4).
                        state.dirtyRecordings.insert(id)
                        state.pendingAudioUploads.remove(id)
                        let prefix = "\(id.uuidString.lowercased())|"
                        state.dirtyTranscriptKeys = state.dirtyTranscriptKeys.filter { !$0.hasPrefix(prefix) }
                    }
                    cleanupIncomingStaging(for: id)
                    changed = true
                } else {
                    removeCachedServerRecord(deletion.recordID)
                }
            }
            enqueuePendingChanges(on: syncEngine)
            persistState()
            if changed {
                onLibraryChanged()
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
            if state.accountRecordName == nil || state.accountRecordName == user.recordName {
                state.accountRecordName = user.recordName
                // A user-initiated iCloud purge stays paused until `resumeAfterUserPurge()`.
                paused = state.isPausedForUserPurge
                persistState()
                onStatusChanged(.idle)
                log.info("CloudKit signed in with matching account; sync active")
            } else {
                paused = true
                onStatusChanged(.accountChanged)
                log.warning("CloudKit signed into a different Apple Account; sync paused and local data preserved")
            }
        case .signOut:
            paused = true
            onStatusChanged(.noAccount)
            log.info("CloudKit signed out; sync paused and local data preserved")
        case .switchAccounts:
            paused = true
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
            cacheServerRecord(saved)
            guard let kind = CloudKitSchema.RecordKind(recordID: saved.recordID) else { continue }
            switch kind {
            case .recording(let id):
                state.dirtyRecordings.remove(id)
                if state.pendingPurges.contains(id) {
                    // Purge step 1 confirmed on server! Now enqueue step 2 (delete audio- & known tx-*) and step 3 (local purge).
                    await enqueuePurgeStepTwoAndPurgeLocally(recordingID: id)
                    libraryUpdated = true
                }
                log.info("CloudKit saved Recording \(id)")

            case .audio(let id):
                state.pendingAudioUploads.remove(id)
                state.confirmedAudioUploads.insert(id)
                log.info("CloudKit confirmed AudioFile \(id)")

            case .transcript(let id, let engineKey):
                let compound = "\(id.uuidString.lowercased())|\(engineKey)"
                state.dirtyTranscriptKeys.remove(compound)
                state.knownTranscriptNames[id, default: []].insert(saved.recordID.recordName)
                cleanupTranscriptStagingFile(recordingID: id, engineKey: engineKey)
                log.info("CloudKit saved Transcript \(id) (\(engineKey))")
            }
        }

        for deletedID in result.deletedRecordIDs {
            removeCachedServerRecord(deletedID)
            let token = "\(deletedID.zoneID.zoneName)|\(deletedID.recordName)"
            state.pendingStrayDeletes.remove(token)
            if case .transcript(let id, _) = CloudKitSchema.RecordKind(recordID: deletedID) {
                state.knownTranscriptNames[id]?.remove(deletedID.recordName)
            }
            log.info("CloudKit deleted \(deletedID.recordName)")
        }

        for failure in result.failedRecordSaves {
            await handleFailedSave(failure, syncEngine: syncEngine)
            libraryUpdated = true
        }

        for (recordID, error) in result.failedRecordDeletes {
            if error.code == .unknownItem {
                // Already deleted on server — treat as complete.
                let token = "\(recordID.zoneID.zoneName)|\(recordID.recordName)"
                state.pendingStrayDeletes.remove(token)
            } else {
                log.warning("CloudKit delete failed for \(recordID.recordName): \(error.code)")
            }
        }

        enqueuePendingChanges(on: syncEngine)
        persistState()
        if libraryUpdated {
            onLibraryChanged()
        }
    }

    private func handleFailedSave(
        _ failure: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave,
        syncEngine: CKSyncEngine
    ) async {
        let recordID = failure.record.recordID
        let code = failure.error.code

        switch code {
        case .serverRecordChanged:
            guard let serverRecord = failure.error.serverRecord,
                  let kind = CloudKitSchema.RecordKind(recordID: recordID) else { return }
            cacheServerRecord(serverRecord)

            switch kind {
            case .recording(let id):
                guard let serverManifest = try? CloudKitSchema.decodeManifest(from: serverRecord),
                      let local = try? await repository.loadRecording(id: id) else { return }

                // If this recording is awaiting permanent purge, never silently drop it from dirtyRecordings!
                if state.pendingPurges.contains(id) {
                    if serverManifest.isTombstoned {
                        state.dirtyRecordings.remove(id)
                        await enqueuePurgeStepTwoAndPurgeLocally(recordingID: id)
                    } else if state.autoExpiryPurges.contains(id) && serverManifest.isLive {
                        // Restored on another device before auto-expiry finished: honor the restore and cancel purge.
                        state.pendingPurges.remove(id)
                        state.autoExpiryPurges.remove(id)
                        state.dirtyRecordings.remove(id)
                        try? await repository.saveManifestOnly(serverManifest)
                        log.info("Cancelled auto-expiry purge for \(id) after server restore")
                    } else {
                        // Explicit user Delete Now (or still trashed on server): retry tombstone save on fresh change tag.
                        state.dirtyRecordings.insert(id)
                    }
                    return
                }

                let merged = RecordingManifest.merge(local: local.manifest, server: serverManifest)
                if merged.isTombstoned {
                    _ = try? await repository.purgeToTombstone(id: id, at: merged.deletedAt ?? Date())
                    state.pendingAudioUploads.remove(id)
                    if serverManifest.isTombstoned {
                        state.dirtyRecordings.remove(id)
                    } else {
                        state.dirtyRecordings.insert(id)
                    }
                } else {
                    try? await repository.saveManifestOnly(merged)
                    if merged == serverManifest {
                        state.dirtyRecordings.remove(id)
                    } else {
                        state.dirtyRecordings.insert(id)
                    }
                }

            case .audio(let id):
                if serverRecord["audioSHA256"] as? String == failure.record["audioSHA256"] as? String {
                    state.pendingAudioUploads.remove(id)
                    state.confirmedAudioUploads.insert(id)
                }

            case .transcript(let id, let engineKey):
                let serverCompleted = serverRecord["completedAt"] as? Date ?? .distantPast
                let localCompleted = failure.record["completedAt"] as? Date ?? .distantPast
                let compound = "\(id.uuidString.lowercased())|\(engineKey)"
                if localCompleted > serverCompleted {
                    // Re-enqueue on top of the updated server change tag.
                    state.dirtyTranscriptKeys.insert(compound)
                } else {
                    state.dirtyTranscriptKeys.remove(compound)
                    cleanupTranscriptStagingFile(recordingID: id, engineKey: engineKey)
                }
            }

        case .unknownItem:
            // Never blindly strip system fields for child records! Check parent state first.
            removeCachedServerRecord(recordID)
            if let kind = CloudKitSchema.RecordKind(recordID: recordID) {
                switch kind {
                case .recording(let id):
                    state.dirtyRecordings.insert(id)
                case .audio(let id), .transcript(let id, _):
                    if let local = try? await repository.loadRecording(id: id), local.manifest.isTombstoned {
                        state.pendingAudioUploads.remove(id)
                        let prefix = "\(id.uuidString.lowercased())|"
                        state.dirtyTranscriptKeys = state.dirtyTranscriptKeys.filter { !$0.hasPrefix(prefix) }
                    } else {
                        // Ensure parent Recording exists before retrying child.
                        state.dirtyRecordings.insert(id)
                    }
                }
            }

        case .zoneNotFound:
            state.createdZones.remove(recordID.zoneID.zoneName)
            syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: recordID.zoneID))])
            syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])

        case .quotaExceeded:
            onStatusChanged(.quotaExceeded)
            log.error("CloudKit quotaExceeded saving \(recordID.recordName); retaining locally")

        default:
            log.warning("CloudKit save failed for \(recordID.recordName): \(code.rawValue) \(failure.error.localizedDescription)")
        }
    }

    private func acceptFetchedRecord(_ record: CKRecord, syncEngine: CKSyncEngine) async throws {
        guard fetchZones.contains(record.recordID.zoneID),
              let kind = CloudKitSchema.RecordKind(recordID: record.recordID),
              kind.recordType == record.recordType else {
            return
        }

        cacheServerRecord(record)

        switch kind {
        case .recording(let id):
            let serverManifest = try CloudKitSchema.decodeManifest(from: record)
            if let local = try await repository.loadRecording(id: id) {
                let merged = RecordingManifest.merge(local: local.manifest, server: serverManifest)
                if merged.isTombstoned {
                    _ = try await repository.purgeToTombstone(id: id, at: merged.deletedAt ?? Date())
                    state.pendingAudioUploads.remove(id)
                    cleanupIncomingStaging(for: id)
                    if !serverManifest.isTombstoned {
                        state.dirtyRecordings.insert(id)
                    }
                } else {
                    try await repository.saveManifestOnly(merged)
                    if merged != serverManifest {
                        state.dirtyRecordings.insert(id)
                    }
                }
            } else {
                try await repository.saveManifestOnly(serverManifest)
            }

            // Reconcile any audio or transcript records that arrived before `Recording`!
            await applyStagedChildrenIfReady(recordingID: id)

        case .audio(let id):
            state.confirmedAudioUploads.insert(id)
            state.pendingAudioUploads.remove(id)

            if let local = try await repository.loadRecording(id: id) {
                if local.manifest.isTombstoned {
                    // Self-cleaning: Mac deletes stray AudioFile for tombstoned recording.
                    if role == .mac {
                        enqueueStrayDelete(record.recordID)
                    }
                    return
                }
                // Cheap skip on changeTokenExpired re-delivery if matching audio is already stored.
                if local.hasLocalAudio,
                   let remoteSHA = record["audioSHA256"] as? String,
                   remoteSHA.lowercased() == local.manifest.audioSHA256 {
                    return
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

        case .transcript(let id, let engineKey):
            state.knownTranscriptNames[id, default: []].insert(record.recordID.recordName)

            if let local = try await repository.loadRecording(id: id), local.manifest.isTombstoned {
                enqueueStrayDelete(record.recordID)
                return
            }

            guard let assetURL = (record["file"] as? CKAsset)?.fileURL else {
                throw CloudKitSchema.SchemaError.missingAsset
            }
            let stagedURL = incomingTranscriptStagingURL(for: id, engineKey: engineKey)
            try FileManager.default.createDirectory(at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: stagedURL)
            try FileManager.default.copyItem(at: assetURL, to: stagedURL)

            await applyStagedChildrenIfReady(recordingID: id)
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
                _ = try await repository.saveRecording(manifest: stored.manifest, audioSourceURL: audioStaged)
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
                    let transcript = try CloudKitSchema.decodeTranscript(from: file, expectedRecordingID: recordingID)
                    if let existing = stored.transcriptsByEngine[transcript.engine],
                       existing.completedAt > transcript.completedAt {
                        // A newer local transcript (re-transcription or speaker rename) wins; make sure it
                        // gets pushed so the server converges on it instead of overwriting it locally.
                        let safeEngine = RecordingStoreLayout.sanitizeEngineKey(transcript.engine)
                        state.dirtyTranscriptKeys.insert("\(recordingID.uuidString.lowercased())|\(safeEngine)")
                        try? fm.removeItem(at: file)
                        log.info("Kept newer local Transcript \(recordingID) (\(transcript.engine)) over older CloudKit copy")
                        continue
                    }
                    try await repository.saveTranscript(transcript, allowTrashed: true)
                    try? fm.removeItem(at: file)
                    log.info("Committed CloudKit Transcript \(recordingID) (\(transcript.engine))")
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
            state.pendingAudioUploads.remove(recordingID)
            log.info("Completed Mac purge step 1->2->3 for \(recordingID)")
        } catch RecordingRepositoryError.recordingNotFound {
            cleanupIncomingStaging(for: recordingID)
            state.pendingPurges.remove(recordingID)
            state.autoExpiryPurges.remove(recordingID)
            state.pendingAudioUploads.remove(recordingID)
        } catch {
            log.error("Local purge failed for \(recordingID); keeping pendingPurges for retry: \(error)")
        }
    }

    private func enqueueStrayDelete(_ recordID: CKRecord.ID) {
        let token = "\(recordID.zoneID.zoneName)|\(recordID.recordName)"
        state.pendingStrayDeletes.insert(token)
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
        for missingID in missing {
            // Deleted on the server meanwhile: nothing left to apply.
            state.pendingRefetches.removeValue(forKey: Self.refetchToken(missingID))
        }
        for (record, assetCopy) in fetched {
            defer {
                if let assetCopy { try? FileManager.default.removeItem(at: assetCopy) }
            }
            do {
                try await acceptFetchedRecord(record, syncEngine: engine)
                state.pendingRefetches.removeValue(forKey: Self.refetchToken(record.recordID))
                changed = true
                log.info("Applied re-fetched CloudKit record \(record.recordID.recordName)")
            } catch {
                handleAcceptFailure(error, recordID: record.recordID)
            }
        }
        enqueuePendingChanges(on: engine)
        persistState()
        if changed {
            onLibraryChanged()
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

    private func persistState() {
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: stateURL, options: .atomic)
        } catch {
            log.error("Failed persisting CloudKit sync state: \(error)")
        }
    }

    private enum SyncEngineError: LocalizedError {
        case missingContainerIdentifier
        case accountChanged

        var errorDescription: String? {
            switch self {
            case .missingContainerIdentifier: return "Missing AfterwordCloudKitContainer in Info.plist."
            case .accountChanged: return "Signed into a different Apple Account."
            }
        }
    }
}
#endif
