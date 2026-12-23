import CryptoKit
import Foundation

/// Per-entry CloudKit-syncable personal dictionary term (stored in the `Library` zone only,
/// never triggering audio downloads — Invariant #3).
public struct SyncedDictationTerm: Codable, Equatable, Sendable, Identifiable {
    /// Deterministic record key (`dterm-<16-hex>` from lowercased canonical term), so adding the
    /// same term on Mac and iPhone converges to a single CloudKit record.
    public let id: String
    /// Exact user spelling when live; empty when tombstoned.
    public var term: String
    public var modifiedAt: Date
    public var deletedAt: Date?

    public init(id: String, term: String, modifiedAt: Date, deletedAt: Date? = nil) {
        self.id = id
        self.term = term
        self.modifiedAt = AfterwordJSONCoding.millisecondRounded(modifiedAt)
        self.deletedAt = deletedAt.map(AfterwordJSONCoding.millisecondRounded)
    }

    public var isDeleted: Bool { deletedAt != nil }

    public static func recordKey(for term: String) -> String {
        let normalized = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "dterm-\(hex)"
    }

    /// Deterministic LWW merge (deletes win ties so stale copies never resurrect a removed term;
    /// an intentional future re-add with strictly newer `modifiedAt` can revive it).
    public func merged(with other: SyncedDictationTerm) -> SyncedDictationTerm {
        if other.modifiedAt > modifiedAt { return other }
        if modifiedAt > other.modifiedAt { return self }
        if isDeleted != other.isDeleted {
            return isDeleted ? self : other
        }
        return term <= other.term ? self : other
    }
}

/// Per-entry CloudKit-syncable word replacement (`drep-<uuid>` in the `Library` zone).
public struct SyncedDictationReplacement: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var from: String
    public var to: String
    public var modifiedAt: Date
    public var deletedAt: Date?

    public init(id: UUID, from: String, to: String, modifiedAt: Date, deletedAt: Date? = nil) {
        self.id = id
        self.from = from
        self.to = to
        self.modifiedAt = AfterwordJSONCoding.millisecondRounded(modifiedAt)
        self.deletedAt = deletedAt.map(AfterwordJSONCoding.millisecondRounded)
    }

    public var isDeleted: Bool { deletedAt != nil }

    public var recordKey: String {
        "drep-\(id.uuidString.lowercased())"
    }

    public func merged(with other: SyncedDictationReplacement) -> SyncedDictationReplacement {
        if other.modifiedAt > modifiedAt { return other }
        if modifiedAt > other.modifiedAt { return self }
        if isDeleted != other.isDeleted {
            return isDeleted ? self : other
        }
        return self
    }
}

/// Per-entry CloudKit-syncable per-app profile override (`dprof-<16-hex>` in the `Library` zone).
public struct SyncedDictationAppProfile: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let bundleID: String
    public var profile: DictationAppProfile?
    public var modifiedAt: Date
    public var deletedAt: Date?

    public init(
        bundleID: String,
        profile: DictationAppProfile?,
        modifiedAt: Date,
        deletedAt: Date? = nil
    ) {
        self.id = Self.recordKey(forBundleID: bundleID)
        self.bundleID = bundleID
        self.profile = profile
        self.modifiedAt = AfterwordJSONCoding.millisecondRounded(modifiedAt)
        self.deletedAt = deletedAt.map(AfterwordJSONCoding.millisecondRounded)
    }

    public var isDeleted: Bool { deletedAt != nil || profile == nil }

    public static func recordKey(forBundleID bundleID: String) -> String {
        let normalized = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "dprof-\(hex)"
    }

    public func merged(with other: SyncedDictationAppProfile) -> SyncedDictationAppProfile {
        if other.modifiedAt > modifiedAt { return other }
        if modifiedAt > other.modifiedAt { return self }
        if isDeleted != other.isDeleted {
            return isDeleted ? self : other
        }
        return self
    }
}

