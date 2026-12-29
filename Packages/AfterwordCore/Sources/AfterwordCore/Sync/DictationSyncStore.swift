import CryptoKit
import Foundation

/// What one synced dictionary record holds.
public enum DictationValue: Equatable, Sendable {
    case term(String)
    case replacement(from: String, to: String)
    case profile(bundleID: String, DictationAppProfile)
}

/// One personal-dictionary word, word replacement or per-app profile, synced as its own record in the CloudKit
/// `Library` zone (never triggering audio downloads — Invariant #3).
public struct SyncedDictationEntry: Equatable, Sendable, Identifiable {
    /// The record name. Words (`dterm-<hash>`) and app profiles (`dprof-<hash>`) get theirs from what they say, so
    /// the same word added on two devices is one record; replacements have a UUID (`drep-<uuid>`).
    public let id: String
    /// Nil once deleted.
    public var value: DictationValue?
    public var modifiedAt: Date
    /// A profile's app, kept once the profile is deleted: older builds refuse a deletion that doesn't name it.
    public let bundleID: String?

    public init(id: String, value: DictationValue?, modifiedAt: Date, bundleID: String? = nil) {
        self.id = id
        self.value = value
        self.modifiedAt = AfterwordJSONCoding.millisecondRounded(modifiedAt)
        if case .profile(let app, _) = value { self.bundleID = app } else { self.bundleID = bundleID }
    }

    /// The later one, and in a tie the same one on every device, whichever it had first.
    func merged(with other: SyncedDictationEntry) -> SyncedDictationEntry {
        if modifiedAt != other.modifiedAt { return modifiedAt > other.modifiedAt ? self : other }
        return other.tieOrder.lexicographicallyPrecedes(tieOrder) ? other : self
    }

    /// The lowest wins a tie. A deletion does over any value, so a stale copy never brings back a removed word; adding it
    /// again later does.
    private var tieOrder: [String] {
        switch value {
        case nil: return ["0", bundleID == nil ? "1" : "0", bundleID ?? ""]
        case .term(let term): return ["1", term]
        case .replacement(let from, let to): return ["1", from, to]
        case .profile(let bundleID, let profile):
            let encoded = (try? AfterwordJSONCoding.makeEncoder().encode(profile)) ?? Data()
            return ["1", String(decoding: encoded, as: UTF8.self), bundleID]
        }
    }

    public static func termID(_ term: String) -> String { "dterm-" + hash(term) }
    public static func profileID(_ bundleID: String) -> String { "dprof-" + hash(bundleID) }
    public static func replacementID(_ id: UUID) -> String { "drep-" + id.uuidString.lowercased() }
    /// `replacementID` undone; nil for a word or profile.
    public static func replacementUUID(_ id: String) -> UUID? {
        id.hasPrefix("drep-") ? UUID(uuidString: String(id.dropFirst(5))) : nil
    }

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Durable local ledger of the synced dictionary and per-app profiles, with a timestamp and tombstone per entry.
///
/// Local changes are found with a three-way merge: the preferences against the ledger, with `base`
/// as their last common version. So a synced word the preferences don't show yet is never taken for
/// a deletion, and a word the ledger hasn't seen yet is never removed from the preferences.
public struct DictationSyncLedger: Equatable, Sendable {
    typealias Values = [String: DictationValue]

    public var entries: [String: SyncedDictationEntry] = [:]
    /// What this device's preferences held the last time they matched the ledger (never uploaded). Nil in a ledger
    /// written by an older build, where nothing counts as a local deletion until they have matched once.
    public var base: [String: DictationValue]?

    public init() {}

    @discardableResult
    public mutating func merge(_ remote: SyncedDictationEntry) -> Bool {
        let merged = entries[remote.id]?.merged(with: remote) ?? remote
        guard merged != entries[remote.id] else { return false }
        entries[remote.id] = merged
        return true
    }

