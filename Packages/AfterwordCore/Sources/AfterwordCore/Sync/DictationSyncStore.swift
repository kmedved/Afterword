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
public struct DictationSyncLedger: Codable, Equatable, Sendable {
    public var terms: [String: SyncedDictationTerm]
    public var replacements: [UUID: SyncedDictationReplacement]
    public var appProfiles: [String: SyncedDictationAppProfile]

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

    /// Diffs a device's current vocabulary and optional profile overrides against the ledger,
    /// recording additions, edits, and tombstones, and returns the keys that need CloudKit upload.
    @discardableResult
    public mutating func reconcileLocal(
        vocabulary: DictationVocabulary,
        appProfiles localProfiles: DictationAppProfiles? = nil,
        now: Date = Date()
    ) -> DirtyKeys {
        let stamp = AfterwordJSONCoding.millisecondRounded(now)
        var dirty = DirtyKeys()

        // 1. Terms
        var liveTermKeys: Set<String> = []
        for term in vocabulary.cleanedTerms {
            let key = SyncedDictationTerm.recordKey(for: term)
            liveTermKeys.insert(key)
            if let existing = terms[key] {
                if existing.isDeleted || existing.term != term {
                    terms[key] = SyncedDictationTerm(id: key, term: term, modifiedAt: max(stamp, existing.modifiedAt.addingTimeInterval(0.001)))
                    dirty.termKeys.insert(key)
                }
            } else {
                terms[key] = SyncedDictationTerm(id: key, term: term, modifiedAt: stamp)
                dirty.termKeys.insert(key)
            }
        }
        for (key, existing) in terms where !existing.isDeleted && !liveTermKeys.contains(key) {
            let nextStamp = max(stamp, existing.modifiedAt.addingTimeInterval(0.001))
            terms[key] = SyncedDictationTerm(id: key, term: "", modifiedAt: nextStamp, deletedAt: nextStamp)
            dirty.termKeys.insert(key)
        }

        // 2. Replacements
        var liveReplacementIDs: Set<UUID> = []
        for replacement in vocabulary.replacements {
            liveReplacementIDs.insert(replacement.id)
            if let existing = replacements[replacement.id] {
                if existing.isDeleted || existing.from != replacement.from || existing.to != replacement.to {
                    let nextStamp = max(stamp, existing.modifiedAt.addingTimeInterval(0.001))
                    replacements[replacement.id] = SyncedDictationReplacement(
                        id: replacement.id,
                        from: replacement.from,
                        to: replacement.to,
                        modifiedAt: nextStamp
                    )
                    dirty.replacementIDs.insert(replacement.id)
                }
            } else {
                replacements[replacement.id] = SyncedDictationReplacement(
                    id: replacement.id,
                    from: replacement.from,
                    to: replacement.to,
                    modifiedAt: stamp
                )
                dirty.replacementIDs.insert(replacement.id)
            }
        }
        for (id, existing) in replacements where !existing.isDeleted && !liveReplacementIDs.contains(id) {
            let nextStamp = max(stamp, existing.modifiedAt.addingTimeInterval(0.001))
            replacements[id] = SyncedDictationReplacement(id: id, from: "", to: "", modifiedAt: nextStamp, deletedAt: nextStamp)
            dirty.replacementIDs.insert(id)
        }

        // 3. Per-app profiles (Mac only; iPhone passes `nil` so it never tombstones Mac profiles).
        if let localProfiles {
            var liveProfileKeys: Set<String> = []
            for (bundleID, profile) in localProfiles.overrides {
                let key = SyncedDictationAppProfile.recordKey(forBundleID: bundleID)
                liveProfileKeys.insert(key)
                if let existing = appProfiles[key] {
                    if existing.isDeleted || existing.profile != profile {
                        let nextStamp = max(stamp, existing.modifiedAt.addingTimeInterval(0.001))
                        appProfiles[key] = SyncedDictationAppProfile(bundleID: bundleID, profile: profile, modifiedAt: nextStamp)
                        dirty.profileKeys.insert(key)
                    }
                } else {
                    appProfiles[key] = SyncedDictationAppProfile(bundleID: bundleID, profile: profile, modifiedAt: stamp)
                    dirty.profileKeys.insert(key)
                }
            }
            for (key, existing) in appProfiles where !existing.isDeleted && !liveProfileKeys.contains(key) {
                let nextStamp = max(stamp, existing.modifiedAt.addingTimeInterval(0.001))
                appProfiles[key] = SyncedDictationAppProfile(
                    bundleID: existing.bundleID,
                    profile: nil,
                    modifiedAt: nextStamp,
                    deletedAt: nextStamp
                )
                dirty.profileKeys.insert(key)
            }
        }

        return dirty
    }

    // MARK: - Projections

    public func projectedVocabulary() -> DictationVocabulary {
        let liveTerms = terms.values
            .filter { !$0.isDeleted && !$0.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.term.localizedStandardCompare($1.term) == .orderedAscending }
            .map(\.term)
        let liveReplacements = replacements.values
            .filter { !$0.isDeleted }
            .sorted {
                if $0.from.caseInsensitiveCompare($1.from) != .orderedSame {
                    return $0.from.localizedStandardCompare($1.from) == .orderedAscending
                }
                return $0.id.uuidString < $1.id.uuidString
            }
            .map { DictationReplacement(id: $0.id, from: $0.from, to: $0.to) }
        return DictationVocabulary(terms: liveTerms, replacements: liveReplacements)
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

    /// Applies the ledger's live vocabulary to iPhone `KeyboardPreferences` using the targeted
    /// mutations (`addTerm`, `removeTerms`, `addReplacement`, `removeReplacements`) so concurrent
    /// edits to unrelated keyboard settings (autocorrect, style, warm duration) are never overwritten.
    public func applyVocabulary(to preferences: inout KeyboardPreferences) {
        let desired = projectedVocabulary()
        let desiredTermKeys = Set(desired.cleanedTerms.map { $0.lowercased() })
        let termsToRemove = preferences.vocabulary.terms.filter { !desiredTermKeys.contains($0.lowercased()) }
        if !termsToRemove.isEmpty {
            preferences.removeTerms(termsToRemove)
        }
        for term in desired.cleanedTerms {
            // Update exact casing if changed, or add if missing.
            if let idx = preferences.vocabulary.terms.firstIndex(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) {
                if preferences.vocabulary.terms[idx] != term {
                    preferences.vocabulary.terms[idx] = term
                }
            } else {
                preferences.addTerm(term)
            }
        }

        let desiredReplacementByID = Dictionary(uniqueKeysWithValues: desired.replacements.map { ($0.id, $0) })
        let idsToRemove = Set(preferences.vocabulary.replacements.map(\.id)).subtracting(desiredReplacementByID.keys)
        if !idsToRemove.isEmpty {
            preferences.removeReplacements(ids: idsToRemove)
        }
        for replacement in desired.replacements {
            if let idx = preferences.vocabulary.replacements.firstIndex(where: { $0.id == replacement.id }) {
                if preferences.vocabulary.replacements[idx] != replacement {
                    preferences.vocabulary.replacements[idx] = replacement
                }
            } else {
                preferences.addReplacement(replacement)
            }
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
