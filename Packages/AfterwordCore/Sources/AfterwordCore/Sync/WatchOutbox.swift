import Foundation

public struct WatchOutboxItem: Codable, Sendable, Equatable, Identifiable {
    public enum DeliveryState: String, Codable, Sendable, Equatable {
        case savedOnWatch
        case transferQueued
        case delivered
        case confirmedByPhone
        case reclaimed
    }

    public let manifest: RecordingManifest
    public let localAudioFilename: String
    public var deliveryState: DeliveryState
    public var enqueuedAt: Date
    public var lastTransferAttemptAt: Date?
    public var deliveredAt: Date?
    public var confirmedAt: Date?
    public var reclaimedAt: Date?

    public var id: UUID { manifest.id }

    public init(
        manifest: RecordingManifest,
        localAudioFilename: String,
        deliveryState: DeliveryState = .savedOnWatch,
        enqueuedAt: Date = Date(),
        lastTransferAttemptAt: Date? = nil,
        deliveredAt: Date? = nil,
        confirmedAt: Date? = nil,
        reclaimedAt: Date? = nil
    ) {
        self.manifest = manifest
        self.localAudioFilename = localAudioFilename
        self.deliveryState = deliveryState
        self.enqueuedAt = enqueuedAt
        self.lastTransferAttemptAt = lastTransferAttemptAt
        self.deliveredAt = deliveredAt
        self.confirmedAt = confirmedAt
        self.reclaimedAt = reclaimedAt
    }

    public var isConfirmed: Bool {
        deliveryState == .confirmedByPhone || deliveryState == .reclaimed
    }
}

