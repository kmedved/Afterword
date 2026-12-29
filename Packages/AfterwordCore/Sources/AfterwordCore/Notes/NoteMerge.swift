import Foundation

/// Bringing two devices' changes to one note together. `base` is the copy both started from: the last one this device
/// exchanged with iCloud. What only one side changed is taken from that side; what both changed goes to the newer note.
enum NoteMerge {
    struct Result: Equatable {
        var manifest: NoteManifest
        var text: String
        /// The text that lost, when both sides wrote and the winner doesn't have it.
        var losing: (text: String, modifiedAt: Date)?

        static func == (left: Result, right: Result) -> Bool {
            left.manifest == right.manifest && left.text == right.text && left.losing?.text == right.losing?.text
        }
    }

    static func merge(
        local: (manifest: NoteManifest, text: String), remote: (manifest: NoteManifest, text: String), base: NoteManifest?
    ) -> Result {
        let (mine, theirs) = (local.manifest, remote.manifest)
        let isLocalNewer = mine.modifiedAt > theirs.modifiedAt
        if mine.isTombstoned || theirs.isTombstoned {
            var tombstone = (theirs.isTombstoned ? theirs : mine).strippedTombstone(deletedAt: Date())
            // Every file either side knew of, so whoever cleans up iCloud finds them all.
            tombstone.removedAttachmentIDs = [mine, theirs].reduce(tombstone.removedAttachmentIDs) {
                union($0, $1.removedAttachmentIDs + $1.attachments.map(\.id))
            }
            return Result(manifest: tombstone, text: "")
        }
        // Nothing unsent here. Taking theirs whole also settles the order of lists, which merging leaves to each side.
        if mine == base { return Result(manifest: theirs, text: remote.text) }

        func pick<T: Equatable>(_ path: KeyPath<NoteManifest, T>) -> T {
            threeWay(mine[keyPath: path], theirs[keyPath: path], base?[keyPath: path], isLocalNewer)
        }

        var merged = mine
        merged.schemaVersion = max(mine.schemaVersion, theirs.schemaVersion)
        merged.modifiedAt = max(mine.modifiedAt, theirs.modifiedAt)
        merged.parentID = pick(\.parentID)
        merged.isPinned = pick(\.isPinned)
        merged.recordingID = pick(\.recordingID)
        merged.trashedAt = pick(\.trashedAt)
        merged.topicIDs = union(mine.topicIDs, theirs.topicIDs).filter { id in
            base?.topicIDs.contains(id) != true || (mine.topicIDs.contains(id) && theirs.topicIDs.contains(id))
        }
        merged.fields = union(mine.fields.map(\.id), theirs.fields.map(\.id)).compactMap { id in
            guard let base else { return isLocalNewer ? mine.field(id) ?? theirs.field(id) : theirs.field(id) ?? mine.field(id) }
            return threeWay(mine.field(id), theirs.field(id), .some(base.field(id)), isLocalNewer)
        }
        merged.removedAttachmentIDs = union(mine.removedAttachmentIDs, theirs.removedAttachmentIDs)
        let attachments = { (manifest: NoteManifest, id: UUID) in manifest.attachments.first { $0.id == id } }
        merged.attachments = union(mine.attachments.map(\.id), theirs.attachments.map(\.id)).compactMap { id in
            guard !merged.removedAttachmentIDs.contains(id) else { return nil }
            guard let left = attachments(mine, id), let right = attachments(theirs, id) else { return attachments(mine, id) ?? attachments(theirs, id) }
            return threeWay(left, right, base.flatMap { attachments($0, id) }, isLocalNewer)
        }

        var result = Result(manifest: merged, text: local.text)
        if mine.textSHA256 != theirs.textSHA256, theirs.textSHA256 != base?.textSHA256 {
            let isConflict = mine.textSHA256 != base?.textSHA256
            if !isConflict || !isLocalNewer { result.text = remote.text }
            let loser = isLocalNewer ? (text: remote.text, modifiedAt: theirs.modifiedAt) : (text: local.text, modifiedAt: mine.modifiedAt)
            if isConflict, !isContained(loser.text, in: result.text) { result.losing = loser }
        }
        result.manifest.textSHA256 = NoteText.digest(result.text)
        return result
    }

    static func merge(local mine: NoteTopic, remote theirs: NoteTopic, base: NoteTopic?) -> NoteTopic {
        if theirs.isTombstoned { return theirs }
        if mine.isTombstoned { return mine }
        if mine == base { return theirs }
        let isLocalNewer = mine.modifiedAt > theirs.modifiedAt
        func pick<T: Equatable>(_ path: KeyPath<NoteTopic, T>) -> T {
            threeWay(mine[keyPath: path], theirs[keyPath: path], base?[keyPath: path], isLocalNewer)
        }
        var merged = mine
        merged.schemaVersion = max(mine.schemaVersion, theirs.schemaVersion)
        merged.modifiedAt = max(mine.modifiedAt, theirs.modifiedAt)
        merged.name = pick(\.name)
        merged.parentID = pick(\.parentID)
        merged.icon = pick(\.icon)
        merged.color = pick(\.color)
        merged.template = pick(\.template)
        // Both changed it: each field on its own, as on a note.
        if let left = mine.template, let right = theirs.template, let base = base?.template, left != base, right != base {
            merged.template?.entryLabel = threeWay(left.entryLabel, right.entryLabel, base.entryLabel, isLocalNewer)
            for list in [\NoteTopicTemplate.noteFields, \NoteTopicTemplate.entryFields] {
                let field = { (template: NoteTopicTemplate, id: UUID) in template[keyPath: list].first { $0.id == id } }
                merged.template?[keyPath: list] = union(left[keyPath: list].map(\.id), right[keyPath: list].map(\.id)).compactMap { id in
                    threeWay(field(left, id), field(right, id), .some(field(base, id)), isLocalNewer)
                }
            }
        }
        return merged
    }

    /// Nothing is lost by dropping a text the other one has in it, or one that says nothing.
    static func isContained(_ loser: String, in winner: String) -> Bool {
        NoteText.isEffectivelyEmpty(loser) || winner.contains(loser.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The ID of the note that keeps a text that lost. The same clash met twice makes one copy, not two.
    static func conflictCopyID(of id: UUID, text: String) -> UUID {
        let hex = AudioDigest.sha256Hex(data: Data("conflict \(id.uuidString) \(NoteText.digest(text))".utf8))
        let digits = Array(hex.prefix(32))
        let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(digits[$0]) }
        return UUID(uuidString: groups.joined(separator: "-"))!
    }

    private static func threeWay<T: Equatable>(_ mine: T, _ theirs: T, _ base: T?, _ isLocalNewer: Bool) -> T {
        if mine == theirs { return mine }
        if let base {
            if mine == base { return theirs }
            if theirs == base { return mine }
        }
        return isLocalNewer ? mine : theirs
    }

    private static func union(_ first: [UUID], _ second: [UUID]) -> [UUID] {
        var seen: Set<UUID> = []
        return (first + second).filter { seen.insert($0).inserted }
    }
}
