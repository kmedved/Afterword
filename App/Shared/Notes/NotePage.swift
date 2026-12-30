#if os(iOS) || os(macOS)
import AfterwordCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Where a new attachment comes from.
enum AttachmentPicker {
    case photos, camera, files
}

/// One open page: what is typed on it, and the sheets it is showing.
@MainActor @Observable
final class NotePage {
    let model: NotesStore
    let noteID: UUID

    var editingField: FieldEditTarget?
    var isAddingField = false
    var isPickingTopics = false
    var isAddingSubNote = false
    var isShowingVersions = false
    /// This page, or a sub-note listed on it.
    var deleting: UUID?
    var picker: AttachmentPicker?
    var attachmentAction: AttachmentAction?

    @ObservationIgnored var openNote: (UUID) -> Void = { _ in }
    @ObservationIgnored var openTopic: (UUID) -> Void = { _ in }
    @ObservationIgnored var openRecording: (UUID) -> Void = { _ in }

    init(model: NotesStore, noteID: UUID) {
        self.model = model
        self.noteID = noteID
    }

    var note: StoredNote? { model.note(noteID) }
    var title: String { NoteText.split(note?.text ?? "").title }
    var body: String { NoteText.split(note?.text ?? "").body }

    func setTitle(_ title: String) { model.updateText(noteID, NoteText.join(title: title, body: body)) }
    func setBody(_ body: String) { model.updateText(noteID, NoteText.join(title: title, body: body)) }

    /// Return in the title, or several lines pasted there: what comes after the first line goes on top of the body.
    func breakTitle(_ title: String, rest: String) {
        let body = body
        model.updateText(noteID, NoteText.join(title: title, body: rest.isEmpty || body.isEmpty ? rest + body : rest + "\n" + body))
    }

    /// Opens the note `[[title]]` leads to, making it first if there is none.
    func openLink(_ title: String) { openNote(model.binder.note(titled: title)?.id ?? model.createNote(text: title)) }

    /// Sets a field: a yes/no right away, anything else in its sheet.
    func add(_ field: NoteFieldDefinition) {
        if field.type == .bool {
            model.setField(field.id, of: noteID, name: field.name, data: .bool(true))
        } else {
            editingField = FieldEditTarget(field)
        }
    }

    func edit(_ value: NoteFieldValue) {
        let definition = note.flatMap { model.binder.suggestedFields(for: $0).first { $0.id == value.id } }
        editingField = FieldEditTarget(value, definition: definition)
    }
}

/// The ways to add an attachment, as menu buttons.
struct AddAttachmentButtons: View {
    let choose: (AttachmentPicker) -> Void

    var body: some View {
        Button("Photo Library", systemImage: "photo.on.rectangle") { choose(.photos) }
        #if os(iOS)
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            Button("Take Photo", systemImage: "camera") { choose(.camera) }
        }
        #endif
        Button("Choose File", systemImage: "folder") { choose(.files) }
    }
}

// MARK: - Around the text

/// Under the title: when the note was made, the topic or note it is in, and a menu that adds to it. Then its fields.
struct NotePageHeader: View {
    let page: NotePage
    let note: StoredNote