/// Persistent Watch-side outbox tracking pending recordings through:
/// `savedOnWatch → transferQueued → delivered → confirmedByPhone → reclaimed`.
/// Confirmation is always persisted to disk BEFORE local audio is deleted.
public actor WatchOutbox {
    public static let defaultUnconfirmedResendInterval: TimeInterval = 6 * 60 * 60

    public let directoryURL: URL
    public let unconfirmedResendInterval: TimeInterval
    private let indexFileURL: URL
    private var itemsByID: [UUID: WatchOutboxItem]

    public init(
        directoryURL: URL,
        unconfirmedResendInterval: TimeInterval = WatchOutbox.defaultUnconfirmedResendInterval
    ) throws {
        let indexFileURL = directoryURL.appendingPathComponent("outbox.json", isDirectory: false)
        self.directoryURL = directoryURL
        self.unconfirmedResendInterval = unconfirmedResendInterval
        self.indexFileURL = indexFileURL
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        var loaded: [UUID: WatchOutboxItem] = [:]
        var needsIndexWrite = false
        if FileManager.default.fileExists(atPath: indexFileURL.path),
           let items = Self.readIndex(at: indexFileURL) ?? Self.readIndex(at: indexFileURL) {
            // Read twice before giving up, so a transient read failure never resets the outbox.
            loaded = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // Items saved by older builds have no per-item manifest; add one so a later index loss can't strand them.
            Self.backfillItemManifests(for: Array(loaded.values), in: directoryURL)
        } else {
            // Missing or unreadable index: keep any evidence, then rebuild every unsent clip from the per-item
            // `manifest.json` files so nothing still on the Watch is stranded.
            CorruptStateBackup.backUp(indexFileURL)
            loaded = Self.rebuildItems(in: directoryURL)
            needsIndexWrite = !loaded.isEmpty
        }
        if needsIndexWrite, let data = try? AfterwordJSONCoding.makeEncoder().encode(Array(loaded.values)) {
            try? data.write(to: indexFileURL, options: [.atomic])
        }
        self.itemsByID = loaded
    }

    public static let itemManifestFilename = "manifest.json"

    static func backfillItemManifests(for items: [WatchOutboxItem], in directoryURL: URL) {
        let fm = FileManager.default
        let encoder = AfterwordJSONCoding.makeEncoder()
        for item in items where !item.isConfirmed {
            let itemDirectory = directoryURL.appendingPathComponent(item.id.uuidString, isDirectory: true)
            let manifestURL = itemDirectory.appendingPathComponent(itemManifestFilename)
            guard fm.fileExists(atPath: itemDirectory.path), !fm.fileExists(atPath: manifestURL.path),
                  let data = try? encoder.encode(item.manifest) else { continue }
            try? data.write(to: manifestURL, options: [.atomic])
        }
    }

    private static func readIndex(at url: URL) -> [WatchOutboxItem]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? AfterwordJSONCoding.makeDecoder().decode([WatchOutboxItem].self, from: data)
    }

    /// Recreates outbox items (as `.savedOnWatch`, so they're sent again) from item folders that still hold
    /// both their `manifest.json` and audio. The iPhone's ingest ledger deduplicates anything already received.
    static func rebuildItems(in directoryURL: URL) -> [UUID: WatchOutboxItem] {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var rebuilt: [UUID: WatchOutboxItem] = [:]
        let decoder = AfterwordJSONCoding.makeDecoder()
        for entry in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent),
                  let data = try? Data(contentsOf: entry.appendingPathComponent(itemManifestFilename)),
                  let manifest = try? decoder.decode(RecordingManifest.self, from: data),
                  manifest.id == id,
                  manifest.hasSafeAudioFilename,
                  fm.fileExists(atPath: entry.appendingPathComponent(manifest.audioFilename).path) else {
                continue
            }
            let created = (try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? manifest.createdAt
            rebuilt[id] = WatchOutboxItem(
                manifest: manifest,
                localAudioFilename: manifest.audioFilename,
                deliveryState: .savedOnWatch,
                enqueuedAt: created
            )
        }
        return rebuilt
    }

    public func allItems() -> [WatchOutboxItem] {
        itemsByID.values.sorted { lhs, rhs in
            if lhs.manifest.createdAt != rhs.manifest.createdAt {
                return lhs.manifest.createdAt > rhs.manifest.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    public func item(for id: UUID) -> WatchOutboxItem? {
        itemsByID[id]
    }

    public func audioURL(for item: WatchOutboxItem) -> URL {
        directoryURL
            .appendingPathComponent(item.id.uuidString, isDirectory: true)
            .appendingPathComponent(item.localAudioFilename, isDirectory: false)
    }

    /// Durably copies the finalized audio into the outbox, verifies its SHA-256, persists the index,
    /// and optionally removes the staged capture file only after the index is safely written.
    @discardableResult
    public func enqueue(
        manifest: RecordingManifest,
        stagedAudioURL: URL,
        removeStagedSource: Bool = true,
        now: Date = Date()
    ) throws -> WatchOutboxItem {
        if let existing = itemsByID[manifest.id] {
            return existing
        }

        guard manifest.hasSafeAudioFilename else {
            throw RecordingRepositoryError.unsafeAudioFilename(manifest.audioFilename)
        }
        guard AudioDigest.isValidSHA256Hex(manifest.audioSHA256) else {
            throw RecordingRepositoryError.invalidAudioDigest(manifest.audioSHA256)
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedAudioURL.path) else {
            throw RecordingRepositoryError.sourceAudioMissing(stagedAudioURL)
        }

        let actualDigest = try AudioDigest.sha256Hex(fileURL: stagedAudioURL)
        guard actualDigest == manifest.audioSHA256 else {
            throw RecordingRepositoryError.audioDigestMismatch(
                expected: manifest.audioSHA256,
                actual: actualDigest
            )
        }

        let itemDirectory = directoryURL.appendingPathComponent(manifest.id.uuidString, isDirectory: true)
        try fm.createDirectory(at: itemDirectory, withIntermediateDirectories: true)

        let destinationAudioURL = itemDirectory.appendingPathComponent(manifest.audioFilename, isDirectory: false)
        if fm.fileExists(atPath: destinationAudioURL.path) {
            try fm.removeItem(at: destinationAudioURL)
        }
        try fm.copyItem(at: stagedAudioURL, to: destinationAudioURL)
        // Self-describing item folder: lets a corrupt index be rebuilt without losing unsent clips.
        let manifestData = try AfterwordJSONCoding.makeEncoder().encode(manifest)
        try manifestData.write(to: itemDirectory.appendingPathComponent(Self.itemManifestFilename), options: [.atomic])

        let item = WatchOutboxItem(
            manifest: manifest,
            localAudioFilename: manifest.audioFilename,
            deliveryState: .savedOnWatch,
            enqueuedAt: now
        )
        try persist(item)

        if removeStagedSource && stagedAudioURL.standardizedFileURL != destinationAudioURL.standardizedFileURL {
            try? fm.removeItem(at: stagedAudioURL)
        }
        return item
    }

    public func markTransferQueued(id: UUID, now: Date = Date()) throws {
        guard var item = itemsByID[id], !item.isConfirmed else {
            return
        }
        item.deliveryState = .transferQueued
        item.lastTransferAttemptAt = now
        try persist(item)
    }

    /// Called from `WCSessionDelegate.session(_:didFinish:error:)`.
    /// On success, transitions to `.delivered` (retaining audio until the phone sends a receipt).
    /// On error, reverts to `.savedOnWatch` so it can be re-queued.
    public func markTransferFinished(id: UUID, succeeded: Bool, now: Date = Date()) throws {
        guard var item = itemsByID[id], !item.isConfirmed else {
            return
        }
        if succeeded {
            item.deliveryState = .delivered
            item.deliveredAt = now
        } else {
            item.deliveryState = .savedOnWatch
        }
        try persist(item)
    }

    /// Returns items that need a `WCSession.transferFile` call.
    /// Items in `.delivered` wait until `unconfirmedResendInterval` elapses without a receipt,
    /// preventing re-send storms across Watch relaunches.
    public func itemsNeedingTransfer(
        outstandingTransferRecordingIDs: Set<UUID>,
        now: Date = Date()
    ) -> [WatchOutboxItem] {
        allItems().filter { item in
            guard !item.isConfirmed,
                  !outstandingTransferRecordingIDs.contains(item.id),
                  FileManager.default.fileExists(atPath: audioURL(for: item).path) else {
                return false
            }

            switch item.deliveryState {
            case .savedOnWatch, .transferQueued:
                return true
            case .delivered:
                let reference = item.deliveredAt ?? item.lastTransferAttemptAt ?? item.enqueuedAt
                return now.timeIntervalSince(reference) >= unconfirmedResendInterval
            case .confirmedByPhone, .reclaimed:
                return false
            }
        }
    }

    /// Reconciles persisted state with `WCSession.outstandingFileTransfers` on launch and finishes
    /// any pending audio reclaims for items whose confirmation was persisted prior to a crash.
    public func reconcileOnLaunch(
        outstandingTransferRecordingIDs: Set<UUID>,
        now: Date = Date()
    ) throws -> [WatchOutboxItem] {
        var didMutate = false

        for (id, var item) in itemsByID {
            switch item.deliveryState {
            case .confirmedByPhone:
                try removeAudioDirectoryIfPresent(for: id)
                item.deliveryState = .reclaimed
                item.reclaimedAt = now
                itemsByID[id] = item
                didMutate = true

            case .reclaimed:
                continue

            case .savedOnWatch:
                if outstandingTransferRecordingIDs.contains(id) {
                    item.deliveryState = .transferQueued
                    itemsByID[id] = item
                    didMutate = true
                }

            case .transferQueued:
                if !outstandingTransferRecordingIDs.contains(id) {
                    item.deliveryState = .savedOnWatch
                    itemsByID[id] = item
                    didMutate = true
                }

            case .delivered:
                if outstandingTransferRecordingIDs.contains(id) {
                    item.deliveryState = .transferQueued
                    itemsByID[id] = item
                    didMutate = true
                }
            }
        }

        if didMutate {
            try persistIndex()
        }

        return itemsNeedingTransfer(
            outstandingTransferRecordingIDs: outstandingTransferRecordingIDs,
            now: now
        )
    }

    /// Persists phone confirmation FIRST, then deletes local Watch audio and records `.reclaimed`.
    /// Ignores receipts whose SHA-256 does not match the local item.
    @discardableResult
    public func applyAcknowledgment(
        _ ack: WatchTransferAck,
        reclaimAudioImmediately: Bool = true,
        now: Date = Date()
    ) throws -> Bool {
        guard var item = itemsByID[ack.recordingId] else {
            return false
        }
        guard item.manifest.audioSHA256 == ack.audioSHA256 else {
            return false
        }

        if item.deliveryState != .reclaimed {
            item.deliveryState = .confirmedByPhone
            item.confirmedAt = item.confirmedAt ?? ack.receivedAt
            // Step 1: persist confirmation BEFORE touching local audio.
            try persist(item)
        }

        if reclaimAudioImmediately && item.deliveryState == .confirmedByPhone {
            // Step 2: reclaim local audio only after confirmation is durable.
            try removeAudioDirectoryIfPresent(for: ack.recordingId)
            item.deliveryState = .reclaimed
            item.reclaimedAt = now
            try persist(item)
        }

        return true
    }

    /// Prunes old reclaimed history entries while never touching unconfirmed items.
    public func pruneReclaimedHistory(keepingLatest maxCount: Int) throws {
        let reclaimed = allItems().filter { $0.deliveryState == .reclaimed }
        guard reclaimed.count > maxCount else { return }
        for item in reclaimed.dropFirst(max(0, maxCount)) {
            itemsByID.removeValue(forKey: item.id)
        }
        try persistIndex()
    }

    private func removeAudioDirectoryIfPresent(for id: UUID) throws {
        let itemDirectory = directoryURL.appendingPathComponent(id.uuidString, isDirectory: true)
        if FileManager.default.fileExists(atPath: itemDirectory.path) {
            try FileManager.default.removeItem(at: itemDirectory)
        }
    }

    private func persistIndex() throws {
        let data = try AfterwordJSONCoding.makeEncoder().encode(allItems())
        try data.write(to: indexFileURL, options: [.atomic])
    }

    private func persist(_ item: WatchOutboxItem) throws {
        let previous = itemsByID.updateValue(item, forKey: item.id)
        do {
            try persistIndex()
        } catch {
            itemsByID[item.id] = previous
            throw error
        }
    }
}