    /// The preferences by record name. A profile keeps the ledger's spelling of its bundle ID. The iPhone has no
    /// profiles to pass, and then none of them count as missing (`isTracked`).
    private func values(_ vocabulary: DictationVocabulary, _ profiles: DictationAppProfiles?) -> Values {
        var out: Values = [:]
        for term in vocabulary.cleanedTerms where out[SyncedDictationEntry.termID(term)] == nil {
            out[SyncedDictationEntry.termID(term)] = .term(term)
        }
        for rule in vocabulary.replacements {
            out[SyncedDictationEntry.replacementID(rule.id)] = .replacement(from: rule.from, to: rule.to)
        }
        for (bundleID, profile) in (profiles?.overrides ?? [:]).sorted(by: { $0.key > $1.key }) {
            let id = SyncedDictationEntry.profileID(bundleID)
            out[id] = .profile(bundleID: entries[id]?.bundleID ?? bundleID, profile)
        }
        return out
    }

    private static func isTracked(_ id: String, _ profiles: DictationAppProfiles?) -> Bool {
        profiles != nil || !id.hasPrefix("dprof-")
    }

    /// Records what changed in a device's vocabulary and optional profile overrides since they last
    /// matched the ledger: additions, edits, and tombstones for entries that were in `base` and are
    /// gone. Returns the record names that need uploading.
    @discardableResult
    public mutating func reconcileLocal(
        vocabulary: DictationVocabulary, appProfiles: DictationAppProfiles? = nil, now: Date = Date()
    ) -> Set<String> {
        let local = values(vocabulary, appProfiles)
        var dirty: Set<String> = []
        for id in Set(entries.keys).union(local.keys) where Self.isTracked(id, appProfiles) {
            guard Self.isLocalChange(local[id], base: base?[id], ledger: entries[id]?.value) else { continue }
            let after = entries[id].map { $0.modifiedAt.addingTimeInterval(0.001) } ?? now
            entries[id] = SyncedDictationEntry(id: id, value: local[id], modifiedAt: max(now, after), bundleID: entries[id]?.bundleID)
            dirty.insert(id)
        }
        matchBase(vocabulary: vocabulary, appProfiles: appProfiles)
        return dirty
    }

    /// Moves `base` forward for every entry these preferences and the ledger now agree on, whether
    /// both have it or neither does. An entry they still disagree on keeps its last common version.
    ///
    /// After a projection, call this only once the preferences are saved. A crash in between then
    /// leaves a synced word that isn't shown yet, never one that looks deleted.
    public mutating func matchBase(vocabulary: DictationVocabulary, appProfiles: DictationAppProfiles? = nil) {
        let local = values(vocabulary, appProfiles)
        base = base ?? [:]
        for (id, entry) in entries where Self.isTracked(id, appProfiles) && local[id] == entry.value {
            base?[id] = entry.value
        }
    }

    /// Drops from `base` every entry these preferences lack, so the next reconcile doesn't take it
    /// for a deletion and the next projection puts it back.
    ///
    /// Call this once at launch, before the first reconcile. Nothing deletes words while the app
    /// isn't running, so an entry missing then was lost with the preferences (a power cut, reset
    /// defaults) and must not be deleted on every device.
    public mutating func forgetMissingFromBase(vocabulary: DictationVocabulary, appProfiles: DictationAppProfiles? = nil) {
        let local = values(vocabulary, appProfiles)
        base = base?.filter { local[$0.key] != nil || !Self.isTracked($0.key, appProfiles) }
    }

    /// Replaces `base` with the preferences a Mac launched with, before its first reconcile. Nothing edits a
    /// Mac's dictionary while the app isn't running, but a second copy (a debug build shares the installed
    /// app's preferences) can save the older one it had. So only what changed since launch counts as local,
    /// and otherwise the ledger wins: a word deleted elsewhere is not added again. A word the ledger never
    /// saw stays out of the base, so it is still uploaded.
    ///
    /// The iPhone uses `forgetMissingFromBase` instead: its keyboard adds words while the app isn't running.
    public mutating func rebase(onto vocabulary: DictationVocabulary, appProfiles: DictationAppProfiles) {
        base = values(vocabulary, appProfiles).filter { entries[$0.key] != nil }
    }

