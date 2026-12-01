#if os(iOS) || os(watchOS)
import AfterwordCore
import Combine
import Foundation
import os
import WatchConnectivity
#if os(iOS)
import UIKit
#endif

/// Hardened WatchConnectivity bridge for both Apple Watch (outbox -> transferFile -> receipt -> reclaim)
/// and iPhone (synchronous takeFile in didReceive -> SHA-256 + ingest ledger -> transferUserInfo receipt).
@MainActor
final class WatchTransferService: NSObject, ObservableObject, WCSessionDelegate {
    private let session = WCSession.default
    private let log: AppLog

    @Published private(set) var isActivated = false
    @Published private(set) var isCompanionReachable = false
    /// Delegate callbacks whose work hasn't finished yet. Incremented synchronously inside the nonisolated
    /// callback (before any hop to the main actor), so a background wake never ends mid-receipt.
    private nonisolated let pendingCallbackWork = OSAllocatedUnfairLock(initialState: 0)

    #if os(watchOS)
    @Published private(set) var outboxItems: [WatchOutboxItem] = []
    private let outbox: WatchOutbox
    private var flushing = false
    private var needsFlush = false
    private var needsReconciliation = true

    init(rootURL: URL, log: AppLog) throws {
        self.outbox = try WatchOutbox(directoryURL: rootURL.appendingPathComponent("WatchOutbox", isDirectory: true))
        self.log = log
        super.init()
    }

    func loadOutboxSnapshot() async {
        outboxItems = await outbox.allItems()
    }

    func enqueue(manifest: RecordingManifest, audioURL: URL) async throws {
        _ = try await outbox.enqueue(manifest: manifest, stagedAudioURL: audioURL, removeStagedSource: true)
        await loadOutboxSnapshot()
        log.info("Watch outbox saved \(manifest.id) (\(manifest.audioByteCount) bytes)")
        await resume()
    }

    /// Seeds demo items into the Watch outbox for Simulator UI inspection when `--seed-demo` is passed.
    func seedDemoOutboxIfEmpty() async {
        let existing = await outbox.allItems()
        guard existing.isEmpty else {
            outboxItems = existing
            return
        }
        let now = Date()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordWatchDemo-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let samples: [(String, TimeInterval, Int, WatchOutboxItem.DeliveryState)] = [
            ("Morning walk idea", -420, 48_000, .savedOnWatch),
            ("Coffee shop reminder", -3_600, 92_000, .delivered),
            ("Project kickoff notes", -14_400, 185_000, .reclaimed)
        ]

        for (index, sample) in samples.enumerated() {
            let fileURL = tempDir.appendingPathComponent("demo-\(index).aac")
            let data = Data(repeating: UInt8(0x30 + index), count: 512)
            try? data.write(to: fileURL)
            let digest = AudioDigest.sha256Hex(data: data)
            let manifest = RecordingManifest(
                id: UUID(),
                createdAt: now.addingTimeInterval(sample.1),
                sourceDevice: .appleWatch,
                audioFilename: AudioCaptureConfiguration.adtsAACFilename,
                durationMs: sample.2,
                audioByteCount: Int64(data.count),
                audioSHA256: digest,
                localeIdentifier: Locale.current.identifier,
                endReason: .userStopped,
                title: sample.0
            )
            if let _ = try? await outbox.enqueue(manifest: manifest, stagedAudioURL: fileURL, removeStagedSource: false, now: manifest.createdAt) {
                switch sample.3 {
                case .delivered:
                    try? await outbox.markTransferQueued(id: manifest.id, now: now.addingTimeInterval(sample.1 + 5))
                    try? await outbox.markTransferFinished(id: manifest.id, succeeded: true, now: now.addingTimeInterval(sample.1 + 15))
                case .reclaimed:
                    let ack = WatchTransferAck(recordingId: manifest.id, audioSHA256: digest, receivedAt: now.addingTimeInterval(sample.1 + 20))
                    _ = try? await outbox.applyAcknowledgment(ack, reclaimAudioImmediately: true, now: now.addingTimeInterval(sample.1 + 21))
                default:
                    break
                }
            }
        }
        await loadOutboxSnapshot()
    }

    func resume() async {
        await loadOutboxSnapshot()
        guard session.activationState == .activated else { return }
        needsFlush = true
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }

