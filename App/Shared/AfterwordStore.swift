import AfterwordCore
import Combine
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Central `@MainActor` application coordinator shared across Mac, iPhone, and Apple Watch targets.
@MainActor
final class AfterwordStore: ObservableObject {
    static let shared = AfterwordStore()

    #if os(watchOS)
    let device = SourceDevice.appleWatch
    #elseif os(iOS)
    let device = SourceDevice.iPhone
    #else
    let device = SourceDevice.mac
    #endif

    // MARK: - Published State

    @Published private(set) var liveRecordings: [StoredRecording] = []
    @Published private(set) var trashedRecordings: [StoredRecording] = []
    @Published var searchQuery: String = ""
    @Published private(set) var downloadingAudioIDs: Set<UUID> = []
    @Published private(set) var bannerMessage: String?

    #if !os(watchOS)
    @Published private(set) var syncStatus: CloudSyncStatus = .idle
    @Published private(set) var cachedAudioBytes: Int64 = 0
    @Published private(set) var isImportingAudio = false
    #endif

    // MARK: - Sub-Services

    let rootURL: URL
    let log: AppLog
    let settings: AfterwordSettings
    let capture: AudioCaptureService
    let repository: FileRecordingRepository

    #if !os(watchOS)
    let playback: AudioPlaybackService
    private(set) var transcription: TranscriptionCoordinator?
    private var cloudSync: AfterwordCloudSync?
    #endif

    #if os(iOS) || os(watchOS)
    private(set) var watchTransfer: WatchTransferService?
    #endif

    #if os(iOS)
    private let audioCache: AudioCacheManager
    #endif

    #if os(macOS)
    let loginItem = LoginItemService()
    #endif

    private var didStart = false
    private var didPerformLaunchRecovery = false
    #if os(iOS)
    private var isIngestingSharedInbox = false
    #endif
    #if os(macOS)
    private static let lastTrashPurgeKey = "afterword.mac.lastExpiredTrashPurgeAt"
    private var isPurgingExpiredTrash = false
    private var trashPurgeTimer: Timer?
    #endif
    private var cancellables: Set<AnyCancellable> = []

    init(rootURL: URL? = nil) {
        let baseRoot = rootURL ?? Self.defaultRootURL()
        self.rootURL = baseRoot
        self.log = AppLog(rootURL: baseRoot)
        self.settings = AfterwordSettings()
        self.repository = FileRecordingRepository(rootURL: baseRoot)
        self.capture = AudioCaptureService(device: Self.currentDevice(), rootURL: baseRoot, log: log)

        #if !os(watchOS)
        self.playback = AudioPlaybackService(log: log)
        #endif

        #if os(iOS)
        self.audioCache = AudioCacheManager(
            indexURL: baseRoot.appendingPathComponent("AudioCacheIndex.json"),
            maxCacheBytes: settings.iPhoneAudioCacheLimitBytes
        )
        #endif

        bindSubservices()
    }

    private static func currentDevice() -> SourceDevice {
        #if os(watchOS)
        return .appleWatch
        #elseif os(iOS)
        return .iPhone
        #else
        return .mac
        #endif
    }