/// Durable local ledger of synced personal dictionary entries and per-app profile overrides.
///
/// Tracks per-entry timestamps and tombstones so edits and deletions merge cleanly across Mac and
/// iPhone via the CloudKit `Library` zone, and projects updates into both `MacDictationPreferences`
/// and iPhone `KeyboardPreferences` (through targeted `KeyboardBridge.updatePreferences` mutations).
///
/// Local changes are found with a three-way merge: the preferences against the ledger, with `base`
/// as their last common version. So a synced word the preferences don't show yet is never taken for
/// a deletion, and a word the ledger hasn't seen yet is never removed from the preferences.
public struct DictationSyncLedger: Codable, Equatable, Sendable {
    /// What this device's preferences held, entry by entry, the last time they matched the ledger.
    public struct Base: Codable, Equatable, Sendable {
        var terms: [String: String] = [:]
        var replacements: [UUID: DictationReplacement] = [:]
        var appProfiles: [String: DictationAppProfile] = [:]
    }

    public var terms: [String: SyncedDictationTerm]
    public var replacements: [UUID: SyncedDictationReplacement]
    public var appProfiles: [String: SyncedDictationAppProfile]
    /// Stays on this device (never uploaded). Nil in a ledger written by an older build, where
    /// nothing counts as a local deletion until the preferences have matched the ledger once.
    public var base: Base?

    public init(
        terms: [String: SyncedDictationTerm] = [:],
        replacements: [UUID: SyncedDictationReplacement] = [:],
        appProfiles: [String: SyncedDictationAppProfile] = [:]
    ) {
        self.terms = terms
        self.replacements = replacements
        self.appProfiles = appProfiles
    }

    public struct DirtyKeys: Equatable, Sendable {
        public var termKeys: Set<String> = []
        public var replacementIDs: Set<UUID> = []
        public var profileKeys: Set<String> = []

        public var isEmpty: Bool {
            termKeys.isEmpty && replacementIDs.isEmpty && profileKeys.isEmpty
        }

        public init(
            termKeys: Set<String> = [],
            replacementIDs: Set<UUID> = [],
            profileKeys: Set<String> = []
        ) {
            self.termKeys = termKeys
            self.replacementIDs = replacementIDs
            self.profileKeys = profileKeys
        }
    }

    // MARK: - Remote merges

    @discardableResult
    public mutating func merge(remoteTerm: SyncedDictationTerm) -> Bool {
        if let existing = terms[remoteTerm.id] {
            let merged = existing.merged(with: remoteTerm)
            guard merged != existing else { return false }
            terms[remoteTerm.id] = merged
            return true
        }
        terms[remoteTerm.id] = remoteTerm
        return true
    }

    @discardableResult
    public mutating func merge(remoteReplacement: SyncedDictationReplacement) -> Bool {
        if let existing = replacements[remoteReplacement.id] {
            let merged = existing.merged(with: remoteReplacement)
            guard merged != existing else { return false }
            replacements[remoteReplacement.id] = merged
            return true
        }
        replacements[remoteReplacement.id] = remoteReplacement
        return true
    }

    @discardableResult
    public mutating func merge(remoteProfile: SyncedDictationAppProfile) -> Bool {
        if let existing = appProfiles[remoteProfile.id] {
            let merged = existing.merged(with: remoteProfile)
            guard merged != existing else { return false }
            appProfiles[remoteProfile.id] = merged
            return true
        }
        appProfiles[remoteProfile.id] = remoteProfile
        return true
    }

    // MARK: - Local reconciliation