    /// Whether the preferences changed an entry since it was last in step with the ledger. A missing
    /// entry is a deletion only if it was in the base. When both sides gained the same entry with
    /// different values, the ledger's stands.
    private static func isLocalChange(_ local: DictationValue?, base: DictationValue?, ledger: DictationValue?) -> Bool {
        guard local != base, local != ledger else { return false }
        return local == nil || base != nil || ledger == nil
    }

    /// The ledger entries the preferences still have to take on.
    private func remoteChanges(_ local: Values) -> [SyncedDictationEntry] {
        entries.values.filter {
            local[$0.id] != $0.value && !Self.isLocalChange(local[$0.id], base: base?[$0.id], ledger: $0.value)
        }
    }

    /// Brings `vocabulary` up to date with the ledger, entry by entry: adds and respells live ones
    /// and removes tombstoned ones. Words the ledger has never seen, and local changes it hasn't
    /// recorded yet, stay as they are.
    public func applyVocabulary(
        to vocabulary: inout DictationVocabulary,
        includingReplacement: (DictationReplacement) -> Bool = { _ in true }
    ) {
        var added = DictationVocabulary()
        for change in remoteChanges(values(vocabulary, nil)) {
            let termIndex = vocabulary.terms.firstIndex { SyncedDictationEntry.termID($0) == change.id }
            let ruleIndex = vocabulary.replacements.firstIndex { SyncedDictationEntry.replacementID($0.id) == change.id }
            switch change.value {
            case .term(let term):
                if let termIndex { vocabulary.terms[termIndex] = term } else { added.terms.append(term) }
            case .replacement(let from, let to):
                guard let id = SyncedDictationEntry.replacementUUID(change.id) else { continue }
                let rule = DictationReplacement(id: id, from: from, to: to)
                if let ruleIndex { vocabulary.replacements[ruleIndex] = rule } else if includingReplacement(rule) { added.replacements.append(rule) }
            case .profile:
                continue
            case nil:
                vocabulary.terms.removeAll { SyncedDictationEntry.termID($0) == change.id }
                if let ruleIndex { vocabulary.replacements.remove(at: ruleIndex) }
            }
        }
        added = added.alphabetized()
        vocabulary.terms += added.terms
        vocabulary.replacements += added.replacements
    }

    /// Applies the ledger to iPhone `KeyboardPreferences`, touching only the vocabulary, so concurrent
    /// edits to unrelated keyboard settings (autocorrect, style, warm duration) are never overwritten.
    /// A new replacement that could never apply is left out, as in `KeyboardPreferences.addReplacement`.
    public func applyVocabulary(to preferences: inout KeyboardPreferences) {
        applyVocabulary(to: &preferences.vocabulary) { $0.isUsable && !$0.isTooLong }
    }

    /// Brings a Mac's per-app profile overrides up to date with the ledger, by the same rules as `applyVocabulary`.
    public func applyAppProfiles(to profiles: inout DictationAppProfiles) {
        for change in remoteChanges(values(DictationVocabulary(), profiles)) where change.id.hasPrefix("dprof-") {
            let spelling = profiles.overrides.keys.first { SyncedDictationEntry.profileID($0) == change.id }
            if case .profile(let bundleID, let profile)? = change.value {
                profiles.overrides[spelling ?? bundleID] = profile
            } else if let spelling {
                profiles.overrides[spelling] = nil
            }
        }
    }

    // MARK: - Persistence

