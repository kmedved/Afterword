import Foundation

public struct WatchIngestLedgerEntry: Codable, Sendable, Equatable, Hashable {
    public let recordingId: UUID
    public let audioSHA256: String
    public let ingestedAt: Date

    public init(recordingId: UUID, audioSHA256: String, ingestedAt: Date) {
        self.recordingId = recordingId
        self.audioSHA256 = audioSHA256.lowercased()
        self.ingestedAt = ingestedAt
    }
}

public struct WatchReceiveOutcome: Sendable, Equatable {
    public enum Disposition: String, Sendable, Equatable {
        case committedNew
        /// Audio stored for a recording whose metadata already existed (e.g. synced, or moved to Trash before
        /// the Watch audio arrived). Like `committedNew`, this audio still needs uploading.
        case attachedToExistingRecording
        case deduplicatedMatchingDigest
        case acknowledgedAlreadyDeleted
    }

    public let recordingId: UUID
    public let disposition: Disposition
    public let acknowledgment: WatchTransferAck
    public let storedRecording: StoredRecording?

    public init(
        recordingId: UUID,
        disposition: Disposition,
        acknowledgment: WatchTransferAck,
        storedRecording: StoredRecording?
    ) {
        self.recordingId = recordingId
        self.disposition = disposition
        self.acknowledgment = acknowledgment
        self.storedRecording = storedRecording
    }
}

public enum WatchInboxError: Error, Sendable, Equatable {
    case invalidManifestDigest(String)
    case receivedFileDigestMismatch(expected: String, actual: String)
    case conflictingDigestForExistingRecording(recordingId: UUID, existing: String, incoming: String)
}

