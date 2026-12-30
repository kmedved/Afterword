#if os(iOS) || os(macOS)
import AfterwordCore
import ImageIO
import Observation
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
typealias PlatformImage = UIImage
#else
typealias PlatformImage = NSImage
#endif

extension Image {
    init(platform image: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: image)
        #else
        self.init(nsImage: image)
        #endif
    }
}

struct AlertMessage: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
}

/// A file about to be attached to a note.
enum NoteAttachmentSource: Sendable {
    /// Bytes in memory: a photo from the library or the camera, or something pasted.
    case data(Data, type: UTType?)
    /// A file picked, dropped or in the library. `name` shows instead of the file's own.
    case file(URL, name: String? = nil)
}

/// How notes look on this device.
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

/// The notes on screen, over the files `NoteRepository` keeps.
///
/// Edits are written right here, on the main actor: a note is a small file. Typing is written after a short pause.
@MainActor @Observable
final class NotesStore {
    private(set) var binder = NoteBinder()
    private(set) var isLoaded = false
    /// Deleted notes that can still be restored, the latest first.
    private(set) var deletedNotes: [StoredNote] = []
    /// How many files are being added to a note.
    private(set) var importingAttachments: [UUID: Int] = [:]
    private(set) var downloadingAttachments: Set<UUID> = []
    var alert: AlertMessage?
    let settings: NotesSettings
    /// Where attached files of the Private section's notes are opened, which lasts until it locks. Nil for other notes.
    @ObservationIgnored private let openedFiles: URL?
    /// These are the Private section's notes.
    var isPrivate: Bool { openedFiles != nil }

    /// Topics shown as a table, and notes whose sub-notes are listed under them, until Afterword quits.
    var tableTopics: Set<UUID> = []
    var expandedParentNotes: Set<UUID> = []
    /// A note something outside the notes screens wants shown.
    var noteToShow: UUID?
    /// What a page just made opens with.
    @ObservationIgnored var pickerToShow: (noteID: UUID, picker: AttachmentPicker)?

    @ObservationIgnored let repository: NoteRepository
    /// This device changed these notes and topics.
    @ObservationIgnored var onChange: (_ notes: Set<UUID>, _ topics: Set<UUID>) -> Void = { _, _ in }
    /// Fetches an attached file from iCloud: its ID, and its note's.
    @ObservationIgnored var download: (UUID, UUID) async throws -> StoredNote = { attachment, _ in
        throw NoteRepositoryError.attachmentNotFound(attachment)
    }

    /// Offers to move these notes into the Private section, or out of it when they are in it.
    @ObservationIgnored var askToMove: (Set<UUID>) -> Void = { _ in }

    /// Notes with typing that isn't on disk yet, and the text on disk it started from.
    @ObservationIgnored private var typing: [UUID: String] = [:]
    /// New notes with nothing in them. They are only written once they say something.
    @ObservationIgnored private var unwritten: Set<UUID> = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnails: [String: PlatformImage] = [:]
    /// Attachments opened so far.
    @ObservationIgnored private var opened: [UUID: URL] = [:]
    @ObservationIgnored private let log: AppLog

    static let saveDelay: Duration = .milliseconds(600)
    static let recentlyDeletedDays = NoteManifest.recentlyDeletedDays

