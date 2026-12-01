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

    public init(
        repository: FileRecordingRepository,
        ledgerFileURL: URL
    ) throws {
        self.repository = repository
        self.ledgerFileURL = ledgerFileURL

        let parentDir = ledgerFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: ledgerFileURL.path) {
            let data = try Data(contentsOf: ledgerFileURL)
            let entries = try AfterwordJSONCoding.makeDecoder().decode([WatchIngestLedgerEntry].self, from: data)
            self.ledgerByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.recordingId, $0) })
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
            let disposition: WatchReceiveOutcome.Disposition = (existingRecording?.manifest.isLive == true)
                ? .deduplicatedMatchingDigest
                : .acknowledgedAlreadyDeleted
            return WatchReceiveOutcome(
                recordingId: manifest.id,
                disposition: disposition,
                acknowledgment: ack,
                storedRecording: existingRecording
            )
        }

        // 2. Check repository (covers recordings synced from CloudKit, including trashed/tombstoned).
        if let existingRecording = try await repository.loadRecording(id: manifest.id) {
            if existingRecording.manifest.isTombstoned || existingRecording.manifest.isTrashed {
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

            let stored = if existingRecording.hasLocalAudio {
                existingRecording
            } else {
                try await repository.saveRecording(manifest: existingRecording.manifest, audioSourceURL: durableFileURL)
            }
            try appendLedgerEntry(
                WatchIngestLedgerEntry(recordingId: manifest.id, audioSHA256: actualDigest, ingestedAt: now)
            )
            return WatchReceiveOutcome(
                recordingId: manifest.id,
                disposition: .deduplicatedMatchingDigest,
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
            WatchIngestLedgerEntry(recordingId: manifest.id, audioSHA256: actualDigest, ingestedAt: now)
        )

        return WatchReceiveOutcome(
            recordingId: manifest.id,
            disposition: .committedNew,
            acknowledgment: ack,
            storedRecording: stored
        )
    }

    private func appendLedgerEntry(_ entry: WatchIngestLedgerEntry) throws {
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
