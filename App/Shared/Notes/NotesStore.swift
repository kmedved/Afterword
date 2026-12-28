// SPDX-License-Identifier: GPL-3.0-or-later
// The notes model of DARKO Notes (DEC-113), without its lock screen, passwords and backup folder.

#if os(iOS)
import AfterwordCore
import ImageIO
import Observation
import UIKit
import UniformTypeIdentifiers
import VaultCore

struct AlertMessage: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
}

enum NotesStoreError: LocalizedError {
    case closed

    var errorDescription: String? { "Notes aren’t open right now. Try again in a moment." }
}

enum NoteFilter: Hashable {
    case all
    case unfiled
    case topic(UUID)
}

/// How a list of notes is ordered.
enum NoteSort: Hashable {
    case modified
    case created
    case title
    /// By a field (definition ID); notes without a value go last.
    case field(UUID)
}

/// A one-tap filter on a field.
enum NoteFieldFilter: Hashable {
    case ratingAtLeast(UUID, Int)
    case isYes(UUID)
    case isNo(UUID)
    case equals(UUID, String)
    case numberAtLeast(UUID, Decimal)
    case numberAtMost(UUID, Decimal)
    /// A date field on or after a `YYYY-MM-DD` day.
    case dateOnOrAfter(UUID, String)
    case hasValue(UUID)
    case noValue(UUID)

    var fieldID: UUID {
        switch self {
        case .ratingAtLeast(let id, _), .isYes(let id), .isNo(let id), .equals(let id, _), .numberAtLeast(let id, _),
             .numberAtMost(let id, _), .dateOnOrAfter(let id, _), .hasValue(let id), .noValue(let id): id
        }
    }

    func matches(_ note: NoteContent) -> Bool {
        let value = note.property(fieldID)?.data
        switch (self, value) {
        case (.noValue, let value): return value == nil
        case (_, nil): return false
        case (.hasValue, _): return true
        case (.ratingAtLeast(_, let minimum), .rating(let stars)?): return stars >= minimum
        case (.isYes, .bool(let yes)?): return yes
        case (.isNo, .bool(let yes)?): return !yes
        case (.equals(_, let option), .select(let chosen)?): return chosen == option
        case (.numberAtLeast(_, let minimum), .number(let text)?):
            return (Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) ?? 0) >= minimum
        case (.numberAtMost(_, let maximum), .number(let text)?):
            return (Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) ?? 0) <= maximum
        case (.dateOnOrAfter(_, let day), .date(let text)?): return text >= day
        default: return false
        }
    }
}

/// How notes look on this iPhone.
@MainActor @Observable
final class NotesSettings {
    enum NoteFont: Int, CaseIterable, Identifiable {
        case system, serif, mono

        var id: Int { rawValue }

        var label: String {
            switch self {
            case .system: "System"
            case .serif: "Serif"
            case .mono: "Monospaced"
            }
        }
    }

    /// Ruling drawn behind the text.
    enum PaperStyle: Int, CaseIterable, Identifiable {
        case plain, ruled, grid

        var id: Int { rawValue }

        var label: String {
            switch self {
            case .plain: "Plain"
            case .ruled: "Ruled"
            case .grid: "Grid"
            }
        }

        var systemImage: String {
            switch self {
            case .plain: "doc"
            case .ruled: "line.3.horizontal"
            case .grid: "grid"
            }
        }
    }

    var noteFont: NoteFont {
        didSet {
            defaults.set(noteFont.rawValue, forKey: "notes.noteFont")
            applyFont()
        }
    }
    var paperStyle: PaperStyle {
        didSet { defaults.set(paperStyle.rawValue, forKey: "notes.paperStyle") }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        noteFont = NoteFont(rawValue: defaults.integer(forKey: "notes.noteFont")) ?? .system
        paperStyle = PaperStyle(rawValue: defaults.integer(forKey: "notes.paperStyle")) ?? .plain
        applyFont()
    }

    private func applyFont() {
        MarkdownHighlighter.design = switch noteFont {
        case .system: .default
        case .serif: .serif
        case .mono: .monospaced
        }
    }
}

/// Notes on iPhone. Owns the open `Vault`, on the main actor, and the decrypted items.
///
/// The vault opens by itself when Afterword comes forward, with the key in the Keychain, and there is no lock screen. Its files can't
/// be read while the iPhone is locked, so it closes then and opens again afterwards; what's on screen stays there.
/// Nothing else in Afterword waits for it.
@MainActor @Observable
final class NotesStore {
    enum Phase: Equatable {
        case opening
        /// There is no vault yet: start one, or move in from DARKO Notes.
        case setup
        case restoring
        case open
        /// There is a vault, and none of the Keychain's keys opens it.
        case needsRecoveryKey
        case unavailable(String)
    }

    private(set) var phase = Phase.opening
    private(set) var items: [UUID: Item] = [:] {
        didSet { childIndexCache = nil }
    }
    let settings: NotesSettings
    var alert: AlertMessage?

    /// Topics shown as a table (for this session only).
    var tableTopics = Set<UUID>()
    /// Parent pages whose sub-pages are expanded in section lists (this session only).
    var expandedParentPages = Set<UUID>()
    /// Set when a new note should open its photo or file picker right away.
    var pendingAttachmentPicker: (noteID: UUID, picker: AttachmentPicker)?

    /// Deleted notes that can still be restored, newest deletion first.
    private(set) var deletedNotes: [DeletedItem] = []
    /// Bumped for a note whose text was replaced from outside the editor (restoring a version), so its editor reloads.
    private(set) var editorReloads: [UUID: Int] = [:]
    /// Attachments being encrypted, by note, for a progress row.
    private(set) var importingAttachments: [UUID: Int] = [:]
    /// The words of a vault just started here, until they've been written down. Kept nowhere else.
    var newRecoveryPhrase: RecoveryPhrase?
    /// The receipt of a restore that just finished, until it's dismissed.
    var finishedMigration: MigrationReceipt?

    @ObservationIgnored private let folder: NotesFolder
    @ObservationIgnored private let keys: NotesKeyStore
    @ObservationIgnored private let log: AppLog
    @ObservationIgnored private var vault: Vault?
    /// Set once the window has asked for notes: a launch in the background never opens them.
    @ObservationIgnored private var wantsOpen = false
    @ObservationIgnored private var thumbnailCache = [UUID: UIImage]()
    /// Attachment files exports are reading right now (counted, since two can overlap), so cleanup leaves them alone.
    @ObservationIgnored private var exportingBlobCounts = [UUID: Int]()
    /// Notes with typing that isn't in the vault yet.
    @ObservationIgnored private var pendingDrafts = Set<UUID>()
    /// Notes with a draft in the vault that isn't a saved version yet.
    @ObservationIgnored private var drafted = Set<UUID>()
    /// Notes created this session that have never been committed.
    @ObservationIgnored private var uncommittedNewNotes = Set<UUID>()
    @ObservationIgnored private var draftTask: Task<Void, Never>?
    @ObservationIgnored private var idleCommitTasks: [UUID: Task<Void, Never>] = [:]