    init(repository: NoteRepository, settings: NotesSettings, openedFiles: URL? = nil, log: AppLog) {
        (self.repository, self.settings, self.openedFiles, self.log) = (repository, settings, openedFiles, log)
        // `PrivateSection` saves what was typed in it, and lets go of it when it locks.
        guard openedFiles == nil else { return }
        #if os(iOS)
        let names = [UIApplication.willResignActiveNotification, UIApplication.willTerminateNotification]
        #else
        let names = [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification]
        #endif
        for name in names {
            // Never removed: the store lives as long as the app.
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveTyping() }
            }
        }
    }

    func note(_ id: UUID?) -> StoredNote? { id.flatMap { binder.notes[$0] } }
    func topic(_ id: UUID?) -> NoteTopic? { id.flatMap { binder.topics[$0] } }

    private func fail(_ title: String, _ error: any Error) {
        // Either can name a file, and what a private one is called isn't written down in the clear.
        log.error(isPrivate ? "Notes: something private failed: \((error as NSError).domain) \((error as NSError).code)" : "Notes: \(title): \(error)")
        alert = AlertMessage(title: title, message: Self.message(for: error))
    }

    static func message(for error: any Error) -> String {
        switch error as? NoteRepositoryError {
        case .noteNotFound, .noteNotLive: "This note was deleted."
        case .alreadyExists: "This note is there already."
        case .unreadable: "The note’s files are damaged, or from a newer Afterword."
        case .attachmentNotFound: "This file isn’t on the note anymore."
        case .attachmentMismatch: "The file arrived damaged. Try again."
        case .versionsNotHere: "They haven’t arrived from iCloud yet. Try again in a moment."
        case nil: error.localizedDescription
        }
    }

    // MARK: - Loading

    /// Shows what is on disk now. The files are read off the main actor first; reading them again on it only looks at
    /// their dates, and leaves no gap in which an edit made here could be undone on screen.
    func reload() async {
        let repository = repository
        await Task.detached(priority: .userInitiated) {
            _ = try? repository.listNotes(includeTrashed: true)
        }.value
        show()
    }

    private func show() {
        saveTyping()
        do {
            let all = try repository.listNotes(includeTrashed: true)
            var fresh = NoteBinder(notes: all.filter(\.manifest.isLive), topics: try repository.listTopics())
            // New empty notes, and typing that couldn't be saved.
            for id in unwritten.union(typing.keys) {
                if let note = binder.notes[id] { fresh.update(note) }
            }
            if fresh != binder { binder = fresh }
            deletedNotes = all.filter { $0.manifest.isTrashed && !$0.manifest.isExpired }
                .sorted { ($0.manifest.trashedAt ?? .distantPast) > ($1.manifest.trashedAt ?? .distantPast) }
        } catch {
            log.error("Notes: couldn't be read: \(isPrivate ? (error as NSError).domain : "\(error)")")
        }
        isLoaded = true
    }

    // MARK: - Writing notes

    /// A new note, in memory until something is in it.
    func createNote(inTopic topicID: UUID? = nil, text: String = "") -> UUID {
        var manifest = NoteManifest()
        manifest.topicIDs = topicID.map { [$0] } ?? []
        binder.update(StoredNote(manifest: manifest, text: text))
        unwritten.insert(manifest.id)
        typing[manifest.id] = ""
        saveTyping()
        return manifest.id
    }

    /// Creates a sub-note under `parent`.
    @discardableResult
    func createSubNote(of parent: UUID, text: String, fields: [NoteFieldValue]) -> UUID? {
        guard write(parent) else { return nil }
        var manifest = NoteManifest()
        manifest.parentID = parent
        manifest.fields = fields
        return save("Couldn’t Save") { try repository.create(StoredNote(manifest: manifest, text: text)) }?.id
    }

    /// Called on every keystroke. Shown right away, and on disk after a short pause.
    func updateText(_ id: UUID, _ text: String) {
        guard var note = binder.notes[id], note.text != text else { return }
        if typing[id] == nil { typing[id] = note.text }
        note.text = text
        note.manifest.modifiedAt = Date()
        binder.update(note)
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled else { return }
            self?.saveTyping()
        }
    }

    /// Writes everything typed so far. What can't be saved stays here and is tried again.
    func saveTyping() {
        var changed: Set<UUID> = []
        for (id, base) in typing {
            guard let note = binder.notes[id] else {
                typing[id] = nil
                continue
            }
            do {
                if unwritten.contains(id) {
                    guard !NoteText.isEffectivelyEmpty(note.text) else { continue }
                    binder.update(try repository.create(note))
                    unwritten.remove(id)
                } else {
                    let saved = try repository.saveText(note.text, of: id, basedOn: base)
                    binder.update(saved.note)
                    if let copy = saved.conflictCopy {
                        binder.update(copy)
                        changed.insert(copy.id)
                    }
                }
                typing[id] = nil
                changed.insert(id)
            } catch NoteRepositoryError.noteNotLive {
                // Deleted for good on another device while it was open here. What was typed is kept, as a new note.
                do {
                    if note.text != base {
                        let kept = try repository.create(StoredNote(manifest: NoteManifest(), text: note.text))
                        binder.update(kept)
                        changed.insert(kept.id)
                    }
                    binder.remove(id)
                    typing[id] = nil
                } catch {
                    fail("Couldn’t Save", error)
                }
            } catch {
                fail("Couldn’t Save", error)
            }
        }
        if !changed.isEmpty { onChange(changed, []) }
    }

    /// Typing that couldn't be saved, on a full disk say.
    struct Unsaved {
        fileprivate var notes: [StoredNote]
        fileprivate var typing: [UUID: String]
        fileprivate var unwritten: Set<UUID>
    }

    /// For the store that shows these notes after this one.
    var unsaved: Unsaved? {
        let notes = typing.keys.compactMap { binder.notes[$0] }.filter { !unwritten.contains($0.id) || !NoteText.isEffectivelyEmpty($0.text) }
        return notes.isEmpty ? nil : Unsaved(notes: notes, typing: typing, unwritten: unwritten)
    }

    func takeOver(_ unsaved: Unsaved) {
        for note in unsaved.notes {
            binder.update(note)
            typing[note.id] = unsaved.typing[note.id]
            if unsaved.unwritten.contains(note.id) { unwritten.insert(note.id) }
        }
        saveTyping()
    }

    // MARK: Earlier versions

    /// The earlier texts of a note, the latest first.
    func versions(of id: UUID) -> [NoteVersion] {
        guard !unwritten.contains(id) else { return [] }
        saveTyping()
        do { return try repository.versions(of: id).reversed() } catch {
            fail("Couldn’t Read Earlier Versions", error)
            return []
        }
    }

    /// Puts an earlier text back. The one it replaces stays as a version.
    func restore(_ version: NoteVersion, of id: UUID) {
        // Not over typing that couldn't be saved.
        guard write(id), typing[id] == nil else { return }
        save("Couldn’t Restore") { try repository.restoreVersion(version, of: id) }
    }

    /// The editor closed. A new note still without anything in it goes away. One that couldn't be saved stays.
    func finishEditing(_ id: UUID) {
        saveTyping()
        guard unwritten.contains(id), importingAttachments[id] == nil, NoteText.isEffectivelyEmpty(binder.notes[id]?.text ?? "") else { return }
        unwritten.remove(id)
        typing[id] = nil
        binder.remove(id)
    }

    /// Puts a new note on disk, empty or not, for something that needs it there. False if it couldn't be.
    private func write(_ id: UUID) -> Bool {
        saveTyping()
        guard unwritten.contains(id), let note = binder.notes[id] else { return binder.notes[id] != nil }
        guard save("Couldn’t Save", { try repository.create(note) }) != nil else { return false }
        unwritten.remove(id)
        typing[id] = nil
        return true
    }

    /// Runs one write and shows what it saved.
    @discardableResult
    private func save(_ failure: String, _ write: () throws -> StoredNote) -> StoredNote? {
        do {
            let note = try write()
            if note.manifest.isLive { binder.update(note) } else { binder.remove(note.id) }
            onChange([note.id], [])
            return note
        } catch {
            fail(failure, error)
            return nil
        }
    }

    private func change(_ id: UUID, isEdit: Bool = true, _ change: (inout NoteManifest) -> Void) {
        guard write(id) else { return }
        save("Couldn’t Save") { try repository.update(id, isEdit: isEdit, change) }
    }

    /// Puts a note in the topics chosen and out of those no longer chosen. Others it got meanwhile stay.
    func changeTopics(of id: UUID, from old: [UUID], to new: [UUID]) {
        change(id) { manifest in
            manifest.topicIDs.removeAll { old.contains($0) && !new.contains($0) }
            manifest.topicIDs += new.filter { !old.contains($0) && !manifest.topicIDs.contains($0) }
        }
    }

    /// Adds one topic to a note's (from a `#` suggestion).
    func addTopic(_ topicID: UUID, to id: UUID) {
        change(id) { if !$0.topicIDs.contains(topicID) { $0.topicIDs.append(topicID) } }
    }

    /// Sets one field, or clears it with nil.
    func setField(_ field: UUID, of id: UUID, name: String, data: NoteFieldData?) {
        change(id) { $0.setField(field, name: name, data: data) }
    }

    func togglePinned(_ id: UUID) { change(id, isEdit: false) { $0.isPinned.toggle() } }

    /// Adds text at the end of a note.
    @discardableResult
    func append(_ text: String, to id: UUID) -> Bool {
        write(id) && save("Couldn’t Save") { try repository.append(text, to: id) } != nil
    }

    /// Saves a note made from a recording.
    func createNote(text: String, recordingID: UUID) -> UUID? {
        var manifest = NoteManifest()
        manifest.recordingID = recordingID
        return save("Couldn’t Save") { try repository.create(StoredNote(manifest: manifest, text: text)) }?.id
    }

    // MARK: - Deleting notes

    /// Moves a note and its sub-notes to Recently Deleted.
    func deleteNote(_ id: UUID) {
        saveTyping()
        if unwritten.remove(id) != nil {
            typing[id] = nil
            binder.remove(id)
            return
        }
        let date = Date()
        for note in binder.subNotes(of: id).map(\.id) + [id] {
            save("Couldn’t Delete") { try repository.trash(note, at: date) }
        }
        show()
    }

    /// Recently Deleted: each note with the sub-notes that were deleted with it.
    var recentlyDeleted: [(note: StoredNote, subNotes: [StoredNote])] {
        let groups = deletedNotes.map { (note: $0, subNotes: deletedSubNotes(of: $0)) }
        let grouped = Set(groups.flatMap { $0.subNotes.map(\.id) })
        return groups.filter { !grouped.contains($0.note.id) }
    }

    private func deletedSubNotes(of note: StoredNote) -> [StoredNote] {
        deletedNotes.filter { $0.parentID == note.id && $0.manifest.trashedAt == note.manifest.trashedAt }
    }

    func daysUntilErased(_ note: StoredNote) -> Int {
        let days = Int(Date().timeIntervalSince(note.manifest.trashedAt ?? Date()) / 86_400)
        return max(0, Self.recentlyDeletedDays - max(0, days))
    }

    func restore(_ note: StoredNote) {
        for id in [note.id] + deletedSubNotes(of: note).map(\.id) {
            save("Couldn’t Restore") { try repository.restore(id) }
        }
        show()
    }

    /// Deletes notes for good, each with the sub-notes deleted along with it. One restored elsewhere since is kept.
    func erase(_ notes: [StoredNote]) {
        for note in notes.flatMap({ deletedSubNotes(of: $0) + [$0] }) {
            save("Couldn’t Delete") { try repository.purge(note.id, ifTrashedAt: note.manifest.trashedAt) }
        }
        show()
    }

    // MARK: - Topics

    @discardableResult
    func createTopic(_ topic: NoteTopic) -> UUID? {
        saveTopic(topic) ? topic.id : nil
    }

    /// `base` is the topic as the changes began. What changed on it elsewhere since is kept.
    func updateTopic(_ topic: NoteTopic, basedOn base: NoteTopic) {
        var topic = topic
        // A topic can't be inside itself or what is nested in it.
        if let parent = topic.parentID, binder.topicAndDescendants(topic.id).contains(parent) {
            topic.parentID = binder.topics[topic.id]?.parentID
        }
        saveTopic(topic, basedOn: base)
    }

    @discardableResult
    private func saveTopic(_ topic: NoteTopic, basedOn base: NoteTopic? = nil) -> Bool {
        var topic = topic
        topic.name = topic.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !topic.name.isEmpty else { return false }
        do {
            binder.topics[topic.id] = try repository.saveTopic(topic, basedOn: base ?? binder.topics[topic.id])
            onChange([], [topic.id])
            return true
        } catch {
            fail("Couldn’t Save Topic", error)
            return false
        }
    }

    /// Deletes a topic. Its notes stay and leave it; its subtopics move up to its parent.
    func deleteTopic(_ id: UUID) {
        guard let topic = binder.topics[id] else { return }
        for var child in binder.childTopics(of: id) {
            child.parentID = topic.parentID
            saveTopic(child)
        }
        do {
            try repository.deleteTopic(id)
            binder.topics[id] = nil
            onChange([], [id])
        } catch {
            fail("Couldn’t Delete Topic", error)
        }
    }

    /// Adds a choice to a topic's field (from "New choice" on a note).
    func addOption(_ option: String, toField fieldID: UUID) {
        func added(_ fields: [NoteFieldDefinition]) -> [NoteFieldDefinition] {
            fields.map { field in
                var field = field
                if field.id == fieldID, !field.options.contains(option) { field.options.append(option) }
                return field
            }
        }
        for var topic in binder.topics.values {
            guard var template = topic.template else { continue }
            template.noteFields = added(template.noteFields)
            template.entryFields = added(template.entryFields)
            guard template != topic.template else { continue }
            topic.template = template
            saveTopic(topic)
        }
    }

    // MARK: - Attachments

    /// An attached file that is on this device, as it can be read.
    private func openedFile(_ attachment: NoteAttachment, of noteID: UUID) async throws -> URL {
        guard let openedFiles else { return repository.layout.attachmentURL(attachment, of: noteID) }
        if let known = opened[attachment.id] { return known }
        let repository = repository
        let file = try await Task.detached(priority: .userInitiated) {
            try repository.openAttachment(attachment, of: noteID, in: openedFiles)
        }.value
        opened[attachment.id] = file
        return file
    }

    /// Copies files onto a note, one after another, off the main actor.
    func addAttachments(_ sources: [NoteAttachmentSource], to noteID: UUID) async {
        guard !sources.isEmpty, write(noteID) else { return }
        importingAttachments[noteID, default: 0] += sources.count
        defer {
            importingAttachments[noteID, default: 0] -= sources.count
            if importingAttachments[noteID, default: 0] <= 0 { importingAttachments[noteID] = nil }
        }
        for source in sources {
            do {
                let repository = repository
                let folder = openedFiles ?? FileManager.default.temporaryDirectory
                _ = try await Task.detached(priority: .userInitiated) {
                    try Self.add(source, to: noteID, in: repository, temporaryFolder: folder)
                }.value
                refresh(noteID)
                onChange([noteID], [])
            } catch {
                fail("Couldn’t Add Attachment", error)
            }
        }
    }

    #if os(iOS)
    /// Makes the note that was shared from another app (`ShareInbox`). Doing it again adds only what is still missing. That
    /// fails, and waits, while the note is in Recently Deleted.
    func takeIn(_ item: SharedItem, opening open: @escaping @Sendable (SharedItem.File) throws -> URL) async throws {
        do {
            try repository.create(StoredNote(manifest: NoteManifest(id: item.id, createdAt: item.stagedAt), text: item.text ?? ""))
        } catch NoteRepositoryError.alreadyExists {}
        guard let note = try repository.loadNote(item.id), !note.manifest.isTombstoned else { return }
        defer {
            refresh(item.id)
            onChange([item.id], [])
        }
        let known = Set(note.attachments.map(\.id) + note.manifest.removedAttachmentIDs)
        for file in item.files where !known.contains(file.id) {
            let (repository, folder) = (repository, openedFiles ?? FileManager.default.temporaryDirectory)
            _ = try await Task.detached(priority: .userInitiated) {
                try Self.add(.file(open(file), name: file.name), id: file.id, to: item.id, in: repository, temporaryFolder: folder)
            }.value
        }
    }
    #endif

    /// Shows a note another thread wrote, as it is by now: it may have been edited or deleted since. Typing not on disk
    /// yet stays on screen, over it.
    private func refresh(_ id: UUID) {
        guard var note = try? repository.loadNote(id), note.manifest.isLive else { return }
        if typing[note.id] != nil, let typed = binder.notes[note.id]?.text { note.text = typed }
        binder.update(note)
    }

    nonisolated private static func add(
        _ source: NoteAttachmentSource, id: UUID = UUID(), to noteID: UUID, in repository: NoteRepository, temporaryFolder: URL
    ) throws -> StoredNote {
        switch source {
        case .data(let data, let declared):
            let image = CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
            let type = image ?? declared ?? .data
            let ext = type.preferredFilenameExtension.map { ".\($0)" } ?? ""
            let file = temporaryFolder.appendingPathComponent(UUID().uuidString + ext)
            try data.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let stamp = Date().formatted(.iso8601.year().month().day().dateTimeSeparator(.space).time(includingFractionalSeconds: false).timeSeparator(.omitted))
            let kind = type.conforms(to: .image) ? "Photo" : "File"
            return try repository.addAttachment(
                from: file, to: noteID, id: id, filename: "\(kind) \(stamp)\(ext)", contentType: type.identifier, pixelSize: pixelSize(of: file)
            )
        case .file(let url, let name):
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? UTType(filenameExtension: url.pathExtension) ?? .data
            var result: Result<StoredNote, any Error> = .failure(CocoaError(.fileReadUnknown))
            var problem: NSError?
            // Has iCloud Drive download a file that isn't on this device yet.
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &problem) { file in
                result = Result {
                    try repository.addAttachment(
                        from: file, to: noteID, id: id, filename: name ?? url.lastPathComponent, contentType: type.identifier,
                        pixelSize: type.conforms(to: .image) ? pixelSize(of: file) : nil
                    )
                }
            }
            if let problem { throw problem }
            return try result.get()
        }
    }

    /// An image's size as it is shown, turned the way it was taken.
    nonisolated private static func pixelSize(of image: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(image as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let isSideways = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        return isSideways ? (height, width) : (width, height)
    }

    func removeAttachment(_ attachmentID: UUID, from noteID: UUID) { change(noteID) { $0.removeAttachment(attachmentID) } }

    func renameAttachment(_ attachmentID: UUID, in noteID: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        change(noteID) { manifest in
            for index in manifest.attachments.indices where manifest.attachments[index].id == attachmentID {
                manifest.attachments[index].filename = name
            }
        }
    }

    /// The attached file on this device, downloaded from iCloud first if it isn't here. Nil, with an alert, if it can't be.
    func localFile(_ attachment: NoteAttachment, of noteID: UUID) async -> URL? {
        guard let note = binder.notes[noteID] else { return nil }
        do {
            if note.localAttachmentIDs.contains(attachment.id) { return try await openedFile(attachment, of: noteID) }
            guard downloadingAttachments.insert(attachment.id).inserted else { return nil }
            defer { downloadingAttachments.remove(attachment.id) }
            _ = try await download(attachment.id, noteID)
            refresh(noteID)
            return try await openedFile(attachment, of: noteID)
        } catch {
            fail("Couldn’t \(isPrivate ? "Open" : "Download") “\(attachment.filename)”", error)
            return nil
        }
    }

    /// A copy of an attached file under the name it shows, for Quick Look and for saving elsewhere. The system clears it
    /// away with the other temporary files.
    func namedCopy(of attachment: NoteAttachment, in noteID: UUID) async -> URL? {
        guard let file = await localFile(attachment, of: noteID) else { return nil }
        var name = attachment.filename.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
        if (name as NSString).pathExtension.isEmpty, !file.pathExtension.isEmpty { name += "." + file.pathExtension }
        let folder = (openedFiles ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("note-files/\(UUID().uuidString)", isDirectory: true)
        let copy = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: copy)
            return copy
        } catch {
            fail("Couldn’t Open “\(attachment.filename)”", error)
            return nil
        }
    }

    /// A picture of an attached file that is on this device, `points` across at most.
    func thumbnail(for attachment: NoteAttachment, of noteID: UUID, points: CGFloat = 240) async -> PlatformImage? {
        guard binder.notes[noteID]?.localAttachmentIDs.contains(attachment.id) == true else { return nil }
        let key = "\(attachment.id)-\(Int(points))"
        if let known = thumbnails[key] { return known }
        guard let file = try? await openedFile(attachment, of: noteID) else { return nil }
        let request = QLThumbnailGenerator.Request(
            fileAt: file, size: CGSize(width: points, height: points), scale: 2, representationTypes: .thumbnail
        )
        request.contentType = UTType(attachment.contentType)
        guard let made = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return nil }
        #if os(iOS)
        thumbnails[key] = made.uiImage
        #else
        thumbnails[key] = made.nsImage
        #endif
        return thumbnails[key]
    }
}
#endif