        while needsFlush {
            needsFlush = false
            if needsReconciliation {
                // Let `didFinish` callbacks for transfers that completed while suspended arrive (and finish
                // persisting) first, so reconciliation doesn't mistake a delivered transfer for a lost one.
                await waitForPendingSessionContent(maxSeconds: 3)
            }
            // Snapshot outstanding transfers only after those callbacks have settled.
            let outstanding = Set(session.outstandingFileTransfers.compactMap {
                $0.file.metadata.flatMap(WatchTransferMetadata.init(propertyListDictionary:))?.manifest.id
            })
            do {
                let queued: [WatchOutboxItem]
                if needsReconciliation {
                    queued = try await outbox.reconcileOnLaunch(outstandingTransferRecordingIDs: outstanding)
                    needsReconciliation = false
                } else {
                    queued = await outbox.itemsNeedingTransfer(outstandingTransferRecordingIDs: outstanding)
                }
                await loadOutboxSnapshot()
                guard session.isCompanionAppInstalled else { return }

                for item in queued {
                    let audio = await outbox.audioURL(for: item)
                    guard FileManager.default.fileExists(atPath: audio.path) else { continue }
                    let metadata = try WatchTransferMetadata(manifest: item.manifest).toPropertyListDictionary()
                    try await outbox.markTransferQueued(id: item.id)
                    guard let current = await outbox.item(for: item.id), !current.isConfirmed else { continue }
                    session.transferFile(audio, metadata: metadata)
                    log.info("Watch queued transferFile for \(item.id)")
                }
                await loadOutboxSnapshot()
            } catch {
                log.error("Watch outbox sync error: \(error)")
            }
        }
    }

    func waitForBackgroundDelivery() async {
        let deadline = ContinuousClock.now + .seconds(15)
        var quiet = false
        while !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(150))
            let pendingWork = pendingCallbackWork.withLock { $0 }
            let idle = session.activationState == .activated && !session.hasContentPending && pendingWork == 0
            if idle && quiet { return }
            quiet = idle
        }
    }

    private func waitForPendingSessionContent(maxSeconds: Double) async {
        let deadline = ContinuousClock.now + .milliseconds(Int(maxSeconds * 1_000))
        while ContinuousClock.now < deadline && !Task.isCancelled {
            let pendingWork = pendingCallbackWork.withLock { $0 }
            guard session.hasContentPending || pendingWork > 0 else { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        guard let fields = fileTransfer.file.metadata,
              let metadata = WatchTransferMetadata(propertyListDictionary: fields) else { return }
        let id = metadata.manifest.id
        let failure = error.map(String.init(describing:))
        pendingCallbackWork.withLock { $0 += 1 }
        Task { @MainActor in
            defer { pendingCallbackWork.withLock { $0 -= 1 } }
            do {
                try await outbox.markTransferFinished(id: id, succeeded: failure == nil)
                await loadOutboxSnapshot()
                log.info("Watch transfer finished \(id): \(failure ?? "delivered; awaiting phone receipt")")
            } catch {
                log.error("Failed persisting Watch delivery state for \(id): \(error)")
            }
            if failure != nil {
                // A failed transfer is back to "saved on Watch"; queue it again right away.
                await resume()
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let ack = WatchTransferAck(userInfo: userInfo) else { return }
        pendingCallbackWork.withLock { $0 += 1 }
        Task { @MainActor in
            defer { pendingCallbackWork.withLock { $0 -= 1 } }
            do {
                if try await outbox.applyAcknowledgment(ack) {
                    try? await outbox.pruneReclaimedHistory(keepingLatest: 50)
                    await loadOutboxSnapshot()
                    log.info("Watch persisted receipt and reclaimed local audio for \(ack.recordingId)")
                }
            } catch {
                log.error("Watch receipt handling error for \(ack.recordingId): \(error)")
            }
        }
    }

    nonisolated func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
        Task { @MainActor in await resume() }
    }
    #else
    private let inbox: WatchInboxHandler
    private let intakeDirectory: URL
    private let intakeStagingDirectory: URL
    private let persistUploadIntent: @MainActor (UUID) async -> Void
    private let onIngestedRecording: @MainActor ([UUID]) async -> Void
    private var draining = false
    private var needsDrain = false

    /// - `persistUploadIntent`: durably records that a newly stored recording's audio must be uploaded; called
    ///   before its intake folder is removed, so a crash can never strand audio that isn't queued anywhere.
    /// - `onIngestedRecording`: refresh/sync after a drain pass, called outside the drain lock.
    init(
        repository: FileRecordingRepository,
        rootURL: URL,
        log: AppLog,
        persistUploadIntent: @escaping @MainActor (UUID) async -> Void,
        onIngestedRecording: @escaping @MainActor ([UUID]) async -> Void
    ) throws {
        self.inbox = try WatchInboxHandler(
            repository: repository,
            ledgerFileURL: rootURL.appendingPathComponent("WatchIngestLedger.json")
        )
        self.intakeDirectory = rootURL.appendingPathComponent("WatchIntake", isDirectory: true)
        self.intakeStagingDirectory = rootURL.appendingPathComponent("WatchIntakeStaging", isDirectory: true)
        self.log = log
        self.persistUploadIntent = persistUploadIntent
        self.onIngestedRecording = onIngestedRecording
        super.init()
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let fields = file.metadata,
              let metadata = WatchTransferMetadata(propertyListDictionary: fields) else {
            log.warning("iPhone rejected Watch file with invalid metadata")
            return
        }
        // Invariant: synchronously take file ownership BEFORE returning from didReceive.
        do {
            try Self.takeFileSynchronously(
                file.fileURL,
                manifest: metadata.manifest,
                into: intakeDirectory,
                stagingDirectory: intakeStagingDirectory
            )
            log.info("iPhone took durable ownership of Watch file \(metadata.manifest.id)")
            Task { @MainActor in await resume() }
        } catch {
            log.error("iPhone failed taking Watch file \(metadata.manifest.id): \(error)")
        }
    }

    /// Builds the intake folder (audio first, then manifest) in a staging area and publishes it into
    /// `WatchIntake/` with a single rename, so the drain loop never sees a half-written folder.
    nonisolated static func takeFileSynchronously(
        _ file: URL,
        manifest: RecordingManifest,
        into intakeDirectory: URL,
        stagingDirectory: URL
    ) throws {
        let name = UUID().uuidString
        let staged = stagingDirectory.appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try fm.createDirectory(at: intakeDirectory, withIntermediateDirectories: true)
        do {
            try fm.moveItem(at: file, to: staged.appendingPathComponent("audio"))
            let encoded = try AfterwordJSONCoding.makeEncoder().encode(manifest)
            try encoded.write(to: staged.appendingPathComponent("manifest.json"), options: .atomic)
            try fm.moveItem(at: staged, to: intakeDirectory.appendingPathComponent(name, isDirectory: true))
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    /// Removes staging leftovers from a crash mid-publish (only once they're clearly abandoned).
    private func sweepAbandonedIntakeStaging(olderThan age: TimeInterval = 60) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(
            at: intakeStagingDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        let cutoff = Date().addingTimeInterval(-age)
        for entry in entries {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modified < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }

    func resume() async {
        guard session.activationState == .activated else { return }
        needsDrain = true
        guard !draining else { return }
        draining = true

        let application = UIApplication.shared
        var backgroundTaskID = UIBackgroundTaskIdentifier.invalid
        backgroundTaskID = application.beginBackgroundTask(withName: "Afterword Watch Intake") {
            if backgroundTaskID != .invalid {
                application.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }
        var ingestedIDs: [UUID] = []
        defer {
            if backgroundTaskID != .invalid {
                application.endBackgroundTask(backgroundTaskID)
            }
            draining = false
        }

        sweepAbandonedIntakeStaging()
        while needsDrain {
            needsDrain = false
            let fm = FileManager.default
            let entries = (try? fm.contentsOfDirectory(at: intakeDirectory, includingPropertiesForKeys: nil)) ?? []

            for directory in entries {
                let audioURL = directory.appendingPathComponent("audio")
                guard fm.fileExists(atPath: audioURL.path) else {
                    // Only possible for folders left by older builds; published folders always contain audio.
                    let modified = (try? directory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    if modified < Date().addingTimeInterval(-60) {
                        try? fm.removeItem(at: directory)
                    }
                    continue
                }
                guard session.activationState == .activated else { break }
                do {
                    let manifestData = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
                    let manifest = try AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: manifestData)
                    let outcome = try await inbox.commitTakenFile(
                        durableFileURL: audioURL,
                        metadata: WatchTransferMetadata(manifest: manifest)
                    )
                    let storedNewAudio = outcome.disposition == .committedNew
                        || outcome.disposition == .attachedToExistingRecording
                    if storedNewAudio {
                        // Durable upload intent first: once the intake folder is gone it is the only record.
                        await persistUploadIntent(manifest.id)
                    }
                    guard session.activationState == .activated else { break }
                    // Invariant: receipt is sent ONLY after audio + permanent ledger commit succeeded.
                    session.transferUserInfo(outcome.acknowledgment.toUserInfo())
                    try fm.removeItem(at: directory)
                    if storedNewAudio {
                        ingestedIDs.append(manifest.id)
                    }
                    log.info("iPhone committed Watch file \(manifest.id) (\(outcome.disposition.rawValue)); receipt queued")
                } catch let error as WatchInboxError {
                    log.warning("iPhone rejected Watch file without receipt: \(error)")
                    try? fm.removeItem(at: directory)
                } catch let error as DecodingError {
                    log.error("iPhone discarded unreadable Watch intake metadata: \(error)")
                    try? fm.removeItem(at: directory)
                } catch let error as RecordingRepositoryError {
                    log.error("iPhone discarded Watch file the library refused: \(error)")
                    try? fm.removeItem(at: directory)
                } catch {
                    log.warning("iPhone retained Watch intake entry for retry: \(error)")
                }
            }
        }

        // Sync outside the drain lock so a slow CloudKit pass never blocks the next delivery.
        if !ingestedIDs.isEmpty {
            let ids = ingestedIDs
            Task { @MainActor [weak self] in
                await self?.onIngestedRecording(ids)
            }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in self.session.activate() }
    }
    #endif

    func activate() {
        guard WCSession.isSupported() else { return }
        session.delegate = self
        session.activate()
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let reachable = session.isReachable
        let errorMessage = error?.localizedDescription
        Task { @MainActor in
            self.isActivated = (state == .activated)
            self.isCompanionReachable = reachable
            if let errorMessage {
                self.log.warning("WCSession activation failed: \(errorMessage)")
            } else if state == .activated {
                self.log.info("WCSession activated")
                await self.resume()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isCompanionReachable = reachable
            await self.resume()
        }
    }
}
#endif
