import Foundation

struct WatchIngestLedgerEntry: Codable, Sendable {
    let recordingId: UUID
    let audioSHA256: String
    let ingestedAt: Date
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

    public let disposition: Disposition
    public let acknowledgment: WatchTransferAck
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

    func ledgerEntry(for id: UUID) -> WatchIngestLedgerEntry? {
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
        let digest = try AudioDigest.sha256Hex(fileURL: durableFileURL)
        guard digest == manifest.audioSHA256 else {
            throw WatchInboxError.receivedFileDigestMismatch(expected: manifest.audioSHA256, actual: digest)
        }
        func refuseOtherAudio(_ existing: String) throws {
            guard existing != digest else { return }
            throw WatchInboxError.conflictingDigestForExistingRecording(
                recordingId: manifest.id, existing: existing, incoming: digest
            )
        }
        let ledgerEntry = ledgerByID[manifest.id]
        try ledgerEntry.map { try refuseOtherAudio($0.audioSHA256) }

        let disposition: WatchReceiveOutcome.Disposition
        if let existing = try await repository.manifestState(id: manifest.id) {
            if existing.isTombstoned {
                // Permanently deleted: the only case where a receipt may go out without keeping the audio. Trash is
                // reversible, and the Watch deletes its copy once acknowledged, so a trashed recording keeps it.
                disposition = .acknowledgedAlreadyDeleted
            } else {
                try refuseOtherAudio(existing.audioSHA256)
                // The receipt lets the Watch delete its copy, so the audio kept here is verified by hash, not just by
                // size; a missing or corrupt copy is repaired from this delivery. The manifest keeps its edits.
                let repaired = try await repository.verifyOrRepairLocalAudio(
                    id: manifest.id, candidateSourceURL: durableFileURL
                ).repaired
                disposition = repaired
                    ? .attachedToExistingRecording
                    : storedAwaitingLedger[manifest.id] ?? .deduplicatedMatchingDigest
            }
        } else {
            // New, or known only to the ledger (library lost or reset): nothing here holds this audio.
            _ = try await repository.saveRecording(manifest: manifest, audioSourceURL: durableFileURL)
            disposition = .committedNew
        }
        if ledgerEntry == nil {
            // The permanent, append-only entry blocks resurrection even after a purge.
            try appendLedgerEntry(
                WatchIngestLedgerEntry(recordingId: manifest.id, audioSHA256: digest, ingestedAt: now),
                storedAudio: disposition == .committedNew || disposition == .attachedToExistingRecording ? disposition : nil
            )
        }
        return WatchReceiveOutcome(
            disposition: disposition,
            acknowledgment: WatchTransferAck(recordingId: manifest.id, audioSHA256: digest, receivedAt: now)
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