/// iPhone-side durable intake coordinator for WatchConnectivity file deliveries.
/// Callers MUST synchronously move the WatchConnectivity temporary file into a durable local
/// intake URL inside `session(_:didReceive:)` before invoking `commitTakenFile`.
/// Validates SHA-256, records a permanent append-only ingest ledger entry, commits to the local
/// repository, and emits a receipt only after durable commit (never for corrupt input).
public actor WatchInboxHandler {
    private let repository: FileRecordingRepository
    private let ledgerFileURL: URL
    private var ledgerByID: [UUID: WatchIngestLedgerEntry]
    /// Recordings whose audio this handler stored but whose ledger entry then failed to write. The retry of that
    /// intake finds the recording already saved and reports the audio as stored again, so the iPhone still records
    /// the upload and refreshes the library. (After a relaunch, the sync engine's launch scan finds the upload.)
    private var storedAwaitingLedger: [UUID: WatchReceiveOutcome.Disposition] = [:]

    public init(
        repository: FileRecordingRepository,
        ledgerFileURL: URL
    ) throws {
        self.repository = repository
        self.ledgerFileURL = ledgerFileURL

        let parentDir = ledgerFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: ledgerFileURL.path) {
            do {
                let data = try Data(contentsOf: ledgerFileURL)
                let entries = try AfterwordJSONCoding.makeDecoder().decode([WatchIngestLedgerEntry].self, from: data)
                self.ledgerByID = Dictionary(entries.map { ($0.recordingId, $0) }, uniquingKeysWith: { first, _ in first })
            } catch {
                // Keep the evidence and start over; repository tombstones still fence deleted recordings.
                CorruptStateBackup.backUp(ledgerFileURL)
                self.ledgerByID = [:]
            }
        } else {
            self.ledgerByID = [:]
        }
    }

    public func ledgerEntry(for id: UUID) -> WatchIngestLedgerEntry? {
        ledgerByID[id]
    }

    /// Commits a file that was already synchronously moved out of WatchConnectivity's temporary
    /// location inside `session(_:didReceive:)`.
    public func commitTakenFile(
        durableFileURL: URL,
        metadata: WatchTransferMetadata,
        now: Date = Date()
    ) async throws -> WatchReceiveOutcome {
        let manifest = metadata.manifest
        guard AudioDigest.isValidSHA256Hex(manifest.audioSHA256) else {
            throw WatchInboxError.invalidManifestDigest(manifest.audioSHA256)
        }

        let actualDigest = try AudioDigest.sha256Hex(fileURL: durableFileURL)
        guard actualDigest == manifest.audioSHA256 else {
            throw WatchInboxError.receivedFileDigestMismatch(
                expected: manifest.audioSHA256,
                actual: actualDigest
            )
        }

        let ack = WatchTransferAck(
            recordingId: manifest.id,
            audioSHA256: actualDigest,
            receivedAt: now
        )

        // 1. Check permanent append-only ingest ledger first (blocks resurrection even after purge).
        if let existingEntry = ledgerByID[manifest.id] {
            guard existingEntry.audioSHA256 == actualDigest else {
                throw WatchInboxError.conflictingDigestForExistingRecording(
                    recordingId: manifest.id,
                    existing: existingEntry.audioSHA256,
                    incoming: actualDigest
                )
            }
            let existingRecording = try await repository.loadRecording(id: manifest.id)
            if let existingRecording, !existingRecording.manifest.isTombstoned,
               existingRecording.manifest.audioSHA256 == actualDigest {
                // The receipt lets the Watch delete its copy, so the audio kept here must be verified by hash,
                // not just by size; a missing or corrupt copy is repaired from this delivery first. (Older
                // builds also acknowledged recordings in Trash without storing their audio.)
                let (stored, repaired) = try await repository.verifyOrRepairLocalAudio(
                    id: manifest.id,
                    candidateSourceURL: durableFileURL
                )
                return WatchReceiveOutcome(
                    recordingId: manifest.id,
                    disposition: repaired ? .attachedToExistingRecording : .deduplicatedMatchingDigest,
                    acknowledgment: ack,
                    storedRecording: stored
                )
            }
            if let existingRecording, !existingRecording.manifest.isTombstoned {
                // The ledger says this digest arrived before, but the library now describes different audio.
                throw WatchInboxError.conflictingDigestForExistingRecording(
                    recordingId: manifest.id,
                    existing: existingRecording.manifest.audioSHA256,
                    incoming: actualDigest
                )
            }
            if let existingRecording, existingRecording.manifest.isTombstoned {
                // Permanently deleted: the only case where a receipt may go out without keeping the audio.
                return WatchReceiveOutcome(
                    recordingId: manifest.id,
                    disposition: .acknowledgedAlreadyDeleted,
                    acknowledgment: ack,
                    storedRecording: existingRecording
                )
            }
            // A ledger entry with no recording at all (library lost or reset): nothing here holds this audio, so
            // commit the verified delivery again rather than acknowledging a deletion that never happened.
            let stored = try await repository.saveRecording(manifest: manifest, audioSourceURL: durableFileURL)
            return WatchReceiveOutcome(
                recordingId: manifest.id,
                disposition: .committedNew,
                acknowledgment: ack,
                storedRecording: stored
            )
        }

        // 2. Check repository (covers recordings synced from CloudKit, including trashed/tombstoned).
        if let existingRecording = try await repository.loadRecording(id: manifest.id) {
            // Only a permanent tombstone may be acknowledged without storing the audio. Trash is reversible,
            // and the Watch deletes its copy once acknowledged, so a trashed recording must keep the audio.
            if existingRecording.manifest.isTombstoned {
                try appendLedgerEntry(
                    WatchIngestLedgerEntry(recordingId: manifest.id, audioSHA256: actualDigest, ingestedAt: now)
                )
                return WatchReceiveOutcome(
                    recordingId: manifest.id,
                    disposition: .acknowledgedAlreadyDeleted,
                    acknowledgment: ack,
                    storedRecording: existingRecording
                )
            }

            guard existingRecording.manifest.audioSHA256 == actualDigest else {
                throw WatchInboxError.conflictingDigestForExistingRecording(
                    recordingId: manifest.id,
                    existing: existingRecording.manifest.audioSHA256,
                    incoming: actualDigest
                )
            }

            // Verifies the local copy by hash (repairing a missing or corrupt one from this delivery) and preserves
            // the existing manifest, including `trashedAt` and any rename.
            let (stored, repaired) = try await repository.verifyOrRepairLocalAudio(
                id: manifest.id,
                candidateSourceURL: durableFileURL
            )
            let disposition: WatchReceiveOutcome.Disposition = repaired
                ? .attachedToExistingRecording
                : storedAwaitingLedger[manifest.id] ?? .deduplicatedMatchingDigest
            try appendLedgerEntry(
                WatchIngestLedgerEntry(recordingId: manifest.id, audioSHA256: actualDigest, ingestedAt: now),
                storedAudio: disposition == .deduplicatedMatchingDigest ? nil : disposition
            )
            return WatchReceiveOutcome(
                recordingId: manifest.id,
                disposition: disposition,
                acknowledgment: ack,
                storedRecording: stored
            )
        }

        // 3. New valid recording: commit to repository, then record permanent ingest ledger entry.
        let stored = try await repository.saveRecording(
            manifest: manifest,
            audioSourceURL: durableFileURL
        )
        try appendLedgerEntry(
            WatchIngestLedgerEntry(recordingId: manifest.id, audioSHA256: actualDigest, ingestedAt: now),
            storedAudio: .committedNew
        )

        return WatchReceiveOutcome(
            recordingId: manifest.id,
            disposition: .committedNew,
            acknowledgment: ack,
            storedRecording: stored
        )
    }

    /// `storedAudio`: how this intake stored the audio just before, remembered if the ledger write fails.
    private func appendLedgerEntry(
        _ entry: WatchIngestLedgerEntry,
        storedAudio: WatchReceiveOutcome.Disposition? = nil
    ) throws {
        do {
            try writeLedger(adding: entry)
            storedAwaitingLedger[entry.recordingId] = nil
        } catch {
            if let storedAudio { storedAwaitingLedger[entry.recordingId] = storedAudio }
            throw error
        }
    }

    private func writeLedger(adding entry: WatchIngestLedgerEntry) throws {
        var updated = ledgerByID
        updated[entry.recordingId] = entry
        let sorted = updated.values.sorted { lhs, rhs in
            if lhs.ingestedAt != rhs.ingestedAt {
                return lhs.ingestedAt < rhs.ingestedAt
            }
            return lhs.recordingId.uuidString < rhs.recordingId.uuidString
        }
        let data = try AfterwordJSONCoding.makeEncoder().encode(sorted)
        try data.write(to: ledgerFileURL, options: [.atomic])
        ledgerByID = updated
    }
}