    private var model: NotesStore { page.model }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 14) {
                    Text(note.createdAt.formatted(date: .numeric, time: .omitted))
                    Text(note.createdAt.formatted(date: .omitted, time: .shortened))
                }
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                Spacer(minLength: 6)
                if let recordingID = note.manifest.recordingID {
                    Button { page.openRecording(recordingID) } label: { pill("Recording", tint: BinderPalette.tint) { Image(systemName: "waveform").font(.caption2) } }
                        .buttonStyle(.plain)
                        .help("Show the recording this note was made from")
                }
                if let parent = model.note(note.parentID) {
                    Button { page.openNote(parent.id) } label: {
                        pill(parent.title.isEmpty ? "Parent" : parent.title) { Image(systemName: "arrow.turn.left.up").font(.caption2) }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open the note this belongs to")
                } else {
                    topicMenu
                }
                addMenu
            }
            if !note.fields.isEmpty {
                WrapFlowLayout {
                    ForEach(note.fields) { value in
                        Button { page.edit(value) } label: { FieldChip(value: value) }.buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private func pill(_ text: String, tint: Color? = nil, @ViewBuilder mark: () -> some View) -> some View {
        HStack(spacing: 5) {
            mark()
            Text(text).font(.caption.weight(.medium)).lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(tint?.opacity(0.14) ?? BinderPalette.cardFill, in: Capsule())
        .contentShape(Capsule())
    }

    @ViewBuilder
    private var topicMenu: some View {
        let topics = note.topicIDs.compactMap { model.topic($0) }
        if let first = topics.first {
            let tint = TopicStyle.color(first.color)
            Menu {
                ForEach(topics) { topic in Button("Open \(topic.name)", systemImage: "arrow.right") { page.openTopic(topic.id) } }
                Button("Change Topics…", systemImage: "number") { page.isPickingTopics = true }
                if topics.count == 1 {
                    Button("Remove from \(first.name)", systemImage: "minus.circle") { model.changeTopics(of: note.id, from: [first.id], to: []) }
                }
            } label: {
                pill(topics.count > 1 ? "\(first.name) +\(topics.count - 1)" : first.name, tint: tint) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(tint).frame(width: 3, height: 12)
                }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var addMenu: some View {
        let fields = model.binder.suggestedFields(for: note).filter { note.manifest.field($0.id) == nil }
        let isTopLevel = model.binder.isTopLevel(note)
        return Menu {
            if !fields.isEmpty {
                Section("Fields") {
                    ForEach(fields) { field in Button(field.name, systemImage: NoteFieldFormat.icon(field.type)) { page.add(field) } }
                }
            }
            Button("New Field…", systemImage: "list.bullet.rectangle") { page.isAddingField = true }
            if isTopLevel {
                Button("Topics…", systemImage: "number") { page.isPickingTopics = true }
                Button("Add to \(model.binder.entryTemplate(forParent: note).label)…", systemImage: "plus.square.on.square") { page.isAddingSubNote = true }
            }
            Section("Attachment") { AddAttachmentButtons { page.picker = $0 } }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                if !fields.isEmpty { Text("\(fields.count)").font(.caption2.monospacedDigit()) }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .frame(minHeight: 24)
            .background(BinderPalette.fill, in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Add")
        .accessibilityIdentifier("note-add-menu")
    }
}

/// Under the text: attachments, sub-notes, then the notes that link here.
struct NotePageFooter: View {
    let page: NotePage
    let note: StoredNote

    private var model: NotesStore { page.model }

    var body: some View {
        let subNotes = model.binder.subNotes(of: note.id)
        let entries = model.binder.entryTemplate(forParent: note)
        let showsSubNotes = !subNotes.isEmpty || entries.isDefined && model.binder.isTopLevel(note)
        let backlinks = model.binder.backlinks(to: note.id)
        let hasAttachments = !note.attachments.isEmpty || model.importingAttachments[note.id] != nil

        if hasAttachments || showsSubNotes || !backlinks.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                rule
                AttachmentStrip(note: note) { page.attachmentAction = $0 } add: { AddAttachmentButtons { page.picker = $0 } }
                if showsSubNotes {
                    heading(entries.label, count: subNotes.count) {
                        Button("Add", systemImage: "plus") { page.isAddingSubNote = true }.accessibilityLabel("Add to \(entries.label)")
                    }
                    ForEach(subNotes) { row($0, showsContext: false) }
                }
                if !backlinks.isEmpty {
                    heading("Linked From", count: backlinks.count) { EmptyView() }
                    ForEach(backlinks) { row($0, showsContext: true) }
                }
            }
            .padding(.bottom, 44)
            .environment(model)
        }
    }

    private var rule: some View {
        Rectangle().fill(BinderPalette.pageRule.opacity(0.6)).frame(height: 0.5).padding(.leading, 20)
    }

    private func heading(_ title: String, count: Int, @ViewBuilder trailing: () -> some View) -> some View {
        DenseSectionHeader(title: title, count: count == 0 ? nil : count, trailing: trailing)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 4)
    }

    private func row(_ note: StoredNote, showsContext: Bool) -> some View {
        VStack(spacing: 0) {
            rule
            Button { page.openNote(note.id) } label: {
                NoteRow(note: note, showsContext: showsContext).padding(.horizontal, 20).padding(.vertical, 9)
            }
            .buttonStyle(.plain)
            .contextMenu { NoteActionButtons(note: note, deleting: Binding(get: { page.deleting }, set: { page.deleting = $0 })) }
        }
    }
}

/// What a page's options menu holds.
struct NotePageMenu: View {
    let page: NotePage
    let note: StoredNote

    var body: some View {
        @Bindable var settings = page.model.settings
        let words = note.text.split(whereSeparator: \.isWhitespace).count
        Section("Edited \(note.modifiedAt.compactRelative) · \(NotesStore.counted(words, "word"))") {
            NoteActionButtons(note: note, deleting: Binding(get: { page.deleting }, set: { page.deleting = $0 }))
            Button("Versions…", systemImage: "clock.arrow.circlepath") { page.isShowingVersions = true }
            ShareLink("Share Text…", item: note.text)
        }
        Section {
            Picker("Paper", systemImage: "doc", selection: $settings.paperStyle) {
                ForEach(NotesSettings.PaperStyle.allCases) { Label($0.label, systemImage: $0.systemImage).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("Typeface", systemImage: "textformat", selection: $settings.noteFont) {
                ForEach(NotesSettings.NoteFont.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
        }
    }
}

// MARK: - Sheets

extension View {
    /// Everything a page can put in front of itself.
    func notePageSheets(_ page: NotePage, store: AfterwordStore, onDeleted: @escaping () -> Void) -> some View {
        modifier(NotePageSheets(store: store, page: page, onDeleted: onDeleted))
    }
}

private struct NotePageSheets: ViewModifier {
    let store: AfterwordStore
    @Bindable var page: NotePage
    let onDeleted: () -> Void

    @State private var photos: [PhotosPickerItem] = []

    private var model: NotesStore { page.model }

    func body(content: Content) -> some View {
        content
            .sheet(item: $page.editingField) { FieldEditorSheet(target: $0, noteID: page.noteID).environment(model) }
            .sheet(isPresented: $page.isAddingField) { NewFieldSheet(noteID: page.noteID).environment(model) }
            .sheet(isPresented: $page.isPickingTopics) { TopicPickerSheet(noteID: page.noteID).environment(model) }
            .sheet(isPresented: $page.isAddingSubNote) {
                if let note = page.note { QuickEntrySheet(parent: note).environment(model) }
            }
            .sheet(isPresented: $page.isShowingVersions) { NoteHistorySheet(noteID: page.noteID).environment(model) }
            .deleteNoteDialog($page.deleting, model: model) { if $0 == page.noteID { onDeleted() } }
            .noteAttachments(of: page.noteID, action: $page.attachmentAction, store: store)
            .photosPicker(
                isPresented: shows(.photos), selection: $photos, maxSelectionCount: 10, matching: .images, preferredItemEncoding: .current
            )
            .onChange(of: photos) { _, chosen in
                guard !chosen.isEmpty else { return }
                photos = []
                Task { await add(chosen) }
            }
            .background {
                // On a view of its own: one view presents only one file panel.
                Color.clear.fileImporter(isPresented: shows(.files), allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                    switch result {
                    case .success(let urls): Task { await model.addAttachments(urls.map { .file($0) }, to: page.noteID) }
                    case .failure(let error): model.alert = AlertMessage(title: "Couldn’t Add Attachment", message: error.localizedDescription)
                    }
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: shows(.camera)) {
                CameraPicker { photo in
                    page.picker = nil
                    if let photo { Task { await model.addAttachments([.data(photo, type: .jpeg)], to: page.noteID) } }
                }
                .ignoresSafeArea()
            }
            #endif
    }

    private func shows(_ picker: AttachmentPicker) -> Binding<Bool> {
        Binding(get: { page.picker == picker }, set: { if !$0, page.picker == picker { page.picker = nil } })
    }

    private func add(_ photos: [PhotosPickerItem]) async {
        var sources: [NoteAttachmentSource] = []
        for photo in photos {
            do {
                guard let data = try await photo.loadTransferable(type: Data.self) else { continue }
                sources.append(.data(data, type: photo.supportedContentTypes.first))
            } catch {
                model.alert = AlertMessage(title: "Couldn’t Add Photo", message: error.localizedDescription)
            }
        }
        await model.addAttachments(sources, to: page.noteID)
    }
}
#endif
