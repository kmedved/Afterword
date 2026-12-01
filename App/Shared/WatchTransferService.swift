#if os(iOS) || os(watchOS)
import AfterwordCore
import Combine
import Foundation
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

    #if os(watchOS)
    @Published private(set) var outboxItems: [WatchOutboxItem] = []
    private let outbox: WatchOutbox
    private var flushing = false
    private var needsFlush = false
    private var needsReconciliation = true
    private var receiptsInProgress = 0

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
            let idle = session.activationState == .activated && !session.hasContentPending && receiptsInProgress == 0
            if idle && quiet { return }
            quiet = idle
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        guard let fields = fileTransfer.file.metadata,
              let metadata = WatchTransferMetadata(propertyListDictionary: fields) else { return }
        let id = metadata.manifest.id
        let failure = error.map(String.init(describing:))
        Task { @MainActor in
            do {
                try await outbox.markTransferFinished(id: id, succeeded: failure == nil)
                await loadOutboxSnapshot()
                log.info("Watch transfer finished \(id): \(failure ?? "delivered; awaiting phone receipt")")
            } catch {
                log.error("Failed persisting Watch delivery state for \(id): \(error)")
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let ack = WatchTransferAck(userInfo: userInfo) else { return }
        Task { @MainActor in
            receiptsInProgress += 1
            defer { receiptsInProgress -= 1 }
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
    private let onIngestedRecording: @MainActor (UUID) async -> Void
    private var draining = false
    private var needsDrain = false

    init(
        repository: FileRecordingRepository,
        rootURL: URL,
        log: AppLog,
        onIngestedRecording: @escaping @MainActor (UUID) async -> Void
    ) throws {
        self.inbox = try WatchInboxHandler(
            repository: repository,
            ledgerFileURL: rootURL.appendingPathComponent("WatchIngestLedger.json")
        )
        self.intakeDirectory = rootURL.appendingPathComponent("WatchIntake", isDirectory: true)
        self.log = log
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
            try Self.takeFileSynchronously(file.fileURL, manifest: metadata.manifest, into: intakeDirectory)
            log.info("iPhone took durable ownership of Watch file \(metadata.manifest.id)")
            Task { @MainActor in await resume() }
        } catch {
            log.error("iPhone failed taking Watch file \(metadata.manifest.id): \(error)")
        }
    }

    nonisolated static func takeFileSynchronously(_ file: URL, manifest: RecordingManifest, into intakeDirectory: URL) throws {
        let directory = intakeDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let encoded = try AfterwordJSONCoding.makeEncoder().encode(manifest)
            try encoded.write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
            try fm.moveItem(at: file, to: directory.appendingPathComponent("audio"))
        } catch {
            try? fm.removeItem(at: directory)
            throw error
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
        defer {
            if backgroundTaskID != .invalid {
                application.endBackgroundTask(backgroundTaskID)
            }
            draining = false
        }

        while needsDrain {
            needsDrain = false
            let fm = FileManager.default
            let entries = (try? fm.contentsOfDirectory(at: intakeDirectory, includingPropertiesForKeys: nil)) ?? []
            var ingestedIDs: [UUID] = []

            for directory in entries {
                let audioURL = directory.appendingPathComponent("audio")
                guard fm.fileExists(atPath: audioURL.path) else {
                    // Clean up incomplete intake directory left by a crash between manifest write and audio move.
                    try? fm.removeItem(at: directory)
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
                    guard session.activationState == .activated else { break }
                    // Invariant: receipt is sent ONLY after audio + permanent ledger commit succeeded.
                    session.transferUserInfo(outcome.acknowledgment.toUserInfo())
                    try fm.removeItem(at: directory)
                    ingestedIDs.append(manifest.id)
                    log.info("iPhone committed Watch file \(manifest.id) (\(outcome.disposition.rawValue)); receipt queued")
                } catch let error as WatchInboxError {
                    log.warning("iPhone rejected Watch file without receipt: \(error)")
                    try? fm.removeItem(at: directory)
                } catch {
                    log.warning("iPhone retained Watch intake entry for retry: \(error)")
                }
            }

            for id in ingestedIDs {
                await onIngestedRecording(id)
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
        }
    }
}
#endif