    public static func load(from url: URL) -> DictationSyncLedger {
        guard let data = try? Data(contentsOf: url),
              let file = try? AfterwordJSONCoding.makeDecoder().decode(LedgerFile.self, from: data) else { return DictationSyncLedger() }
        return file.ledger
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AfterwordJSONCoding.makeEncoder().encode(LedgerFile(self)).writePrivately(to: url)
    }
}

/// `DictationSyncLedger.json`: words, replacements and profiles in tables of their own, as every released build writes
/// it, so a device put back on an older one uploads nothing and brings no deleted word back.
private struct LedgerFile: Codable {
    struct Term: Codable { let id: String, term: String, modifiedAt: Date, deletedAt: Date? }
    struct Rule: Codable { let id: UUID, from: String, to: String, modifiedAt: Date, deletedAt: Date? }
    struct Profile: Codable { let id: String, bundleID: String, profile: DictationAppProfile?, modifiedAt: Date, deletedAt: Date? }
    struct Base: Codable { var terms: [String: String] = [:], replacements: [UUID: DictationReplacement] = [:], appProfiles: [String: DictationAppProfile] = [:] }
    var terms: [String: Term] = [:], replacements: [UUID: Rule] = [:], appProfiles: [String: Profile] = [:], base: Base?

    init(_ ledger: DictationSyncLedger) {
        for (id, entry) in ledger.entries {
            var term = "", from = "", to = "", profile: DictationAppProfile?
            switch entry.value {
            case .term(let live): term = live
            case .replacement(let old, let new): (from, to) = (old, new)
            case .profile(_, let live): profile = live
            case nil: break
            }
            let modifiedAt = entry.modifiedAt, deletedAt = entry.value == nil ? modifiedAt : nil
            if id.hasPrefix("dterm-") {
                terms[id] = Term(id: id, term: term, modifiedAt: modifiedAt, deletedAt: deletedAt)
            } else if id.hasPrefix("dprof-") {
                appProfiles[id] = Profile(id: id, bundleID: entry.bundleID ?? "", profile: profile, modifiedAt: modifiedAt, deletedAt: deletedAt)
            } else if let rule = SyncedDictationEntry.replacementUUID(id) {
                replacements[rule] = Rule(id: rule, from: from, to: to, modifiedAt: modifiedAt, deletedAt: deletedAt)
            }
        }
        guard let values = ledger.base else { return }
        var base = Base()
        for (id, value) in values {
            switch value {
            case .term(let term): base.terms[id] = term
            case .replacement(let from, let to):
                if let rule = SyncedDictationEntry.replacementUUID(id) { base.replacements[rule] = DictationReplacement(id: rule, from: from, to: to) }
            case .profile(_, let profile): base.appProfiles[id] = profile
            }
        }
        self.base = base
    }

    var ledger: DictationSyncLedger {
        var ledger = DictationSyncLedger()
        for t in terms.values { ledger.merge(.init(id: t.id, value: t.deletedAt == nil ? .term(t.term) : nil, modifiedAt: t.modifiedAt)) }
        for r in replacements.values {
            ledger.merge(.init(id: SyncedDictationEntry.replacementID(r.id), value: r.deletedAt == nil ? .replacement(from: r.from, to: r.to) : nil, modifiedAt: r.modifiedAt))
        }
        for p in appProfiles.values {
            let value = p.deletedAt == nil ? p.profile.map { DictationValue.profile(bundleID: p.bundleID, $0) } : nil
            ledger.merge(.init(id: p.id, value: value, modifiedAt: p.modifiedAt, bundleID: p.bundleID.isEmpty ? nil : p.bundleID))
        }
        guard let base else { return ledger }
        var values = base.terms.mapValues { DictationValue.term($0) }
        for (id, r) in base.replacements { values[SyncedDictationEntry.replacementID(id)] = .replacement(from: r.from, to: r.to) }
        for (id, profile) in base.appProfiles { values[id] = .profile(bundleID: appProfiles[id]?.bundleID ?? "", profile) }
        ledger.base = values
        return ledger
    }
}

extension DictationVocabulary {
    /// The order a synced dictionary is listed in: terms by name, replacements by what they replace.
    public func alphabetized() -> DictationVocabulary {
        DictationVocabulary(
            terms: terms.sorted { $0.localizedStandardCompare($1) == .orderedAscending },
            replacements: replacements.sorted {
                if $0.from.caseInsensitiveCompare($1.from) != .orderedSame {
                    return $0.from.localizedStandardCompare($1.from) == .orderedAscending
                }
                return $0.id.uuidString < $1.id.uuidString
            }
        )
    }
}
