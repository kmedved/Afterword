import Foundation
import Testing
@testable import AfterwordCore

@Suite("Watch Outbox and iPhone Intake Ledger")
struct WatchSyncTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AfterwordWatchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Versioned JSON WatchTransferMetadata and digest-bound WatchTransferAck round-trip")
    func transferMetadataAndAckRoundTrip() throws {
        let id = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_796_060_123.25)
        let digest = AudioDigest.sha256Hex(data: Data("watch-audio".utf8))
        let manifest = RecordingManifest(
            id: id,
            createdAt: createdAt,
            sourceDevice: .appleWatch,
            audioFilename: "audio.aac",
            durationMs: 145_000,
            audioByteCount: 870_000,
            audioSHA256: digest,
            localeIdentifier: "en_US",
            endReason: .interrupted
        )

        let plist = try WatchTransferMetadata(manifest: manifest).toPropertyListDictionary()
        let decoded = WatchTransferMetadata(propertyListDictionary: plist)
        #expect(decoded?.manifest == manifest)

        let ack = WatchTransferAck(recordingId: id, audioSHA256: digest, receivedAt: createdAt)
        let decodedAck = WatchTransferAck(userInfo: ack.toUserInfo())
        #expect(decodedAck?.recordingId == id)
        #expect(decodedAck?.audioSHA256 == digest)
    }

    @Test("WatchOutbox delivered state prevents re-send storms and persists confirmation before audio reclaim")
    func watchOutboxDeliveredAndConfirmBeforeReclaim() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let outboxDir = root.appendingPathComponent("outbox", isDirectory: true)
        let stagedAudio = root.appendingPathComponent("staged.aac")
        let audioData = Data(repeating: 0x33, count: 1_500)
        try audioData.write(to: stagedAudio)
        let digest = AudioDigest.sha256Hex(data: audioData)

        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_796_061_000)
        let manifest = RecordingManifest(
            id: id,
            createdAt: t0,
            sourceDevice: .appleWatch,
            audioFilename: "audio.aac",
            durationMs: 25_000,
            audioByteCount: Int64(audioData.count),
            audioSHA256: digest
        )

        let outbox1 = try WatchOutbox(directoryURL: outboxDir, unconfirmedResendInterval: 3_600)
        let item = try await outbox1.enqueue(manifest: manifest, stagedAudioURL: stagedAudio, now: t0)
        #expect(item.deliveryState == .savedOnWatch)
        #expect(!FileManager.default.fileExists(atPath: stagedAudio.path))

        try await outbox1.markTransferQueued(id: id, now: t0.addingTimeInterval(5))
        try await outbox1.markTransferFinished(id: id, succeeded: true, now: t0.addingTimeInterval(10))

        // Relaunch shortly after delivery: must NOT trigger a re-send storm while awaiting receipt
        let outbox2 = try WatchOutbox(directoryURL: outboxDir, unconfirmedResendInterval: 3_600)
        let immediateResend = try await outbox2.reconcileOnLaunch(
            outstandingTransferRecordingIDs: [],
            now: t0.addingTimeInterval(600)
        )
        #expect(immediateResend.isEmpty)
        #expect(await outbox2.item(for: id)?.deliveryState == .delivered)

        // After the backoff window elapses with no receipt, it becomes eligible for re-send
        let delayedResend = await outbox2.itemsNeedingTransfer(
            outstandingTransferRecordingIDs: [],
            now: t0.addingTimeInterval(4_000)
        )
        #expect(delayedResend.map(\.id) == [id])

        // Wrong SHA-256 ack is ignored and keeps audio intact
        let wrongAck = WatchTransferAck(recordingId: id, audioSHA256: AudioDigest.sha256Hex(data: Data("wrong".utf8)))
        let appliedWrong = try await outbox2.applyAcknowledgment(wrongAck)
        #expect(!appliedWrong)
        let outboxAudioPath = await outbox2.audioURL(for: item).path
        #expect(FileManager.default.fileExists(atPath: outboxAudioPath))

        let validAck = WatchTransferAck(recordingId: id, audioSHA256: digest, receivedAt: t0.addingTimeInterval(4_100))
        let index = outboxDir.appendingPathComponent("outbox.json")
        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            _ = try await outbox2.applyAcknowledgment(validAck)
        }
        _ = try await outbox2.reconcileOnLaunch(outstandingTransferRecordingIDs: [])
        #expect(await outbox2.item(for: id)?.deliveryState == .delivered)
        #expect(FileManager.default.fileExists(atPath: outboxAudioPath))
        try FileManager.default.removeItem(at: index)

        // Simulate crash between persisting confirmation and deleting audio
        let applied = try await outbox2.applyAcknowledgment(validAck, reclaimAudioImmediately: false)
        #expect(applied)
        #expect(await outbox2.item(for: id)?.deliveryState == .confirmedByPhone)
        #expect(FileManager.default.fileExists(atPath: outboxAudioPath))

        // Next launch finishes pending reclaim cleanly
        let outbox3 = try WatchOutbox(directoryURL: outboxDir, unconfirmedResendInterval: 3_600)
        _ = try await outbox3.reconcileOnLaunch(outstandingTransferRecordingIDs: [], now: t0.addingTimeInterval(4_200))
        #expect(await outbox3.item(for: id)?.deliveryState == .reclaimed)
        #expect(!FileManager.default.fileExists(atPath: outboxAudioPath))
    }

    @Test("A metadata-only Watch recording receives a receipt only after audio and ledger writes")
    func watchInboxCompletesMetadataOnlyRecording() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root.appendingPathComponent("library"))
        let ledger = root.appendingPathComponent("ledger.json")
        let inbox = try WatchInboxHandler(repository: repo, ledgerFileURL: ledger)
        let audio = Data(repeating: 0x2A, count: 128)
        let source = root.appendingPathComponent("taken.aac")
        try audio.write(to: source)
        let manifest = RecordingManifest(
            id: UUID(), createdAt: Date(), sourceDevice: .appleWatch, audioFilename: "audio.aac",
            durationMs: 1_000, audioByteCount: Int64(audio.count), audioSHA256: AudioDigest.sha256Hex(data: audio)
        )
        try await repo.saveManifestOnly(manifest)
        let metadata = WatchTransferMetadata(manifest: manifest)

        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            _ = try await inbox.commitTakenFile(durableFileURL: source, metadata: metadata)
        }
        #expect(await inbox.ledgerEntry(for: manifest.id) == nil)
        #expect(try await repo.loadRecording(id: manifest.id)?.hasLocalAudio == true)
        try FileManager.default.removeItem(at: ledger)

        let outcome = try await inbox.commitTakenFile(durableFileURL: source, metadata: metadata)
        #expect(outcome.acknowledgment.audioSHA256 == manifest.audioSHA256)
        // The retry still reports the audio the first attempt stored, so the iPhone records its upload.
        #expect(outcome.disposition == .attachedToExistingRecording)
        let reopened = try WatchInboxHandler(repository: repo, ledgerFileURL: ledger)
        #expect(await reopened.ledgerEntry(for: manifest.id)?.audioSHA256 == manifest.audioSHA256)
    }

    @Test("A retry after a new Watch recording was saved but its ledger write failed reports it as new")
    func watchInboxRetryAfterLedgerFailureReportsNew() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root.appendingPathComponent("library"))
        let ledger = root.appendingPathComponent("ledger.json")
        let inbox = try WatchInboxHandler(repository: repo, ledgerFileURL: ledger)
        let audio = Data(repeating: 0x3B, count: 128)
        let source = root.appendingPathComponent("taken.aac")
        try audio.write(to: source)
        let manifest = RecordingManifest(
            id: UUID(), createdAt: Date(), sourceDevice: .appleWatch, audioFilename: "audio.aac",
            durationMs: 1_000, audioByteCount: Int64(audio.count), audioSHA256: AudioDigest.sha256Hex(data: audio)
        )
        let metadata = WatchTransferMetadata(manifest: manifest)

        try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            _ = try await inbox.commitTakenFile(durableFileURL: source, metadata: metadata)
        }
        #expect(try await repo.loadRecording(id: manifest.id)?.hasLocalAudio == true)
        try FileManager.default.removeItem(at: ledger)

        let retry = try await inbox.commitTakenFile(durableFileURL: source, metadata: metadata)
        #expect(retry.disposition == .committedNew)
        #expect(await inbox.ledgerEntry(for: manifest.id) != nil)

        // Once ledgered, a later delivery is a true duplicate.
        let duplicate = try await inbox.commitTakenFile(durableFileURL: source, metadata: metadata)
        #expect(duplicate.disposition == .deduplicatedMatchingDigest)
    }

    @Test("WatchInboxHandler refuses corrupt audio, deduplicates matching retries, and blocks resurrection after purge")
    func watchInboxIntegrityAndLedger() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let repo = FileRecordingRepository(rootURL: root.appendingPathComponent("library", isDirectory: true))
        let inbox = try WatchInboxHandler(
            repository: repo,
            ledgerFileURL: root.appendingPathComponent("ingest-ledger.json")
        )

        let audioBytes = Data(repeating: 0x7F, count: 4_096)
        let digest = AudioDigest.sha256Hex(data: audioBytes)
        let durableFile = root.appendingPathComponent("taken.aac")
        try audioBytes.write(to: durableFile)

        let id = UUID()
        let manifest = RecordingManifest(
            id: id,
            createdAt: Date(),
            sourceDevice: .appleWatch,
            audioFilename: "audio.aac",
            durationMs: 30_000,
            audioByteCount: Int64(audioBytes.count),
            audioSHA256: digest
        )
        let metadata = WatchTransferMetadata(manifest: manifest)

        // Corrupt received bytes MUST throw and emit NO receipt
        let corruptFile = root.appendingPathComponent("corrupt.aac")
        try Data(repeating: 0x00, count: 4_096).write(to: corruptFile)
        await #expect(throws: WatchInboxError.self) {
            _ = try await inbox.commitTakenFile(durableFileURL: corruptFile, metadata: metadata)
        }
        #expect(await inbox.ledgerEntry(for: id) == nil)

        // Valid commit succeeds and writes permanent ingest ledger
        let first = try await inbox.commitTakenFile(durableFileURL: durableFile, metadata: metadata)
        #expect(first.disposition == .committedNew)
        #expect(first.acknowledgment.recordingId == id)
        #expect(first.acknowledgment.audioSHA256 == digest)

        // Duplicate matching delivery deduplicates and re-issues receipt
        let duplicate = try await inbox.commitTakenFile(durableFileURL: durableFile, metadata: metadata)
        #expect(duplicate.disposition == .deduplicatedMatchingDigest)
        #expect(duplicate.acknowledgment.audioSHA256 == digest)

        // Purge recording to tombstone (e.g., deleted on Mac); late Watch retry must NOT resurrect it,
        // and still receives an ack so Watch reclaims storage.
        _ = try await repo.purgeToTombstone(id: id)
        let lateRetry = try await inbox.commitTakenFile(durableFileURL: durableFile, metadata: metadata)
        #expect(lateRetry.disposition == .acknowledgedAlreadyDeleted)
        #expect(lateRetry.acknowledgment.recordingId == id)
        #expect(try await repo.loadRecording(id: id)?.manifest.isTombstoned == true)
    }
}
