#if os(iOS)
import AfterwordCore
import Foundation

/// Tracks recently played/accessed audio files on iPhone and computes safe LRU eviction candidates.
/// Invariant: Never evicts a recording whose `AudioFile` has NOT been confirmed uploaded to CloudKit
/// (or any recording the caller marks as protected: playback, transcription, diarization, queued retries).
actor AudioCacheManager {
    private struct CacheIndex: Codable {
        var lastAccessedByID: [UUID: Date] = [:]
    }

    private(set) var maxCacheBytes: Int64
    private let indexURL: URL
    private var index: CacheIndex

    init(indexURL: URL, maxCacheBytes: Int64 = 500 * 1024 * 1024) {
        self.indexURL = indexURL
        self.maxCacheBytes = max(10 * 1024 * 1024, maxCacheBytes)
        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? AfterwordJSONCoding.makeDecoder().decode(CacheIndex.self, from: data) {
            self.index = decoded
        } else {
            self.index = CacheIndex()
        }
    }

    func updateMaxCacheBytes(_ bytes: Int64) {
        maxCacheBytes = max(10 * 1024 * 1024, bytes)
    }

    func markAccessed(recordingID: UUID, at date: Date = Date()) {
        index.lastAccessedByID[recordingID] = date
        persist()
    }

    func removeTracking(recordingID: UUID) {
        if index.lastAccessedByID.removeValue(forKey: recordingID) != nil {
            persist()
        }
    }

    /// Drops access timestamps for recordings that no longer exist (purged, deleted remotely) so the index
    /// doesn't grow forever.
    func pruneTracking(keeping existingIDs: Set<UUID>) {
        let before = index.lastAccessedByID.count
        index.lastAccessedByID = index.lastAccessedByID.filter { existingIDs.contains($0.key) }
        if index.lastAccessedByID.count != before {
            persist()
        }
    }

    /// Returns total local audio bytes currently cached on disk.
    func cachedAudioBytes(in recordings: [StoredRecording]) -> Int64 {
        recordings.reduce(Int64(0)) { partial, rec in
            guard rec.hasLocalAudio else { return partial }
            return partial + rec.manifest.audioByteCount
        }
    }

    /// Computes recording IDs eligible for eviction to stay within `maxCacheBytes`.
    /// Only evicts recordings present in `confirmedCloudAudioIDs` and NOT in `protectedIDs`
    /// (playback, active transcription/diarization, and pending manual retries).
    func evictionCandidates(
        from recordings: [StoredRecording],
        confirmedCloudAudioIDs: Set<UUID>,
        protectedIDs: Set<UUID> = [],
        targetBytes: Int64? = nil
    ) -> [UUID] {
        let limit = targetBytes ?? maxCacheBytes
        var total = cachedAudioBytes(in: recordings)
        guard total > limit else { return [] }

        let evictable = recordings
            .filter { rec in
                rec.hasLocalAudio
                    && !protectedIDs.contains(rec.id)
                    && confirmedCloudAudioIDs.contains(rec.id)
            }
            .sorted { lhs, rhs in
                let lhsDate = index.lastAccessedByID[lhs.id] ?? lhs.manifest.createdAt
                let rhsDate = index.lastAccessedByID[rhs.id] ?? rhs.manifest.createdAt
                if lhsDate != rhsDate { return lhsDate < rhsDate }
                return lhs.id.uuidString < rhs.id.uuidString
            }

        var victims: [UUID] = []
        for candidate in evictable {
            guard total > limit else { break }
            victims.append(candidate.id)
            total -= candidate.manifest.audioByteCount
        }
        return victims
    }

    private func persist() {
        let parent = indexURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if let data = try? AfterwordJSONCoding.makeEncoder().encode(index) {
            try? data.write(to: indexURL, options: [.atomic])
        }
    }
}
#endif