    /// Records what changed in a device's vocabulary and optional profile overrides since they last
    /// matched the ledger: additions, edits, and tombstones for entries that were in `base` and are
    /// gone. Returns the keys that need CloudKit upload.
    @discardableResult
    public mutating func reconcileLocal(
        vocabulary: DictationVocabulary,
        appProfiles localProfiles: DictationAppProfiles? = nil,
        now: Date = Date()
    ) -> DirtyKeys {
        let stamp = AfterwordJSONCoding.millisecondRounded(now)
        func nextStamp(after previous: Date?) -> Date {
            previous.map { max(stamp, $0.addingTimeInterval(0.001)) } ?? stamp
        }
        var dirty = DirtyKeys()

        // 1. Terms
        let localTerms = Self.termsByKey(vocabulary)
        for key in Set(terms.keys).union(localTerms.keys) {
            let local = localTerms[key]
            guard Self.isLocalChange(local, base: base?.terms[key], ledger: liveTerm(key)) else { continue }
            let modifiedAt = nextStamp(after: terms[key]?.modifiedAt)
            terms[key] = SyncedDictationTerm(
                id: key,
                term: local ?? "",
                modifiedAt: modifiedAt,
                deletedAt: local == nil ? modifiedAt : nil
            )
            dirty.termKeys.insert(key)
        }

        // 2. Replacements
        let localReplacements = Self.replacementsByID(vocabulary)
        for id in Set(replacements.keys).union(localReplacements.keys) {
            let local = localReplacements[id]
            guard Self.isLocalChange(local, base: base?.replacements[id], ledger: liveReplacement(id)) else { continue }
            let modifiedAt = nextStamp(after: replacements[id]?.modifiedAt)
            replacements[id] = SyncedDictationReplacement(
                id: id,
                from: local?.from ?? "",
                to: local?.to ?? "",
                modifiedAt: modifiedAt,
                deletedAt: local == nil ? modifiedAt : nil
            )
            dirty.replacementIDs.insert(id)
        }

        // 3. Per-app profiles (Mac only; iPhone passes `nil` so it never tombstones Mac profiles).
        if let localProfiles {
            let localOverrides = Self.overridesByKey(localProfiles)
            for key in Set(appProfiles.keys).union(localOverrides.keys) {
                let local = localOverrides[key]
                guard Self.isLocalChange(local?.profile, base: base?.appProfiles[key], ledger: liveProfile(key)),
                      let bundleID = local?.bundleID ?? appProfiles[key]?.bundleID else { continue }
                let modifiedAt = nextStamp(after: appProfiles[key]?.modifiedAt)
                appProfiles[key] = SyncedDictationAppProfile(
                    bundleID: bundleID,
                    profile: local?.profile,
                    modifiedAt: modifiedAt,
                    deletedAt: local == nil ? modifiedAt : nil
                )
                dirty.profileKeys.insert(key)
            }
        }

        matchBase(vocabulary: vocabulary, appProfiles: localProfiles)
        return dirty
    }

    /// Moves `base` forward for every entry these preferences and the ledger now agree on, whether
    /// both have it or neither does. An entry they still disagree on keeps its last common version.
    ///
    /// After a projection, call this only once the preferences are saved. A crash in between then
    /// leaves a synced word that isn't shown yet, never one that looks deleted.
    public mutating func matchBase(vocabulary: DictationVocabulary, appProfiles localProfiles: DictationAppProfiles? = nil) {
        var matched = base ?? Base()
        let localTerms = Self.termsByKey(vocabulary)
        for key in terms.keys where localTerms[key] == liveTerm(key) {
            matched.terms[key] = localTerms[key]
        }
        let localReplacements = Self.replacementsByID(vocabulary)
        for id in replacements.keys where localReplacements[id] == liveReplacement(id) {
            matched.replacements[id] = localReplacements[id]
        }
        if let localProfiles {
            let localOverrides = Self.overridesByKey(localProfiles)
            for key in appProfiles.keys where localOverrides[key]?.profile == liveProfile(key) {
                matched.appProfiles[key] = localOverrides[key]?.profile
            }
        }
        base = matched
    }

