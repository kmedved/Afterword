// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Which committed revisions of a note to keep:
/// everything from the last `fullHistoryDays`, then the newest revision of
/// each older UTC day, and never more than `maximumRevisions` in total
/// (the newest win). The head revision is always kept.
public struct RetentionPolicy: Sendable {
    public var fullHistoryDays: Int
    public var maximumRevisions: Int

    public static let standard = RetentionPolicy(fullHistoryDays: 7, maximumRevisions: 100)

    public init(fullHistoryDays: Int, maximumRevisions: Int) {
        self.fullHistoryDays = fullHistoryDays
        self.maximumRevisions = maximumRevisions
    }

    public func revisionsToPrune(
        _ revisions: [(id: UUID, hlc: HLCTimestamp)],
        head: UUID?,
        nowMs: UInt64
    ) -> Set<UUID> {
        let dayMs: UInt64 = 86_400_000
        let cutoff = nowMs > UInt64(fullHistoryDays) * dayMs ? nowMs - UInt64(fullHistoryDays) * dayMs : 0
        let newestFirst = revisions.sorted { $0.hlc > $1.hlc }

        var keep = [UUID]()
        var keptOldDays = Set<UInt64>()
        for revision in newestFirst {
            let ms = revision.hlc.milliseconds
            if ms >= cutoff || revision.id == head {
                keep.append(revision.id)
            } else if keptOldDays.insert(ms / dayMs).inserted {
                keep.append(revision.id)
            }
        }

        var kept = Set(keep.prefix(maximumRevisions))
        if let head, revisions.contains(where: { $0.id == head }), !kept.contains(head) {
            // The head is the newest committed revision, so this only happens
            // with an unusual clock; keep it anyway and drop the oldest instead.
            if let oldest = keep.prefix(maximumRevisions).last { kept.remove(oldest) }
            kept.insert(head)
        }
        return Set(revisions.map(\.id)).subtracting(kept)
    }
}