    private static func defaultRootURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        let folderName = ProcessInfo.processInfo.arguments.contains("--seed-demo")
            ? "Afterword-Demo"
            : "Afterword"
        return appSupport.appendingPathComponent(folderName, isDirectory: true)
    }

    private func bindSubservices() {
        capture.onClipFinalized = { [weak self] clip in
            guard let self else { return }
            try await self.handleFinalizedCapture(clip)
        }
        capture.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        #if !os(watchOS)
        playback.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        #endif
        settings.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        #if os(iOS)
        settings.$iPhoneAudioCacheLimitMB
            .dropFirst()
            .sink { [weak self] newLimitMB in
                guard let self else { return }
                let bytes = Int64(max(50, newLimitMB)) * 1024 * 1024
                Task { @MainActor in
                    await self.audioCache.updateMaxCacheBytes(bytes)
                    await self.enforcePhoneAudioCacheLimit()
                    await self.refreshLibrary()
                }
            }
            .store(in: &cancellables)
        #endif
    }

    // MARK: - Lifecycle

    /// Synchronous early startup called from AppDelegate `didFinishLaunching` so WCSession and
    /// services are active before locked-phone background deliveries arrive.
    func startServices() {
        guard !didStart else { return }
        didStart = true
        log.info("Starting Afterword on \(device.displayName) (\(ProcessInfo.processInfo.operatingSystemVersionString))")

        #if os(watchOS)
        do {
            let service = try WatchTransferService(rootURL: rootURL, log: log)
            service.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
            watchTransfer = service
            service.activate()
        } catch {
            log.error("Failed initializing WatchTransferService: \(error)")
        }
        #elseif os(iOS)
        do {
            let service = try WatchTransferService(repository: repository, rootURL: rootURL, log: log) { [weak self] recordingID in
                guard let self else { return }
                await self.refreshLibrary()
                await self.cloudSync?.markLocalRecordingCreated(id: recordingID)
            }
            service.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
            watchTransfer = service
            service.activate()
        } catch {
            log.error("Failed initializing iPhone WatchTransferService: \(error)")
        }
        #endif

        #if os(iOS) || os(macOS)
        if !DemoSeedService.shouldSeedOnLaunch {
            do {
                let sync = try AfterwordCloudSync(
                    role: device == .iPhone ? .phone : .mac,
                    repository: repository,
                    rootURL: rootURL.appendingPathComponent("CloudKit", isDirectory: true),
                    log: log,
                    onLibraryChanged: { [weak self] in
                        Task { @MainActor [weak self] in
                            await self?.refreshLibrary()
                            #if os(macOS)
                            self?.transcription?.scheduleDrain()
                            #endif
                        }
                    },
                    onStatusChanged: { [weak self] status in
                        Task { @MainActor [weak self] in
                            self?.syncStatus = status
                        }
                    }
                )
                cloudSync = sync
                // Start CKSyncEngine eagerly so silent push/background wakes process even before UI opens.
                Task { await sync.startIfNeeded() }
            } catch {
                log.error("Failed initializing AfterwordCloudSync: \(error)")
                syncStatus = .error(error.localizedDescription)
            }
        } else {
            syncStatus = .synced(Date())
        }
        #endif

        #if !os(watchOS)
        // Multi-GB CoreML models are re-downloadable: keep the whole `Models/` tree out of iCloud/iTunes
        // device backups and Time Machine.
        let modelsRoot = rootURL.appendingPathComponent("Models", isDirectory: true)
        Self.excludeFromBackup(modelsRoot)
        do {
            let coordinator = try TranscriptionCoordinator(
                repository: repository,
                stateFileURL: rootURL.appendingPathComponent("TranscriptionQueue.json"),
                modelsRootURL: modelsRoot.appendingPathComponent("WhisperKit", isDirectory: true),
                parakeetModelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true),
                denoiseModelsRootURL: modelsRoot.appendingPathComponent("Denoiser", isDirectory: true),
                diarizerModelsRootURL: modelsRoot.appendingPathComponent("Diarizer", isDirectory: true),
                settings: settings,
                supportsAutomaticQueue: device == .mac,
                log: log,
                onTranscriptSaved: { [weak self] recordingID, engineID in
                    guard let self else { return }
                    await self.refreshLibrary()
                    if !DemoSeedService.shouldSeedOnLaunch {
                        await self.cloudSync?.markTranscriptCreated(recordingID: recordingID, engineID: engineID)
                    }
                },
                onQueueChanged: { [weak self] in
                    self?.objectWillChange.send()
                }
            )
            coordinator.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
            transcription = coordinator
        } catch {
            log.error("Failed initializing TranscriptionCoordinator: \(error)")
        }
        #endif

        #if os(macOS)
        // An always-on hub rarely relaunches or re-activates its window: check 30-day Trash expiry hourly
        // (the purge itself is throttled to once per 24 h and only runs after a fresh CloudKit fetch).
        trashPurgeTimer = Timer.scheduledTimer(withTimeInterval: 3_600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.purgeExpiredTrashIfDue(requireFreshSync: true)
            }
        }
        #endif
    }

    private static func excludeFromBackup(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }

    func performLaunchRecovery() async {
        startServices()
        guard !didPerformLaunchRecovery else { return }
        didPerformLaunchRecovery = true

        // Recover any interrupted/killed drafts first
        let recovered = await capture.recoverLeftoverDrafts()
        for clip in recovered {
            do {
                try await handleFinalizedCapture(clip)
            } catch {
                log.error("Failed committing recovered clip \(clip.manifest.id): \(error)")
            }
        }

        #if os(watchOS)
        if ProcessInfo.processInfo.arguments.contains("--seed-demo") {
            await watchTransfer?.seedDemoOutboxIfEmpty()
        } else {
            await watchTransfer?.loadOutboxSnapshot()
        }
        await watchTransfer?.resume()
        #else
        if DemoSeedService.shouldSeedOnLaunch {
            await DemoSeedService.seedIfEmpty(repository: repository, device: device, log: log)
        }
        await refreshLibrary()
        await transcription?.startup()
        if !DemoSeedService.shouldSeedOnLaunch {
            let syncedLive = await syncNow()
            #if os(macOS)
            // Only auto-purge 30-day expired Trash AFTER a fresh CloudKit fetch AND only on the designated hub Mac.
            if syncedLive && settings.autoTranscribeOnThisMac {
                await purgeExpiredTrashIfNeeded()
            }
            #endif
        }
        #if os(iOS)
        await ingestSharedInboxIfNeeded()
        #endif
        #endif
    }

    func handleSceneBecameActive() async {
        startServices()
        #if os(iOS) || os(watchOS)
        await watchTransfer?.resume()
        #endif
        #if !os(watchOS)
        await refreshLibrary()
        transcription?.scheduleDrain()
        #if os(iOS)
        await ingestSharedInboxIfNeeded()
        #endif
        if !DemoSeedService.shouldSeedOnLaunch {
            let syncedLive = await syncNow()
            #if os(macOS)
            if syncedLive {
                await purgeExpiredTrashIfDue(requireFreshSync: false)
            }
            #else
            _ = syncedLive
            #endif
        }
        #endif
    }

    #if os(watchOS)
    func handleWatchBackgroundDelivery() async {
        startServices()
        await watchTransfer?.waitForBackgroundDelivery()
    }

    var watchOutboxItems: [WatchOutboxItem] {
        watchTransfer?.outboxItems ?? []
    }
    #endif

    // MARK: - Capture Actions

    func startRecording(continuationOf: UUID? = nil) async {
        #if !os(watchOS)
        // Stop playback before switching iOS audio session to `.record` so playback never disrupts capture.
        playback.stop()
        #endif
        _ = await capture.startRecording(continuationOf: continuationOf)
    }

    func stopRecording() async {
        _ = await capture.stopRecording(reason: .userStopped)
    }

    func startFollowUpAfterInterruption() async {
        let previous = capture.lastInterruptedRecordingID
        await startRecording(continuationOf: previous)
    }

    private func handleFinalizedCapture(_ clip: CapturedClip) async throws {
        #if os(watchOS)
        guard let watchTransfer else { return }
        try await watchTransfer.enqueue(manifest: clip.manifest, audioURL: clip.audioURL)
        capture.cleanupDraftDirectory(clip.draftDirectoryURL)
        #else
        _ = try await repository.saveRecording(manifest: clip.manifest, audioSourceURL: clip.audioURL)
        if !DemoSeedService.shouldSeedOnLaunch {
            // Persist upload intent BEFORE deleting the draft directory so a crash never strands audio.
            await cloudSync?.recordLocalUploadIntent(id: clip.manifest.id)
        }
        capture.cleanupDraftDirectory(clip.draftDirectoryURL)
        await refreshLibrary()
        #if os(macOS)
        transcription?.scheduleDrain()
        #endif
        if !DemoSeedService.shouldSeedOnLaunch {
            #if os(iOS)
            await syncWithiOSBackgroundLease {
                await self.cloudSync?.markLocalRecordingCreated(id: clip.manifest.id)
            }
            #else
            await cloudSync?.markLocalRecordingCreated(id: clip.manifest.id)
            #endif
        }
        #endif
    }

    // MARK: - Library & Search (Mac / iPhone)

    #if !os(watchOS)
    var filteredLiveRecordings: [StoredRecording] {
        filter(liveRecordings, query: searchQuery)
    }

    var filteredTrashedRecordings: [StoredRecording] {
        filter(trashedRecordings, query: searchQuery)
    }

    func filter(_ items: [StoredRecording], query: String) -> [StoredRecording] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return items }
        return items.filter { recording in
            if AfterwordFormatters.displayTitle(for: recording.manifest).localizedCaseInsensitiveContains(needle) {
                return true
            }
            if recording.manifest.sourceDevice.displayName.localizedCaseInsensitiveContains(needle) {
                return true
            }
            return recording.transcriptsByEngine.values.contains { $0.matches(searchQuery: needle) }
        }
    }

    func refreshLibrary() async {
        do {
            let all = try await repository.listRecordings(includeTrashed: true, includeTombstones: false)
            let purging = await cloudSync?.pendingPurgeIDs() ?? []
            let visible = all.filter { !purging.contains($0.id) }
            liveRecordings = visible.filter { $0.manifest.isLive }
            trashedRecordings = visible.filter { $0.manifest.isTrashed }
            #if os(iOS)
            cachedAudioBytes = await audioCache.cachedAudioBytes(in: all)
            #else
            cachedAudioBytes = all.reduce(Int64(0)) { $0 + ($1.hasLocalAudio ? $1.manifest.audioByteCount : 0) }
            #endif
        } catch {
            log.error("Failed loading library: \(error)")
        }
    }

    /// Explicit user action after Afterword's iCloud data was deleted elsewhere: re-create the CloudKit
    /// zones and re-upload this device's library. Sync stays paused (persisted) until this is called.
    func resumeCloudSyncAfterUserPurge() async {
        await cloudSync?.resumeAfterUserPurge()
        await refreshLibrary()
    }

    @discardableResult
    func syncNow() async -> Bool {
        let succeeded = await cloudSync?.syncNow(sendOnly: false) ?? false
        await refreshLibrary()
        return succeeded
    }

    func status(for recording: StoredRecording) -> RecordingStatus {
        if transcription?.activeAttempt?.key.recordingId == recording.id {
            return .transcribing
        }
        if let failure = transcription?.failure(for: recording.id), recording.transcriptsByEngine.isEmpty {
            return failure.kind == .missingLanguageModel ? .missingLanguageModel : .transcriptionFailed
        }
        if downloadingAudioIDs.contains(recording.id) {
            return .downloadingAudio
        }
        if !recording.transcriptsByEngine.isEmpty {
            return .transcriptReady
        }
        return .waitingForMac
    }

    // MARK: - Playback & On-Demand Audio

    func playOrToggle(recording: StoredRecording, seekToMilliseconds: Int? = nil) async {
        guard !capture.isRecording else {
            bannerMessage = "Stop recording before starting playback."
            return
        }

        var target = recording
        if !target.hasLocalAudio {
            guard let downloaded = await ensureLocalAudioDownloaded(for: recording.id) else {
                return
            }
            target = downloaded
        }

        guard let audioURL = target.audioURL else { return }
        #if os(iOS)
        await audioCache.markAccessed(recordingID: target.id)
        #endif

        if let ms = seekToMilliseconds {
            playback.seek(
                toMilliseconds: ms,
                recordingID: target.id,
                audioURL: audioURL,
                knownDurationMs: target.manifest.durationMs,
                autoPlay: true
            )
        } else {
            playback.togglePlayPause(
                recordingID: target.id,
                audioURL: audioURL,
                knownDurationMs: target.manifest.durationMs
            )
        }
    }

    @discardableResult
    func ensureLocalAudioDownloaded(for recordingID: UUID) async -> StoredRecording? {
        if let existing = try? await repository.loadRecording(id: recordingID), existing.hasLocalAudio {
            return existing
        }
        guard !downloadingAudioIDs.contains(recordingID) else { return nil }
        downloadingAudioIDs.insert(recordingID)
        defer { downloadingAudioIDs.remove(recordingID) }

        do {
            guard let cloudSync else {
                bannerMessage = "Audio is stored in iCloud. Sign in to download it."
                return nil
            }
            let downloaded = try await cloudSync.downloadAudioOnDemand(recordingID: recordingID)
            #if os(iOS)
            await audioCache.markAccessed(recordingID: recordingID)
            await enforcePhoneAudioCacheLimit(additionalProtectedIDs: [recordingID])
            #endif
            await refreshLibrary()
            return downloaded
        } catch {
            bannerMessage = "Could not download audio: \(error.localizedDescription)"
            log.error("On-demand audio download failed for \(recordingID): \(error)")
            return nil
        }
    }

    #if os(iOS)
    func clearEvictableAudioCache() async {
        await enforcePhoneAudioCacheLimit(targetBytes: 0)
        await refreshLibrary()
    }

    /// Audio that must never be evicted right now: playback, the active transcription job, active speaker
    /// identification, and every queued manual retry (which waits for local audio to exist).
    private func protectedAudioIDs() -> Set<UUID> {
        var ids: Set<UUID> = []
        if let playing = playback.loadedRecordingID { ids.insert(playing) }
        if let active = transcription?.activeAttempt?.key.recordingId { ids.insert(active) }
        if let diarizing = transcription?.activeDiarizationRecordingID { ids.insert(diarizing) }
        for retry in transcription?.pendingManualRetries ?? [] {
            ids.insert(retry.key.recordingId)
        }
        return ids
    }

    private func enforcePhoneAudioCacheLimit(additionalProtectedIDs: Set<UUID> = [], targetBytes: Int64? = nil) async {
        guard let cloudSync else { return }
        let confirmed = await cloudSync.confirmedAudioUploadIDs()
        let all = (try? await repository.listRecordings(includeTrashed: true, includeTombstones: false)) ?? []
        let victims = await audioCache.evictionCandidates(
            from: all,
            confirmedCloudAudioIDs: confirmed,
            protectedIDs: protectedAudioIDs().union(additionalProtectedIDs),
            targetBytes: targetBytes
        )
        for id in victims {
            // Re-check after the awaits above: a job, retry, or playback may have claimed this audio meanwhile.
            if protectedAudioIDs().contains(id) { continue }
            if await cloudSync.isAudioUploadPending(recordingID: id) { continue }
            try? await repository.removeLocalAudio(id: id)
            await audioCache.removeTracking(recordingID: id)
            log.info("Evicted cached audio for \(id)")
        }
    }

    private func syncWithiOSBackgroundLease(_ work: @escaping @MainActor () async -> Void) async {
        let app = UIApplication.shared
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = app.beginBackgroundTask(withName: "Afterword CloudKit Upload") {
            if taskID != .invalid {
                app.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        defer {
            if taskID != .invalid {
                app.endBackgroundTask(taskID)
            }
        }
        await work()
    }
    #endif

    // MARK: - Edit, Trash, Restore, Purge

    func renameRecording(id: UUID, title: String) async {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await repository.updateTitle(id: id, title: cleaned.isEmpty ? nil : cleaned, modifiedAt: Date())
            await refreshLibrary()
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.markManifestUpdated(id: id)
            }
        } catch {
            bannerMessage = "Could not rename recording: \(error.localizedDescription)"
        }
    }

    func trashRecording(id: UUID) async {
        playback.stopIfPlaying(recordingID: id)
        do {
            // Persist Trash state BEFORE cancelling the transcription queue so the drain loop can never pick it up again.
            _ = try await repository.trashRecording(id: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
            await refreshLibrary()
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.markManifestUpdated(id: id)
            }
        } catch {
            bannerMessage = "Could not move recording to Trash: \(error.localizedDescription)"
        }
    }

    func restoreRecording(id: UUID) async {
        do {
            _ = try await repository.restoreRecording(id: id)
            await refreshLibrary()
            #if os(macOS)
            transcription?.scheduleDrain()
            #endif
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.markManifestUpdated(id: id)
            }
        } catch {
            bannerMessage = "Could not restore recording: \(error.localizedDescription)"
        }
    }

    func deletePermanently(id: UUID, isAutoExpiry: Bool = false) async {
        playback.stopIfPlaying(recordingID: id)
        if DemoSeedService.shouldSeedOnLaunch || cloudSync == nil {
            _ = try? await repository.purgeToTombstone(id: id)
            await transcription?.handleRecordingRemoved(recordingID: id)
            await refreshLibrary()
            return
        }
        // For explicit user Delete Now, ensure locally trashed first (never bump trashedModifiedAt for auto-expiry!).
        if !isAutoExpiry {
            _ = try? await repository.trashRecording(id: id)
        }
        await transcription?.handleRecordingRemoved(recordingID: id)
        // Ordered purge: confirms `deletedAt` on server BEFORE deleting AudioFile/Transcripts and local files.
        await cloudSync?.requestPermanentPurge(recordingID: id, isAutoExpiry: isAutoExpiry)
        await refreshLibrary()
    }

    func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = text
        #endif
    }

    /// Imports an external audio file (`.aac`, `.m4a`, `.caf`, `.wav`, `.mp3`, etc.) into Afterword
    /// and queues it for sync and (if auto-transcribe is enabled on Mac) transcription.
    @discardableResult
    func importAudioFile(from sourceURL: URL, titleOverride: String? = nil) async -> UUID? {
        do {
            return try await importAudioFileOrThrow(from: sourceURL, titleOverride: titleOverride)
        } catch {
            bannerMessage = "Import failed: \(error.localizedDescription)"
            log.error("Audio import failed for \(sourceURL.lastPathComponent): \(error)")
            return nil
        }
    }

    private func importAudioFileOrThrow(from sourceURL: URL, titleOverride: String?) async throws -> UUID {
        isImportingAudio = true
        defer { isImportingAudio = false }
        let targetDevice = device
        do {
            let prepared = try await AudioImportService.prepareImport(
                from: sourceURL,
                device: targetDevice,
                titleOverride: titleOverride
            )
            defer { try? FileManager.default.removeItem(at: prepared.tempDirectoryURL) }

            _ = try await repository.saveRecording(manifest: prepared.manifest, audioSourceURL: prepared.audioURL)
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.recordLocalUploadIntent(id: prepared.manifest.id)
            }
            await refreshLibrary()
            #if os(macOS)
            transcription?.scheduleDrain()
            #endif
            if !DemoSeedService.shouldSeedOnLaunch {
                #if os(iOS)
                await syncWithiOSBackgroundLease {
                    await self.cloudSync?.markLocalRecordingCreated(id: prepared.manifest.id)
                }
                #else
                await cloudSync?.markLocalRecordingCreated(id: prepared.manifest.id)
                #endif
            }
            log.info("Imported audio file '\(sourceURL.lastPathComponent)' as \(prepared.manifest.id)")
            return prepared.manifest.id
        }
    }

    /// Runs local on-device transcription on Mac or iPhone (automatically downloading audio from iCloud first if needed).
    func requestRetranscription(
        recordingID: UUID,
        engineID: String,
        localeIdentifier: String? = nil,
        denoiseOverride: Bool? = nil,
        diarizeOverride: Bool? = nil
    ) async {
        if let local = try? await repository.loadRecording(id: recordingID), !local.hasLocalAudio {
            guard await ensureLocalAudioDownloaded(for: recordingID) != nil else {
                return
            }
        }
        await transcription?.requestManualTranscription(
            recordingID: recordingID,
            engineID: engineID,
            localeIdentifier: localeIdentifier,
            denoiseOverride: denoiseOverride,
            diarizeOverride: diarizeOverride
        )
    }

    /// Runs on-device speaker identification on an existing transcript (downloading audio on demand first).
    func identifySpeakers(recordingID: UUID, engineID: String) async {
        guard let transcription else { return }
        guard await ensureLocalAudioDownloaded(for: recordingID) != nil else {
            if bannerMessage == nil {
                bannerMessage = "Audio for this recording isn't available on this device yet."
            }
            return
        }
        do {
            guard let latest = try await repository.loadRecording(id: recordingID),
                  !latest.manifest.isTombstoned,
                  let audioURL = latest.audioURL,
                  let transcript = latest.transcriptsByEngine[engineID] else {
                bannerMessage = "Could not find that transcript to identify speakers."
                return
            }
            _ = try await transcription.identifySpeakers(
                recordingID: recordingID,
                engineID: engineID,
                audioURL: audioURL,
                existingTranscript: transcript
            )
            await refreshLibrary()
        } catch is CancellationError {
            log.info("Speaker identification cancelled for \(recordingID)")
        } catch {
            bannerMessage = "Speaker identification failed: \(error.localizedDescription)"
            log.error("Speaker identification failed for \(recordingID): \(error)")
            await refreshLibrary()
        }
    }

    /// Renames (or resets with `nil`) a diarized speaker label on one transcript and syncs it.
    func renameSpeaker(recordingID: UUID, engineID: String, rawSpeaker: String, newName: String?) async {
        do {
            guard let recording = try await repository.loadRecording(id: recordingID),
                  !recording.manifest.isTombstoned,
                  let transcript = recording.transcriptsByEngine[engineID] else {
                bannerMessage = "Could not find that transcript to rename the speaker."
                return
            }
            // `renamingSpeaker` bumps `completedAt` monotonically so CloudKit's newest-wins merge keeps the rename.
            let updated = transcript.renamingSpeaker(rawSpeaker, to: newName)
            try await repository.saveTranscript(updated, allowTrashed: recording.manifest.isTrashed)
            await refreshLibrary()
            if !DemoSeedService.shouldSeedOnLaunch {
                await cloudSync?.markTranscriptCreated(recordingID: recordingID, engineID: updated.engine)
            }
        } catch {
            bannerMessage = "Could not rename speaker: \(error.localizedDescription)"
            log.error("Speaker rename failed for \(recordingID): \(error)")
        }
    }

    #if os(iOS)
    /// Imports files staged by the Share Extension in the App Group inbox. A staged item is removed only
    /// after a successful import, or when the file itself is unreadable (it would fail forever).
    /// Transient failures (disk full, I/O) keep the item for the next launch/activation.
    func ingestSharedInboxIfNeeded() async {
        guard !isIngestingSharedInbox else { return }
        isIngestingSharedInbox = true
        defer { isIngestingSharedInbox = false }

        let pending = SharedInboxService.pendingImports()
        guard !pending.isEmpty else { return }
        log.info("Importing \(pending.count) item(s) from the shared inbox")
        var imported = 0
        for item in pending {
            do {
                _ = try await importAudioFileOrThrow(from: item.fileURL, titleOverride: item.item.suggestedTitle)
                SharedInboxService.removeStagedItem(item)
                imported += 1
            } catch let error as AudioImportService.ImportError {
                SharedInboxService.removeStagedItem(item)
                bannerMessage = "Couldn't import shared file \"\(item.item.filename)\": \(error.localizedDescription)"
                log.error("Discarded unreadable shared inbox item \(item.item.id): \(error)")
            } catch {
                bannerMessage = "Import failed: \(error.localizedDescription)"
                log.error("Keeping shared inbox item \(item.item.id) for retry after error: \(error)")
            }
        }
        if imported > 0 {
            log.info("Imported \(imported) shared inbox item(s)")
        }
    }

    func handleIncomingURL(_ url: URL) async {
        guard url.scheme?.lowercased() == "afterword" else { return }
        if url.host?.lowercased() == "import-shared" {
            startServices()
            await ingestSharedInboxIfNeeded()
        } else {
            log.info("Ignoring unsupported Afterword URL \(url.absoluteString)")
        }
    }
    #endif

    #if os(macOS)
    func setAutoTranscribeOnThisMac(_ enabled: Bool) {
        settings.autoTranscribeOnThisMac = enabled
        if enabled {
            transcription?.scheduleDrain()
        }
    }

    private func purgeExpiredTrashIfNeeded() async {
        guard settings.autoTranscribeOnThisMac, !isPurgingExpiredTrash else { return }
        isPurgingExpiredTrash = true
        defer { isPurgingExpiredTrash = false }
        UserDefaults.standard.set(Date(), forKey: Self.lastTrashPurgeKey)
        guard let expired = try? await repository.expiredTrashedRecordings() else { return }
        for item in expired {
            log.info("Auto-purging 30-day expired recording \(item.id)")
            await deletePermanently(id: item.id, isAutoExpiry: true)
        }
    }

    /// Hub-only, at most once per 24 h, and only right after a live CloudKit fetch so a restore made on
    /// another device is seen before auto-expiry runs.
    private func purgeExpiredTrashIfDue(requireFreshSync: Bool) async {
        guard settings.autoTranscribeOnThisMac, !DemoSeedService.shouldSeedOnLaunch, !isPurgingExpiredTrash else { return }
        if let last = UserDefaults.standard.object(forKey: Self.lastTrashPurgeKey) as? Date,
           Date().timeIntervalSince(last) < 24 * 3_600 {
            return
        }
        if requireFreshSync {
            guard await syncNow() else { return }
        }
        await purgeExpiredTrashIfNeeded()
    }
    #endif
    #endif

    func dismissBanner() {
        bannerMessage = nil
    }
}