    /// Drops from `base` every entry these preferences lack, so the next reconcile doesn't take it
    /// for a deletion and the next projection puts it back.
    ///
    /// Call this once at launch, before the first reconcile. Nothing deletes words while the app
    /// isn't running, so an entry missing then was lost with the preferences (a power cut, reset
    /// defaults) and must not be deleted on every device.
    public mutating func forgetMissingFromBase(vocabulary: DictationVocabulary, appProfiles localProfiles: DictationAppProfiles? = nil) {
        guard var known = base else { return }
        let localTerms = Self.termsByKey(vocabulary)
        known.terms = known.terms.filter { localTerms[$0.key] != nil }
        let localReplacements = Self.replacementsByID(vocabulary)
        known.replacements = known.replacements.filter { localReplacements[$0.key] != nil }
        if let localProfiles {
            let localOverrides = Self.overridesByKey(localProfiles)
            known.appProfiles = known.appProfiles.filter { localOverrides[$0.key] != nil }
        }
        base = known
    }

    /// Replaces `base` with the preferences a Mac launched with, before its first reconcile. Nothing edits a
    /// Mac's dictionary while the app isn't running, but a second copy (a debug build shares the installed
    /// app's preferences) can save the older one it had. So only what changed since launch counts as local,
    /// and otherwise the ledger wins: a word deleted elsewhere is not added again. A word the ledger never
    /// saw stays out of the base, so it is still uploaded.
    ///
    /// The iPhone uses `forgetMissingFromBase` instead: its keyboard adds words while the app isn't running.
    public mutating func rebase(onto vocabulary: DictationVocabulary, appProfiles localProfiles: DictationAppProfiles) {
        base = Base(
            terms: Self.termsByKey(vocabulary).filter { terms[$0.key] != nil },
            replacements: Self.replacementsByID(vocabulary).filter { replacements[$0.key] != nil },
            appProfiles: Self.overridesByKey(localProfiles).filter { appProfiles[$0.key] != nil }.mapValues(\.profile)
        )
    }

    /// Whether the preferences changed an entry since it was last in step with the ledger. A missing
    /// entry is a deletion only if it was in the base. When both sides gained the same entry with
    /// different values, the ledger's stands.
    private static func isLocalChange<Value: Equatable>(_ local: Value?, base: Value?, ledger: Value?) -> Bool {
        guard local != base, local != ledger else { return false }
        return local == nil || base != nil || ledger == nil
    }

    /// Whether the preferences still have to take the ledger's version of an entry.
    private static func isRemoteChange<Value: Equatable>(_ local: Value?, base: Value?, ledger: Value?) -> Bool {
        local != ledger && !isLocalChange(local, base: base, ledger: ledger)
    }

    private func liveTerm(_ key: String) -> String? {
        guard let entry = terms[key], !entry.isDeleted else { return nil }
        let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? nil : term
    }

    private func liveReplacement(_ id: UUID) -> DictationReplacement? {
        guard let entry = replacements[id], !entry.isDeleted else { return nil }
        return DictationReplacement(id: id, from: entry.from, to: entry.to)
    }

    private func liveProfile(_ key: String) -> DictationAppProfile? {
        guard let entry = appProfiles[key], !entry.isDeleted else { return nil }
        return entry.profile
    }