    static let draftDelay: Duration = .milliseconds(600)
    static let idleCommitDelay: Duration = .seconds(300)

    init(rootURL: URL, synchronizesKeys: Bool, defaults: UserDefaults, log: AppLog) {
        folder = NotesFolder(appRoot: rootURL)
        keys = NotesKeyStore(synchronizes: synchronizesKeys)
        settings = NotesSettings(defaults: defaults)
        self.log = log
        let center = NotificationCenter.default
        // Never removed: the store lives as long as the app.
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reopenIfNeeded() }
            }
        }
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        }
        _ = center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    // MARK: - Opening and closing

    /// Opens the vault if there is one. Called when Afterword's window appears; retried each time it comes forward.
    func open() {
        wantsOpen = true
        guard vault == nil, phase != .restoring, UIApplication.shared.isProtectedDataAvailable else { return }
        sweepInterruptedRestores()
        guard Vault.exists(in: folder.vault) else {
            phase = .setup
            return
        }
        do {
            let header = try Vault.readHeader(in: folder.vault)
            let stored = keys.load(vaultID: header.vaultID, recoveryKeyID: header.recoveryKeyID)
            guard let opened = try OpenVault.open(in: folder.vault, trying: stored.candidates, deviceID: try keys.deviceID()) else {
                // The iCloud copy can arrive minutes after a new iPhone is set up: tried again on each activation.
                if let problem = stored.problem { throw problem }
                phase = .needsRecoveryKey
                return
            }
            do {
                try keys.repair(stored, with: opened.masterKeyCopy(), vaultID: header.vaultID, recoveryKeyID: header.recoveryKeyID)
            } catch {
                log.warning("Notes: couldn't write back a missing keychain copy: \(error.localizedDescription)")
            }
            didOpen(opened)
        } catch {
            log.error("Notes didn't open: \(message(for: error))")
            phase = .unavailable(message(for: error))
        }
    }

    /// Opens again after the iPhone was locked, or after a problem.
    private func reopenIfNeeded() {
        if wantsOpen { open() }
    }

    /// Opens a vault whose Keychain copies are both gone, and puts them back.
    func open(with phrase: RecoveryPhrase) throws {
        guard vault == nil else { return }
        let opened = try Vault.open(in: folder.vault, unlocking: .recoveryPhrase(phrase), deviceID: keys.deviceID())
        do {
            try keys.save(opened.masterKeyCopy(), vaultID: opened.vaultID, recoveryKeyID: opened.header.recoveryKeyID)
        } catch {
            opened.close()
            throw error
        }
        didOpen(opened)
    }

    /// Starts an empty vault. Its key is in the Keychain before anything can be written in it.
    func startEmpty() {
        guard vault == nil, !Vault.exists(in: folder.vault) else { return }
        do {
            try folder.prepare()
            let phrase = RecoveryPhrase.generate()
            let created = try OpenVault.create(in: folder.vault, recoveryPhrase: phrase, deviceID: keys.deviceID())
            do {
                try keys.save(created.masterKeyCopy(), vaultID: created.vaultID, recoveryKeyID: created.header.recoveryKeyID)
            } catch {
                // Nothing was ever written in it.
                created.close()
                try? FileManager.default.removeItem(at: folder.vault)
                throw error
            }
            didOpen(created)
            newRecoveryPhrase = phrase
        } catch {
            alert = AlertMessage(title: "Couldn’t Start Notes", message: message(for: error))
        }
    }

    /// Moves in from DARKO Notes (`NotesMigration`). Only while there are no notes here: an empty vault is set aside,
    /// never one that has held anything.
    func restore(archive: URL, phrase: RecoveryPhrase?) async throws {
        guard phase != .restoring else { return }
        var setAside: URL?
        if let vault {
            guard try vault.isUnused() else { throw VaultError.invalidArgument("there are already notes here; nothing was replaced") }
            close()
            let aside = folder.root.appendingPathComponent("Unused-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.moveItem(at: folder.vault, to: aside)
            setAside = aside
        }
        phase = .restoring
        // Locking would close the files being written.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        do {
            let receipt = try await NotesMigration.restore(archive: archive, phrase: phrase, keys: keys, folder: folder)
            phase = .opening
            open()
            finishedMigration = receipt
            log.info("Notes: restored \(receipt.inventory.liveItemCount) items and \(receipt.inventory.revisions.count) versions, receipt \(receipt.code)")
        } catch {
            if let setAside { try? FileManager.default.moveItem(at: setAside, to: folder.vault) }
            phase = .opening
            open()
            throw error
        }
    }

    /// A restore cut short (Afterword was closed) leaves its half-made folder; the archive and any vault are untouched.
    private func sweepInterruptedRestores() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.root.path)) ?? [] where name.hasPrefix("Restoring-") {
            try? FileManager.default.removeItem(at: folder.root.appendingPathComponent(name))
        }
    }

    /// The receipt of the archive these notes came from, if they came from one.
    var migrationReceipt: MigrationReceipt? { vault.flatMap { try? OpenVault.receipt(in: $0.directory) } }

    var recoveryKeyID: String? { vault?.header.formattedRecoveryKeyID }

    var canImportArchive: Bool { (try? vault?.isUnused()) ?? false }

    private func didOpen(_ opened: Vault) {
        let isFirstOpen = items.isEmpty
        vault = opened
        try? folder.prepare()
        // Typing from just before the vault closed goes in before anything is read back.
        saveDrafts()
        // A vault that was just restored keeps everything it came with for a while (`OpenVault.settlingDays`).
        if OpenVault.allowsCleanup(in: opened.directory) {
            do {
                try opened.pruneRevisions()
                let cutoff = nowMs - Int64(Self.recentlyDeletedDays) * 86_400_000
                if cutoff > 0, try opened.eraseDeleted(before: UInt64(cutoff)) > 0 { opened.checkpoint() }
            } catch {
                log.warning("Notes: cleanup failed: \(message(for: error))")
            }
            collectAttachmentGarbage()
        }
        do {
            let result = try opened.readableItems()
            items = Dictionary(result.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            drafted = Set(result.items.filter(\.hasUncommittedDraft).map(\.id))
            if isFirstOpen {
                // New notes left empty when Afterword was closed. Refused for one that has saved versions.
                for id in drafted where items[id]?.note.map({ Self.isEffectivelyEmpty($0.text) && $0.attachments.isEmpty }) == true {
                    if (try? opened.discardUncommitted(id)) != nil {
                        items[id] = nil
                        drafted.remove(id)
                    }
                }
            }
            if !result.unreadable.isEmpty {
                let count = result.unreadable.count
                alert = AlertMessage(title: "Some Notes Couldn’t Be Read",
                                     message: "\(count) item\(count == 1 ? "" : "s") couldn’t be decrypted. They’re left untouched.")
            }
            phase = .open
        } catch {
            // Closed, so Try Again starts over.
            opened.close()
            vault = nil
            phase = .unavailable(message(for: error))
        }
        reloadDeleted()
    }

    /// Saves everything typed so far, as versions, into the main database file.
    private func flush() {
        guard let vault else { return }
        saveDrafts()
        commitDrafts()
        vault.checkpoint()
    }

    /// The iPhone is locking, and the files are about to become unreadable. `items` stay, so the screen does too.
    private func close() {
        flush()
        vault?.close()
        vault = nil
    }

    private var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    func message(for error: any Error) -> String { NotesMigration.message(for: error) }

    private func protectFromCleanup(_ ids: some Sequence<UUID>) {
        for id in ids { exportingBlobCounts[id, default: 0] += 1 }
    }

    private func releaseFromCleanup(_ ids: some Sequence<UUID>) {
        for id in ids {
            let count = (exportingBlobCounts[id] ?? 1) - 1
            exportingBlobCounts[id] = count > 0 ? count : nil
        }
    }

    // MARK: - Exporting everything

    /// Writes one encrypted `.darkoarchive` with every note, its history and its attachments into `folder`. The
    /// Recovery Key opens it here or in DARKO Notes. Returns the file's name.
    func exportArchive(to folder: URL) async throws -> String {
        guard let vault else { throw NotesStoreError.closed }
        flush()
        let snapshot = try vault.backupSnapshot()
        let protected = snapshot.blobIDs
        protectFromCleanup(protected)
        defer { releaseFromCleanup(protected) }
        let name = "Afterword Notes \(Self.exportStamp(.now)).darkoarchive"
        return try await Task.detached(priority: .userInitiated) {
            try Self.coordinatedCreate(name, in: folder) { url in try BackupWriter.writeArchive(snapshot, toFile: url) }
        }.value
    }

    /// Creates a new file named `name` (or "name (2)" if that's taken) in a
    /// picked folder, inside one coordinated write, under security-scoped
    /// access. `write` must create the file at the URL it's given; on failure
    /// anything partial is deleted. Returns the name used.
    @discardableResult
    nonisolated static func coordinatedCreate(_ name: String, in folder: URL, write: (URL) throws -> Void) throws -> String {
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = name
        var counter = 2
        func taken(_ name: String) -> Bool {
            let url = folder.appendingPathComponent(name)
            // An iCloud Drive file that isn't downloaded exists only as ".<name>.icloud".
            return FileManager.default.fileExists(atPath: url.path)
                || FileManager.default.fileExists(atPath: folder.appendingPathComponent(".\(name).icloud").path)
        }
        while taken(candidate) {
            candidate = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            counter += 1
        }
        let destination = folder.appendingPathComponent(candidate)
        var coordinationError: NSError?
        var writeError: Error?
        // `write` creates the file exclusively and deletes only what it made,
        // so a file that appeared in the meantime is never touched.
        NSFileCoordinator().coordinate(writingItemAt: destination, options: [], error: &coordinationError) { url in
            do {
                try write(url)
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
        return candidate
    }

    /// "2026-12-07 14-05-09": no colons, so FAT and SMB drives accept it.
    nonisolated static func exportStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return formatter.string(from: date)
    }

    // MARK: - Reading

    /// Sub-note IDs by parent, rebuilt when items change.
    @ObservationIgnored private var childIndexCache: [UUID: [UUID]]?

    private var childIndex: [UUID: [UUID]] {
        if let childIndexCache { return childIndexCache }
        var index = [UUID: [UUID]]()
        for item in items.values {
            if let parent = item.note?.parentID, items[parent]?.note != nil { index[parent, default: []].append(item.id) }
        }
        childIndexCache = index
        return index
    }

    var topics: [Item] {
        items.values.filter { $0.type == .topic }.sorted(by: Self.byTopicName)
    }

    /// Topics directly under `parent` (nil for top level). A topic whose parent
    /// is missing counts as top level.
    func childTopics(of parent: UUID?) -> [Item] {
        topics.filter { item in
            let itemParent = item.topic?.parentID
            if let parent { return itemParent == parent }
            return itemParent == nil || items[itemParent!]?.topic == nil
        }
    }

    /// "Investments › Merger Arb".
    func topicPath(_ id: UUID) -> String {
        var names = [String]()
        var current: UUID? = id
        var seen = Set<UUID>()
        while let topicID = current, let topic = items[topicID]?.topic, seen.insert(topicID).inserted {
            names.insert(topic.name, at: 0)
            current = topic.parentID
        }
        return names.joined(separator: " › ")
    }

    /// The topic and everything nested under it.
    func topicAndDescendants(_ id: UUID) -> Set<UUID> {
        var result: Set<UUID> = [id]
        var frontier = [id]
        while let next = frontier.popLast() {
            for child in childTopics(of: next) where result.insert(child.id).inserted { frontier.append(child.id) }
        }
        return result
    }

    /// True for a note shown in lists: not a sub-note, or a sub-note whose
    /// parent is missing (so it's never hidden).
    func isTopLevel(_ item: Item) -> Bool {
        guard let parent = item.note?.parentID else { return item.note != nil }
        return items[parent]?.note == nil
    }

    /// A note's topics; a sub-note uses its parent's.
    func effectiveTopicIDs(_ item: Item) -> [UUID] {
        guard let note = item.note else { return [] }
        if let parent = note.parentID, let parentNote = items[parent]?.note { return parentNote.topicIDs.filter { items[$0] != nil } }
        return note.topicIDs.filter { items[$0] != nil }
    }

    func subNotes(of id: UUID) -> [Item] {
        (childIndex[id] ?? []).compactMap { items[$0] }.sorted { ($0.note?.createdMs ?? 0) < ($1.note?.createdMs ?? 0) }
    }

    func subNoteCount(_ id: UUID) -> Int {
        childIndex[id]?.count ?? 0
    }

    /// Top-level notes in a list, filtered, searched and sorted.
    func notes(_ filter: NoteFilter, matching query: String = "", sort: NoteSort = .modified,
               ascending: Bool = false, fieldFilters: [NoteFieldFilter] = []) -> [Item] {
        let candidates = items.values.filter { item in
            guard isTopLevel(item) else { return false }
            let topicIDs = effectiveTopicIDs(item)
            switch filter {
            case .all: return true
            case .unfiled: return topicIDs.isEmpty
            case .topic(let id): return topicIDs.contains(id)
            }
        }
        return refine(candidates, query: query, sort: sort, ascending: ascending, fieldFilters: fieldFilters)
    }

    /// Sub-notes whose parent is filed under `topicID`.
    func entries(inTopic topicID: UUID, matching query: String = "", sort: NoteSort = .modified,
                 ascending: Bool = false, fieldFilters: [NoteFieldFilter] = []) -> [Item] {
        let candidates = items.values.filter { item in
            guard let parent = item.note?.parentID, let parentItem = items[parent], parentItem.note != nil else { return false }
            return effectiveTopicIDs(parentItem).contains(topicID)
        }
        return refine(candidates, query: query, sort: sort, ascending: ascending, fieldFilters: fieldFilters)
    }

    /// Every note and sub-note matching a search, newest first.
    func search(_ query: String) -> [Item] {
        refine(items.values.filter { $0.note != nil }, query: query, sort: .modified, ascending: false, fieldFilters: [])
    }

    func noteCount(_ filter: NoteFilter) -> Int {
        notes(filter).count
    }

    /// Parses search text against the fields and topics in this vault.
    func parseSearch(_ text: String) -> SearchQuery {
        var fields = Set<String>()
        for item in items.values {
            if let note = item.note {
                for value in note.properties { fields.insert(SearchQuery.normalize(value.name)) }
            } else if let template = item.topic?.template {
                for field in template.noteFields + template.entryFields { fields.insert(SearchQuery.normalize(field.name)) }
            }
        }
        let topicNames = topics.compactMap { $0.topic.map { SearchQuery.normalize($0.name) } }
        return SearchQuery(text, knownFields: fields, knownTopics: topicNames)
    }

    /// Normalized names of a note's topics and every topic above them, for `#name` searches.
    private func searchTopicNames(_ item: Item) -> [String] {
        var names = [String]()
        for id in effectiveTopicIDs(item) {
            var current: UUID? = id
            var seen = Set<UUID>()
            while let topicID = current, let topic = items[topicID]?.topic, seen.insert(topicID).inserted {
                names.append(SearchQuery.normalize(topic.name))
                current = topic.parentID
            }
        }
        return names
    }

    private func refine(_ candidates: some Sequence<Item>, query: String, sort: NoteSort, ascending: Bool,
                        fieldFilters: [NoteFieldFilter]) -> [Item] {
        let search = query.trimmingCharacters(in: .whitespaces).isEmpty ? SearchQuery("") : parseSearch(query)
        let filtered = candidates.filter { item in
            guard let note = item.note else { return false }
            guard fieldFilters.allSatisfy({ $0.matches(note) }) else { return false }
            guard !search.isEmpty else { return true }
            return search.matches(note, topicNames: search.topics.isEmpty ? [] : searchTopicNames(item))
        }
        return filtered.sorted { lhs, rhs in
            let l = lhs.note!, r = rhs.note!
            if l.pinned != r.pinned { return l.pinned }
            let ordered: Bool? = switch sort {
            case .modified: l.modifiedMs == r.modifiedMs ? nil : l.modifiedMs < r.modifiedMs
            case .created: l.createdMs == r.createdMs ? nil : l.createdMs < r.createdMs
            // Titles are ordered so the default (ascending == false) reads A to Z,
            // like every other sort's default reads "newest/highest first".
            case .title:
                l.title.localizedStandardCompare(r.title) == .orderedSame ? nil : l.title.localizedStandardCompare(r.title) == .orderedDescending
            case .field(let id):
                switch (l.property(id)?.data.sortKey, r.property(id)?.data.sortKey) {
                case (nil, nil): nil
                case (nil, _): false == ascending // missing values last either way
                case (_, nil): true == ascending
                case (let a?, let b?): a == b ? nil : a < b
                }
            }
            if let ordered { return ascending ? ordered : !ordered }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    // MARK: - Links between notes

    /// The note a `[[Title]]` link points to: the newest top-level note with
    /// that title (ignoring case), else the newest sub-note with it.
    func note(titled title: String) -> Item? {
        let wanted = title.trimmingCharacters(in: .whitespaces)
        let matches = items.values.filter { item in
            guard let note = item.note else { return false }
            return note.title.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        return matches.max { lhs, rhs in
            let l = (isTopLevel(lhs), lhs.note!.modifiedMs), r = (isTopLevel(rhs), rhs.note!.modifiedMs)
            return l.0 != r.0 ? !l.0 : l.1 < r.1
        }
    }

    /// Notes whose text links to this one with `[[Its Title]]`.
    func backlinks(to id: UUID) -> [Item] {
        guard let title = items[id]?.note?.title, !title.isEmpty else { return [] }
        let link = "[[\(title)]]"
        return items.values.filter { item in
            item.id != id && item.note?.text.range(of: link, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        .sorted { $0.note!.modifiedMs > $1.note!.modifiedMs }
    }

    /// Titles for `[[` suggestions: notes whose title contains `query`, newest first.
    func linkSuggestions(_ query: String, excluding id: UUID?, limit: Int = 12) -> [Item] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return items.values.filter { item in
            guard item.id != id, let note = item.note, !note.title.isEmpty else { return false }
            return trimmed.isEmpty || note.title.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        .sorted { $0.note!.modifiedMs > $1.note!.modifiedMs }
        .prefix(limit)
        .map { $0 }
    }

    /// Topics for `#` suggestions: names starting with `query` first, then containing it.
    func topicSuggestions(_ query: String, limit: Int = 12) -> [Item] {
        let wanted = SearchQuery.normalize(query)
        let scored = topics.compactMap { item -> (Int, Item)? in
            guard let name = item.topic.map({ SearchQuery.normalize($0.name) }) else { return nil }
            if wanted.isEmpty || name.hasPrefix(wanted) { return (0, item) }
            if name.contains(wanted) { return (1, item) }
            return nil
        }
        return scored.sorted { $0.0 < $1.0 }.prefix(limit).map(\.1)
    }

    /// Adds one topic to a note's topics (from a `#` suggestion).
    func addTopic(_ topicID: UUID, to id: UUID) {
        guard let note = items[id]?.note, !note.topicIDs.contains(topicID) else { return }
        setTopics(id, note.topicIDs + [topicID])
    }

    private static func byTopicName(_ lhs: Item, _ rhs: Item) -> Bool {
        (lhs.topic?.name ?? "").localizedStandardCompare(rhs.topic?.name ?? "") == .orderedAscending
    }

    // MARK: - Templates

    /// Fields suggested for a note: the note fields of its topics' templates,
    /// or, for a sub-note, the entry fields of its parent's topics.
    func suggestedFields(for item: Item) -> [PropertyDefinition] {
        guard let note = item.note else { return [] }
        var seen = Set<UUID>()
        var fields = [PropertyDefinition]()
        if note.parentID != nil, !isTopLevel(item) {
            for topicID in effectiveTopicIDs(item) {
                for field in items[topicID]?.topic?.template?.entryFields ?? [] where seen.insert(field.id).inserted { fields.append(field) }
            }
        } else {
            for topicID in note.topicIDs {
                for field in items[topicID]?.topic?.template?.noteFields ?? [] where seen.insert(field.id).inserted { fields.append(field) }
            }
        }
        return fields
    }

    /// What sub-notes of this note are called, and the fields they get.
    func entryTemplate(forParent item: Item) -> (label: String, fields: [PropertyDefinition], defined: Bool) {
        for topicID in effectiveTopicIDs(item) {
            guard let template = items[topicID]?.topic?.template else { continue }
            let label = template.entryLabel?.trimmingCharacters(in: .whitespaces) ?? ""
            if !label.isEmpty || !template.entryFields.isEmpty {
                return (label.isEmpty ? "Sub-notes" : label, template.entryFields, true)
            }
        }
        return ("Sub-notes", [], false)
    }

    /// Fields worth sorting and filtering by in a topic list.
    func listFields(forTopic topicID: UUID, entries: Bool) -> [PropertyDefinition] {
        guard let template = items[topicID]?.topic?.template else { return [] }
        return entries ? template.entryFields : template.noteFields
    }

    // MARK: - Editing notes

    func createNote(inTopic topicID: UUID?, initialText: String = "") -> UUID? {
        guard let vault else { return nil }
        let now = nowMs
        do {
            let item = try vault.create(.note(NoteContent(text: initialText, topicIDs: topicID.map { [$0] } ?? [], createdMs: now, modifiedMs: now)), commit: false)
            items[item.id] = item
            uncommittedNewNotes.insert(item.id)
            drafted.insert(item.id)
            return item.id
        } catch {
            alert = AlertMessage(title: "Couldn't Create Note", message: message(for: error))
            return nil
        }
    }

    /// Creates and commits a note with just a title (following a `[[link]]` to a missing note).
    func createNote(titled title: String) -> UUID? {
        guard let vault else { return nil }
        let now = nowMs
        do {
            let item = try vault.create(.note(NoteContent(text: title, createdMs: now, modifiedMs: now)), commit: true)
            items[item.id] = item
            return item.id
        } catch {
            alert = AlertMessage(title: "Couldn't Create Note", message: message(for: error))
            return nil
        }
    }

    /// Called on every keystroke. Updates memory now; writes an encrypted draft
    /// after a short pause; commits a revision after five idle minutes.
    func updateNoteText(_ id: UUID, _ text: String) {
        guard var item = items[id], var note = item.note, note.text != text else { return }
        note.text = text
        note.modifiedMs = nowMs
        item.content = .note(note)
        items[id] = item
        pendingDrafts.insert(id)
        draftTask?.cancel()
        draftTask = Task { [weak self] in
            try? await Task.sleep(for: Self.draftDelay)
            guard !Task.isCancelled else { return }
            self?.saveDrafts()
        }
        idleCommitTasks[id]?.cancel()
        idleCommitTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: Self.idleCommitDelay)
            guard !Task.isCancelled else { return }
            self?.commit(id)
        }
    }

    /// Writes pending drafts. A draft that fails to save stays pending and is
    /// retried, so a transient error doesn't drop text.
    func saveDrafts() {
        guard let vault, !pendingDrafts.isEmpty else { return }
        var failed = Set<UUID>()
        for id in pendingDrafts {
            guard let item = items[id] else { continue }
            do {
                try vault.saveDraft(id, item.content)
                drafted.insert(id)
            } catch {
                failed.insert(id)
                alert = AlertMessage(title: "Couldn't Save", message: message(for: error))
            }
        }
        pendingDrafts = failed
    }

    private func commit(_ id: UUID) {
        guard let vault else { return }
        saveDrafts()
        guard (try? vault.commitDraft(id)) != nil else { return }
        drafted.remove(id)
        uncommittedNewNotes.remove(id)
    }

    /// Commits every draft except a new note that's still empty: it may be open on screen.
    private func commitDrafts() {
        drafted = drafted.filter { items[$0] != nil }
        for id in drafted where !isEmptyNewNote(id) { commit(id) }
    }

    private func isEmptyNewNote(_ id: UUID) -> Bool {
        guard uncommittedNewNotes.contains(id), let note = items[id]?.note else { return false }
        return Self.isEffectivelyEmpty(note.text) && note.attachments.isEmpty && importingAttachments[id] == nil && subNoteCount(id) == 0
    }

    /// True when a note has no meaningful text (blank, or only empty list/checklist markers).
    static func isEffectivelyEmpty(_ text: String) -> Bool {
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if let marker = ListMarker(line: line), marker.isEmptyItem { continue }
            if let marker = ListMarker(line: trimmed + " "), marker.isEmptyItem { continue }
            return false
        }
        return true
    }

    /// The editor closed. Commits the note, or discards it if it was never
    /// saved and is still empty.
    func finishEditing(_ id: UUID) {
        guard let vault else { return }
        saveDrafts()
        idleCommitTasks[id]?.cancel()
        idleCommitTasks[id] = nil
        guard items[id]?.note != nil else { return }
        if isEmptyNewNote(id), (try? vault.discardUncommitted(id)) != nil {
            items[id] = nil
            drafted.remove(id)
            uncommittedNewNotes.remove(id)
        } else {
            commit(id)
        }
    }

    /// Deletes a note and its sub-notes. History stays in the vault and backups.
    func deleteNote(_ id: UUID) {
        guard let vault else { return }
        saveDrafts()
        do {
            for child in subNotes(of: id) {
                try vault.delete(child.id)
                items[child.id] = nil
            }
            if uncommittedNewNotes.contains(id) {
                try vault.discardUncommitted(id)
            } else {
                try vault.delete(id)
            }
            items[id] = nil
            uncommittedNewNotes.remove(id)
        } catch {
            alert = AlertMessage(title: "Couldn't Delete", message: message(for: error))
        }
        reloadDeleted()
    }

    // MARK: - Recently Deleted

    /// Deleted notes are erased for good this many days after deletion.
    static let recentlyDeletedDays = 30

    private func reloadDeleted() {
        guard let vault else {
            deletedNotes = []
            return
        }
        deletedNotes = ((try? vault.deletedItems()) ?? []).filter { $0.item.note != nil }
    }

    /// Sub-notes deleted together with `parent`: deleting a note deletes its
    /// sub-notes just before it.
    func deletedSubNotes(of parent: DeletedItem) -> [DeletedItem] {
        deletedNotes.filter { entry in
            entry.item.note?.parentID == parent.id && entry.deletedAt <= parent.deletedAt
                && parent.deletedAt.milliseconds - entry.deletedAt.milliseconds <= 60_000
        }
    }

    /// Recently Deleted rows: each note with the sub-notes deleted along with it.
    var recentlyDeleted: [(entry: DeletedItem, subNotes: [DeletedItem])] {
        let groups = deletedNotes.map { ($0, deletedSubNotes(of: $0)) }
        let grouped = Set(groups.flatMap { $0.1.map(\.id) })
        return groups.filter { !grouped.contains($0.0.id) }.map { (entry: $0.0, subNotes: $0.1) }
    }

    /// Days left before a deleted note is erased (never negative).
    func daysUntilErased(_ entry: DeletedItem) -> Int {
        let deletedMs = Int64(entry.deletedAt.milliseconds)
        let elapsed = max(0, nowMs - deletedMs)
        return max(0, Self.recentlyDeletedDays - Int(elapsed / 86_400_000))
    }

    /// Restores a deleted note and the sub-notes deleted with it.
    func restoreDeleted(_ id: UUID) {
        guard let vault, let entry = deletedNotes.first(where: { $0.id == id }) else { return }
        let ids = [id] + deletedSubNotes(of: entry).map(\.id)
        do {
            for restored in ids {
                try vault.restoreDeleted(restored)
                items[restored] = try vault.item(restored)
            }
        } catch {
            alert = AlertMessage(title: "Couldn't Restore", message: message(for: error))
        }
        reloadDeleted()
    }

    /// Erases a deleted note, and the sub-notes deleted with it, for good.
    func eraseDeleted(_ id: UUID) {
        guard let vault, let entry = deletedNotes.first(where: { $0.id == id }) else { return }
        do {
            for erased in deletedSubNotes(of: entry).map(\.id) + [id] { try vault.erase(erased) }
            vault.checkpoint()
        } catch {
            alert = AlertMessage(title: "Couldn't Erase", message: message(for: error))
        }
        collectAttachmentGarbage()
        reloadDeleted()
    }

    func eraseAllDeleted() {
        guard let vault else { return }
        do {
            for entry in deletedNotes { try vault.erase(entry.id) }
            vault.checkpoint()
        } catch {
            alert = AlertMessage(title: "Couldn't Erase", message: message(for: error))
        }
        collectAttachmentGarbage()
        reloadDeleted()
    }

    // MARK: - Version history

    struct NoteVersion: Identifiable, Equatable {
        /// The revision ID.
        let id: UUID
        let savedMs: UInt64
        let note: NoteContent
        let isCurrent: Bool
    }

    /// Saved versions of a note, newest first. The note's latest edits are
    /// saved as a version first. A version that can't be read is left out.
    func versions(of id: UUID) -> [NoteVersion] {
        guard let vault, let note = items[id]?.note else { return [] }
        saveDrafts()
        if !(uncommittedNewNotes.contains(id) && Self.isEffectivelyEmpty(note.text)) {
            try? vault.commitDraft(id)
            uncommittedNewNotes.remove(id)
            if let fresh = try? vault.item(id) { items[id] = fresh }
        }
        let head = items[id]?.currentRevisionID
        let revisions = (try? vault.revisions(of: id)) ?? []
        return revisions.filter(\.committed).compactMap { info in
            guard case .note(let content)? = try? vault.content(of: id, revision: info.revisionID) else { return nil }
            return NoteVersion(id: info.revisionID, savedMs: info.hlc.milliseconds, note: content, isCurrent: info.revisionID == head)
        }
    }

    /// Puts an older version's text, topics and fields back, as a new
    /// version. Nothing is deleted. The note keeps its place and pin.
    func restoreVersion(_ version: NoteVersion, of id: UUID) {
        guard var note = items[id]?.note else { return }
        note.text = version.note.text
        note.properties = version.note.properties
        // The older version's files are still in the vault: its revision uses them.
        note.attachments = version.note.attachments
        // Sub-notes take their topics from the parent.
        note.topicIDs = note.parentID == nil ? version.note.topicIDs.filter { items[$0]?.topic != nil } : []
        note.modifiedMs = nowMs
        pendingDrafts.remove(id)
        write(id, .note(note))
        uncommittedNewNotes.remove(id)
        editorReloads[id, default: 0] += 1
    }

    /// Saves an older version as a new note, next to the original.
    func saveCopy(of version: NoteVersion, from id: UUID) -> UUID? {
        guard let vault else { return nil }
        var note = version.note
        note.text = Self.copyTitled(note.text)
        note.parentID = items[id]?.note?.parentID
        note.topicIDs = note.parentID == nil ? note.topicIDs.filter { items[$0]?.topic != nil } : []
        note.pinned = false
        note.createdMs = nowMs
        note.modifiedMs = nowMs
        do {
            let item = try vault.create(.note(note), commit: true)
            items[item.id] = item
            return item.id
        } catch {
            alert = AlertMessage(title: "Couldn't Save Copy", message: message(for: error))
            return nil
        }
    }

    /// Adds " (copy)" to the title line, keeping any heading marks.
    static func copyTitled(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return "(copy)\n" + text
        }
        var title = lines[index]
        while title.last?.isWhitespace == true { title.removeLast() }
        lines[index] = title + " (copy)"
        return lines.joined(separator: "\n")
    }

    /// Creates a sub-note under `parent` and commits it right away.
    @discardableResult
    func createSubNote(parent: UUID, text: String, properties: [PropertyValue]) -> UUID? {
        guard let vault, items[parent]?.note != nil else { return nil }
        // A brand-new parent is committed first so it can't be discarded as an
        // empty note while it has sub-notes.
        if uncommittedNewNotes.contains(parent) {
            saveDrafts()
            try? vault.commitDraft(parent)
            uncommittedNewNotes.remove(parent)
        }
        let now = nowMs
        do {
            let item = try vault.create(.note(NoteContent(text: text, parentID: parent, properties: properties,
                                                          createdMs: now, modifiedMs: now)), commit: true)
            items[item.id] = item
            return item.id
        } catch {
            alert = AlertMessage(title: "Couldn't Save", message: message(for: error))
            return nil
        }
    }

    func setTopics(_ id: UUID, _ topicIDs: [UUID]) {
        guard var note = items[id]?.note else { return }
        note.topicIDs = topicIDs
        note.modifiedMs = nowMs
        write(id, .note(note))
        uncommittedNewNotes.remove(id)
    }

    /// Sets (or, with nil, clears) one field on a note and commits it.
    func setProperty(_ id: UUID, field: UUID, name: String, data: PropertyData?) {
        guard var note = items[id]?.note else { return }
        note.setProperty(field, name: name, data: data)
        note.modifiedMs = nowMs
        write(id, .note(note))
        uncommittedNewNotes.remove(id)
    }

    func togglePinned(_ id: UUID) {
        guard var note = items[id]?.note else { return }
        note.pinned.toggle()
        write(id, .note(note))
        uncommittedNewNotes.remove(id)
    }

    // MARK: - Topics

    @discardableResult
    func createTopic(_ content: TopicContent) -> UUID? {
        guard let vault else { return nil }
        var content = content
        content.name = content.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.name.isEmpty else { return nil }
        content.createdMs = nowMs
        content.modifiedMs = nowMs
        do {
            let item = try vault.create(.topic(content), commit: true)
            items[item.id] = item
            return item.id
        } catch {
            alert = AlertMessage(title: "Couldn't Create Topic", message: message(for: error))
            return nil
        }
    }

    func updateTopic(_ id: UUID, _ content: TopicContent) {
        var content = content
        content.name = content.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.name.isEmpty else { return }
        // A topic can't be nested inside itself or its own subtopics.
        if let parent = content.parentID, topicAndDescendants(id).contains(parent) { content.parentID = items[id]?.topic?.parentID }
        content.modifiedMs = nowMs
        write(id, .topic(content))
    }

    /// Adds a choice to a topic field (from picking "New choice" on a note).
    func addOption(_ option: String, toField fieldID: UUID) {
        for item in topics {
            guard var content = item.topic, var template = content.template else { continue }
            var changed = false
            for index in template.noteFields.indices where template.noteFields[index].id == fieldID && !template.noteFields[index].options.contains(option) {
                template.noteFields[index].options.append(option)
                changed = true
            }
            for index in template.entryFields.indices where template.entryFields[index].id == fieldID && !template.entryFields[index].options.contains(option) {
                template.entryFields[index].options.append(option)
                changed = true
            }
            if changed {
                content.template = template
                updateTopic(item.id, content)
            }
        }
    }

    /// Deletes a topic. Its notes stay (they just leave this topic); its
    /// subtopics move up to its parent.
    func deleteTopic(_ id: UUID) {
        guard let vault, let topic = items[id]?.topic else { return }
        for child in childTopics(of: id) {
            guard var content = child.topic else { continue }
            content.parentID = topic.parentID
            write(child.id, .topic(content))
        }
        for item in items.values where item.note?.topicIDs.contains(id) == true {
            guard var note = item.note else { continue }
            note.topicIDs.removeAll { $0 == id }
            write(item.id, .note(note))
        }
        do {
            try vault.delete(id)
            items[id] = nil
        } catch {
            alert = AlertMessage(title: "Couldn't Delete Topic", message: message(for: error))
        }
    }

    private func write(_ id: UUID, _ content: ItemContent) {
        guard let vault else { return }
        saveDrafts()
        do {
            items[id] = try vault.update(id, content)
        } catch {
            alert = AlertMessage(title: "Couldn't Save", message: message(for: error))
        }
    }

    // MARK: - Attachments

    /// Where an attachment comes from.
    enum AttachmentSource: Sendable {
        /// A photo from the Photo Library, in memory, as stored there.
        case photo(Data, type: UTType?)
        /// A picture just taken, already encoded without metadata.
        case camera(Data)
        /// A file picked in Files (security-scoped), read in place.
        case file(URL)
    }

    private struct PreparedAttachment: Sendable {
        let attachment: NoteAttachment
        let blobs: [BlobRecord]
    }

    /// Encrypts each source into the vault (off the main actor) and adds it
    /// to the note, one committed revision per attachment. If the vault was
    /// closed meanwhile, the encrypted files are deleted instead.
    func addAttachments(_ sources: [AttachmentSource], to noteID: UUID) async {
        guard let vault, items[noteID]?.note != nil, !sources.isEmpty else { return }
        let directory = vault.directory
        importingAttachments[noteID, default: 0] += sources.count
        defer {
            importingAttachments[noteID, default: 0] -= sources.count
            if importingAttachments[noteID] ?? 0 <= 0 { importingAttachments[noteID] = nil }
        }
        for source in sources {
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try Self.prepareAttachment(source, in: directory)
                }.value
                guard self.vault === vault, items[noteID]?.note != nil else {
                    Self.deleteBlobFiles(prepared.blobs, in: directory)
                    return
                }
                saveDrafts()
                guard var note = items[noteID]?.note else { return }
                note.attachments.append(prepared.attachment)
                note.modifiedMs = nowMs
                do {
                    items[noteID] = try vault.update(noteID, .note(note), adding: prepared.blobs)
                    uncommittedNewNotes.remove(noteID)
                    pendingDrafts.remove(noteID)
                } catch {
                    Self.deleteBlobFiles(prepared.blobs, in: directory)
                    throw error
                }
            } catch {
                alert = AlertMessage(title: "Couldn't Add Attachment", message: message(for: error))
            }
        }
    }

    nonisolated private static func prepareAttachment(_ source: AttachmentSource, in directory: URL) throws -> PreparedAttachment {
        let key = SecretBytes(randomCount: 32)
        var blobs = [BlobRecord]()
        do {
            let name: String
            let type: UTType
            let size: Int64
            var preview: Data?
            var pixels: (width: Int, height: Int)?
            if case .file(let url) = source {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                name = url.lastPathComponent
                type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? UTType(filenameExtension: url.pathExtension) ?? .data
                // A coordinated read makes iCloud Drive download a file that
                // isn't on this iPhone yet; it's read in place, in pieces.
                var readResult: Result<(BlobRecord, Int, Data?, (width: Int, height: Int)?), Error> = .failure(CocoaError(.fileReadUnknown))
                var coordinationError: NSError?
                NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                    do {
                        let written = try BlobFiles.write(contentsOf: readURL, key: key, in: directory)
                        var thumb: Data?
                        var size: (width: Int, height: Int)?
                        if type.conforms(to: .image) {
                            thumb = ImageTools.thumbnail(ofImageAt: readURL)
                            size = ImageTools.pixelSize(ofImageAt: readURL)
                        } else if type.conforms(to: .pdf) {
                            thumb = ImageTools.thumbnail(ofPDFAt: readURL)
                        }
                        readResult = .success((written.record, written.length, thumb, size))
                    } catch {
                        readResult = .failure(error)
                    }
                }
                if let coordinationError { throw coordinationError }
                let (record, length, thumb, dimensions) = try readResult.get()
                blobs.append(record)
                size = Int64(length)
                preview = thumb
                pixels = dimensions
            } else {
                var data: Data
                var declared: UTType?
                switch source {
                case .photo(let photo, let photoType):
                    // As DARKO Notes does by default, without where the photo was taken.
                    data = try ImageTools.removingLocation(from: photo)
                    declared = photoType
                case .camera(let picture):
                    data = picture
                    declared = .jpeg
                case .file:
                    data = Data()
                }
                guard data.count <= BlobFiles.maximumPlaintextLength else {
                    throw VaultError.invalidArgument("attachments can be at most \(BlobFiles.maximumPlaintextLength / (1024 * 1024)) MB")
                }
                let detected = CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
                type = detected ?? declared ?? .jpeg
                name = "Photo \(exportStamp(.now)).\(type.preferredFilenameExtension ?? "jpg")"
                blobs.append(try BlobFiles.write(data, key: key, in: directory))
                size = Int64(data.count)
                preview = ImageTools.thumbnail(ofImage: data)
                pixels = ImageTools.pixelSize(data)
                data.resetBytes(in: 0 ..< data.count)
            }
            var thumbnail: NoteAttachment.Thumbnail?
            if let preview {
                let thumbKey = SecretBytes(randomCount: 32)
                let record = try BlobFiles.write(preview, key: thumbKey, in: directory)
                blobs.append(record)
                thumbnail = .init(id: record.id, key: thumbKey.withUnsafeBytes { Data($0) })
            }
            let attachment = NoteAttachment(
                id: blobs[0].id, name: name, type: type.identifier, size: size, key: key.withUnsafeBytes { Data($0) },
                createdMs: Int64(Date().timeIntervalSince1970 * 1000), width: pixels?.width, height: pixels?.height, thumbnail: thumbnail)
            return PreparedAttachment(attachment: attachment, blobs: blobs)
        } catch {
            deleteBlobFiles(blobs, in: directory)
            throw error
        }
    }

    nonisolated private static func deleteBlobFiles(_ blobs: [BlobRecord], in directory: URL) {
        for blob in blobs { try? FileManager.default.removeItem(at: BlobFiles.url(blob.id, in: directory)) }
    }

    /// Deletes attachment files nothing uses any more, except ones an export is still reading. Not in a
    /// vault that was just restored.
    private func collectAttachmentGarbage() {
        guard let vault, OpenVault.allowsCleanup(in: vault.directory) else { return }
        _ = try? vault.collectGarbage(excluding: Set(exportingBlobCounts.keys))
    }

    /// The whole attachment, decrypted in memory (for showing it).
    func attachmentData(_ attachment: NoteAttachment) async throws -> Data {
        guard let vault else { throw NotesStoreError.closed }
        let directory = vault.directory
        let data = try await Task.detached(priority: .userInitiated) {
            try BlobFiles.read(attachment.id, key: SecretBytes(copying: attachment.key), in: directory)
        }.value
        guard self.vault === vault else { throw NotesStoreError.closed }
        return data
    }

    /// The attachment's thumbnail, decrypted once and kept in memory.
    func thumbnail(for attachment: NoteAttachment) async -> UIImage? {
        guard let thumbnail = attachment.thumbnail, let vault else { return nil }
        if let cached = thumbnailCache[thumbnail.id] { return cached }
        let directory = vault.directory
        let data = try? await Task.detached(priority: .utility) {
            try BlobFiles.read(thumbnail.id, key: SecretBytes(copying: thumbnail.key), in: directory)
        }.value
        guard self.vault === vault, let data, let image = UIImage(data: data) else { return nil }
        thumbnailCache[thumbnail.id] = image
        return image
    }

    func removeAttachment(_ attachmentID: UUID, from noteID: UUID) {
        guard var note = items[noteID]?.note else { return }
        note.attachments.removeAll { $0.id == attachmentID }
        note.modifiedMs = nowMs
        write(noteID, .note(note))
        uncommittedNewNotes.remove(noteID)
    }

    func renameAttachment(_ attachmentID: UUID, in noteID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var note = items[noteID]?.note,
              let index = note.attachments.firstIndex(where: { $0.id == attachmentID }) else { return }
        note.attachments[index].name = trimmed
        note.modifiedMs = nowMs
        write(noteID, .note(note))
    }

    /// Decrypts one attachment, in pieces, into a new file in `folder`
    /// (chosen with the folder picker). Returns the file's name.
    func exportAttachment(_ attachment: NoteAttachment, to folder: URL) async throws -> String {
        guard let vault else { throw NotesStoreError.closed }
        let directory = vault.directory
        let name = MarkdownExport.fileName(attachment.name)
        protectFromCleanup([attachment.id])
        defer { releaseFromCleanup([attachment.id]) }
        return try await Task.detached(priority: .userInitiated) {
            try Self.coordinatedCreate(name, in: folder) { url in
                try Self.decrypt(attachment, from: directory, toNewFile: url)
            }
        }.value
    }

    /// Streams an attachment's plaintext into a new file at `url`.
    nonisolated static func decrypt(_ attachment: NoteAttachment, from directory: URL, toNewFile url: URL) throws {
        // Refuses atomically if the name is taken; only this file is deleted on failure.
        let handle = try BlobFiles.createExclusively(at: url, permissions: 0o644)
        do {
            defer { try? handle.close() }
            try BlobFiles.decrypt(attachment.id, key: SecretBytes(copying: attachment.key), in: directory) { try handle.write(contentsOf: $0) }
            try handle.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
#endif