    private static func termsByKey(_ vocabulary: DictationVocabulary) -> [String: String] {
        Dictionary(vocabulary.cleanedTerms.map { (SyncedDictationTerm.recordKey(for: $0), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func replacementsByID(_ vocabulary: DictationVocabulary) -> [UUID: DictationReplacement] {
        Dictionary(vocabulary.replacements.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func overridesByKey(_ profiles: DictationAppProfiles) -> [String: (bundleID: String, profile: DictationAppProfile)] {
        Dictionary(
            profiles.overrides.sorted { $0.key < $1.key }.map { (SyncedDictationAppProfile.recordKey(forBundleID: $0.key), (bundleID: $0.key, profile: $0.value)) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - Projections

    public func projectedVocabulary() -> DictationVocabulary {
        DictationVocabulary(
            terms: terms.keys.compactMap(liveTerm),
            replacements: replacements.keys.compactMap(liveReplacement)
        ).alphabetized()
    }

    public func projectedAppProfiles() -> DictationAppProfiles {
        var overrides: [String: DictationAppProfile] = [:]
        for entry in appProfiles.values where !entry.isDeleted {
            if let profile = entry.profile {
                overrides[entry.bundleID] = profile
            }
        }
        return DictationAppProfiles(overrides: overrides)
    }

    /// Brings `vocabulary` up to date with the ledger, entry by entry: adds and respells live ones
    /// and removes tombstoned ones. Words the ledger has never seen, and local changes it hasn't
    /// recorded yet, stay as they are.
    public func applyVocabulary(
        to vocabulary: inout DictationVocabulary,
        includingReplacement: (DictationReplacement) -> Bool = { _ in true }
    ) {
        let desired = projectedVocabulary()

        let localTerms = Self.termsByKey(vocabulary)
        let changedTermKeys = Set(terms.keys.filter {
            Self.isRemoteChange(localTerms[$0], base: base?.terms[$0], ledger: liveTerm($0))
        })
        vocabulary.terms.removeAll {
            let key = SyncedDictationTerm.recordKey(for: $0)
            return changedTermKeys.contains(key) && liveTerm(key) == nil
        }
        for term in desired.terms {
            let key = SyncedDictationTerm.recordKey(for: term)
            guard changedTermKeys.contains(key) else { continue }
            // Update exact casing if changed, or add if missing.
            if let index = vocabulary.terms.firstIndex(where: { SyncedDictationTerm.recordKey(for: $0) == key }) {
                vocabulary.terms[index] = term
            } else {
                vocabulary.terms.append(term)
            }
        }

        let localReplacements = Self.replacementsByID(vocabulary)
        let changedReplacementIDs = Set(replacements.keys.filter {
            Self.isRemoteChange(localReplacements[$0], base: base?.replacements[$0], ledger: liveReplacement($0))
        })
        vocabulary.replacements.removeAll { changedReplacementIDs.contains($0.id) && liveReplacement($0.id) == nil }
        for replacement in desired.replacements where changedReplacementIDs.contains(replacement.id) {
            if let index = vocabulary.replacements.firstIndex(where: { $0.id == replacement.id }) {
                vocabulary.replacements[index] = replacement
            } else if includingReplacement(replacement) {
                vocabulary.replacements.append(replacement)
            }
        }
    }

    /// Applies the ledger to iPhone `KeyboardPreferences`, touching only the vocabulary, so concurrent
    /// edits to unrelated keyboard settings (autocorrect, style, warm duration) are never overwritten.
    /// A new replacement that could never apply is left out, as in `KeyboardPreferences.addReplacement`.
    public func applyVocabulary(to preferences: inout KeyboardPreferences) {
        applyVocabulary(to: &preferences.vocabulary) { $0.isUsable && !$0.isTooLong }
    }

    /// Brings a Mac's per-app profile overrides up to date with the ledger, by the same rules as
    /// `applyVocabulary`.
    public func applyAppProfiles(to profiles: inout DictationAppProfiles) {
        let localOverrides = Self.overridesByKey(profiles)
        for (key, entry) in appProfiles {
            let local = localOverrides[key]
            let profile = liveProfile(key)
            guard Self.isRemoteChange(local?.profile, base: base?.appProfiles[key], ledger: profile) else { continue }
            profiles.overrides[local?.bundleID ?? entry.bundleID] = profile
        }
    }

    // MARK: - Persistence

    public static func load(from url: URL) -> DictationSyncLedger {
        guard let data = try? Data(contentsOf: url),
              let ledger = try? AfterwordJSONCoding.makeDecoder().decode(DictationSyncLedger.self, from: data) else {
            return DictationSyncLedger()
        }
        return ledger
    }

    public func save(to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try AfterwordJSONCoding.makeEncoder().encode(self)
        try data.write(to: url, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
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
