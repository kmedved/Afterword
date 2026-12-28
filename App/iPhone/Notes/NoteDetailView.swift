// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI
import VaultCore

/// OneNote-inspired page canvas: calm warm charcoal (dark) / white (light) paper
/// surface whose Title field, 1px hairline rule, locale date/time line,
/// section pill, and field chips scroll away with the body, supporting Plain,
/// Ruled, or Grid paper styles.
struct NoteDetailView: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.pageLayout) private var pageLayout
    @Environment(\.revealList) private var revealList
    let id: UUID
    @Binding var path: [Route]

    @State private var loadedNoteID: UUID?
    @State private var lastSyncedNoteText: String?
    @State private var titleText = ""
    @State private var bodyText = ""
    @State private var titleSyncToken = 0
    @State private var bodySyncToken = 0
    @State private var syncCaretOffset: Int?
    @State private var focusTitleTrigger = 0
    @State private var focusBodyTrigger = 0
    @State private var bodyFocus = EditorFocusRelay()

    @State private var editingProperty: PropertyEditTarget?
    @State private var addingField = false
    @State private var pickingTopics = false
    @State private var addingSubNote = false
    @State private var deleting: UUID?
    @State private var showingHistory = false
    @State private var attachmentPicker: AttachmentPicker?
    @State private var choosingRibbonAttachment = false
    @State private var openAttachment: NoteAttachment?
    @State private var attachmentAction: AttachmentAction?

    var body: some View {
        Group {
            if let item = model.items[id], let note = item.note {
                content(item: item, note: note)
            } else {
                ContentUnavailableView("Note Not Found", systemImage: "questionmark.folder")
            }
        }
        .background(BinderPalette.pageCanvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        // On one stack the page takes the whole screen; with two columns the
        // tabs stay visible next to the list.
        .toolbar(pageLayout == .split ? .automatic : .hidden, for: .tabBar)
        .onDisappear {
            // Keep uncommitted notes alive while still in the tab's stack (tab
            // switch) or while an attachment/camera picker is presented over it.
            if path.contains(.note(id)) || attachmentPicker != nil {
                model.saveDrafts()
            } else {
                model.finishEditing(id)
            }
        }
    }

    @ViewBuilder
    private func content(item: Item, note: NoteContent) -> some View {
        @Bindable var settings = model.settings
        let parent = note.parentID.flatMap { model.items[$0] }.flatMap { $0.note != nil ? $0 : nil }
        let entries = model.entryTemplate(forParent: item)
        let splitInitial = NoteText.split(note.text)
        let effectiveTitle = loadedNoteID == id ? titleText : splitInitial.title
        let effectiveBody = loadedNoteID == id ? bodyText : splitInitial.body
        let reloadVersion = model.editorReloads[id] ?? 0
        let ruleHeight = 1 / max(displayScale, 1)

        NoteEditor(
            initialText: effectiveBody,
            focusOnAppear: splitInitial.title.isEmpty && !splitInitial.body.isEmpty,
            context: editorContext(item: item, isSubNote: parent != nil),
            header: AnyView(
                VStack(alignment: .leading, spacing: 0) {
                    NoteTitleField(
                        text: effectiveTitle,
                        noteFont: settings.noteFont,
                        syncToken: titleSyncToken,
                        focusTrigger: focusTitleTrigger,
                        onUserEdit: { newTitle in
                            titleText = newTitle
                            let joined = NoteText.join(title: newTitle, body: bodyText)
                            lastSyncedNoteText = joined
                            model.updateNoteText(id, joined)
                        },
                        onReturn: { cleanTitle, overflow, caretOffset in
                            titleText = cleanTitle
                            let updatedBody: String
                            if overflow.isEmpty {
                                updatedBody = bodyText
                            } else if bodyText.isEmpty {
                                updatedBody = overflow
                            } else {
                                updatedBody = overflow + "\n" + bodyText
                            }
                            // A plain Return moves the cursor now, within this key
                            // press, so the next letter typed can't land in the title.
                            // A multi-line paste changes the body text, so it goes
                            // through the sync token as before.
                            if !(overflow.isEmpty && bodyFocus.focusBody(caret: caretOffset)) {
                                bodyText = updatedBody
                                syncCaretOffset = caretOffset
                                bodySyncToken += 1
                                focusBodyTrigger += 1
                            }
                            let joined = NoteText.join(title: cleanTitle, body: updatedBody)
                            lastSyncedNoteText = joined
                            model.updateNoteText(id, joined)
                        }
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                    Rectangle()
                        .fill(BinderPalette.pageRule)
                        .frame(height: ruleHeight)
                        .padding(.leading, 20)

                    OneNotePageMetaBar(
                        item: item,
                        parent: parent,
                        entriesLabel: parent == nil ? entries.label : nil,
                        onOpenParent: { openParent(parent) },
                        onOpenTopic: { openTopic($0) },
                        onPickTopics: { pickingTopics = true },
                        onEditProperty: { editingProperty = $0 },
                        onAddField: { addingField = true },
                        onAddSubNote: { addingSubNote = true },
                        onAddAttachment: { attachmentPicker = $0 }
                    )
                }
                .background(BinderPalette.pageCanvas)
                .environment(model)
            ),
            footer: AnyView(
                NoteFooter(
                    id: id,
                    showsSubNotes: parent == nil,
                    onOpen: { path.append(.note($0)) },
                    onAddSubNote: { addingSubNote = true },
                    onAddAttachment: { attachmentPicker = $0 },
                    onOpenAttachment: { openAttachment = $0 },
                    onAttachmentAction: { attachmentAction = $0 },
                    deleting: $deleting
                )
                .environment(model)
            ),
            highlightFirstLineAsTitle: false,
            paperStyle: settings.paperStyle,
            pageBackgroundColor: BinderPalette.pageCanvasUIColor,
            textInsets: UIEdgeInsets(top: 10, left: 15, bottom: 24, right: 15),
            bodySyncToken: bodySyncToken,
            syncCaretOffset: syncCaretOffset,
            focusTrigger: focusBodyTrigger,
            focusRelay: bodyFocus
        ) { newBody in
            bodyText = newBody
            let joined = NoteText.join(title: titleText, body: newBody)
            lastSyncedNoteText = joined
            model.updateNoteText(id, joined)
        }
        // Restoring an older version replaces the text: start a fresh editor.
        .id(reloadVersion)
        .ignoresSafeArea(.container, edges: .bottom)
        .background(BinderPalette.pageCanvas)
        .modifier(AttachmentPickers(noteID: id, picker: $attachmentPicker))
        .onAppear {
            syncFromModel(note: note)
        }
        .onChange(of: note.text) { _, newText in
            guard loadedNoteID == id, newText != lastSyncedNoteText else { return }
            let split = NoteText.split(newText)
            titleText = split.title
            bodyText = split.body
            lastSyncedNoteText = newText
            syncCaretOffset = nil
            titleSyncToken += 1
            bodySyncToken += 1
        }
        .onChange(of: reloadVersion) { _, _ in
            guard let refreshed = model.items[id]?.note else { return }
            let split = NoteText.split(refreshed.text)
            titleText = split.title
            bodyText = split.body
            lastSyncedNoteText = refreshed.text
            syncCaretOffset = nil
            titleSyncToken += 1
            bodySyncToken += 1
        }
        .confirmationDialog("Add Attachment", isPresented: $choosingRibbonAttachment, titleVisibility: .visible) {
            AddAttachmentButtons { attachmentPicker = $0 }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Section(metadata(note)) {
                        if parent == nil {
                            Button("Add to \(entries.label)", systemImage: "plus.square.on.square") { addingSubNote = true }
                            Button("Topics…", systemImage: "number") { pickingTopics = true }
                        }
                        Button("Add Field…", systemImage: "list.bullet.rectangle") { addingField = true }
                        Button(note.pinned ? "Unpin" : "Pin", systemImage: note.pinned ? "pin.slash" : "pin") {
                            model.togglePinned(id)
                            Haptics.tap()
                        }
                        Menu("Add Attachment", systemImage: "paperclip") {
                            AddAttachmentButtons { attachmentPicker = $0 }
                        }
                    }
                    Section {
                        Picker("Paper Style", selection: $settings.paperStyle) {
                            ForEach(NotesSettings.PaperStyle.allCases) { style in
                                Label(style.label, systemImage: style.systemImage).tag(style)
                            }
                        }
                        Picker("Typeface", selection: $settings.noteFont) {
                            ForEach(NotesSettings.NoteFont.allCases) { font in
                                Text(font.label).tag(font)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    Section {
                        Button("Version History", systemImage: "clock.arrow.circlepath") { showingHistory = true }
                        Button("Delete", systemImage: "trash", role: .destructive) { deleting = id }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Note Options")
            }
        }
        .sheet(item: $editingProperty) { target in
            PropertyEditorSheet(target: target) { data in
                model.setProperty(id, field: target.fieldID, name: target.name, data: data)
            } onAddOption: { option in
                model.addOption(option, toField: target.fieldID)
            }
        }
        .sheet(isPresented: $addingField) {
            NewPropertySheet { name, data in
                model.setProperty(id, field: UUID(), name: name, data: data)
            }
        }
        .sheet(isPresented: $pickingTopics) {
            TopicPickerSheet(noteID: id)
        }
        .sheet(isPresented: $addingSubNote) {
            QuickEntrySheet(parentID: id, label: entries.label, fields: entries.fields)
        }
        .modifier(AttachmentActions(noteID: id, action: $attachmentAction))
        .fullScreenCover(item: $openAttachment) { attachment in
            AttachmentViewer(noteID: id, attachment: attachment)
        }
        .sheet(isPresented: $showingHistory) {
            VersionHistoryView(noteID: id) { copy in
                path.append(.note(copy))
            }
        }
        .modifier(DeleteNoteDialog(deleting: $deleting) { deleted in
            // With two columns MainView drops deleted pages from the path
            // (Back can't remove the right column's first page).
            if deleted == id && pageLayout == .stacked { dismiss() }
        })
    }

    private func syncFromModel(note: NoteContent) {
        if loadedNoteID != id {
            let split = NoteText.split(note.text)
            titleText = split.title
            bodyText = split.body
            lastSyncedNoteText = note.text
            loadedNoteID = id
            titleSyncToken += 1
            bodySyncToken += 1
            if let pending = model.pendingAttachmentPicker, pending.noteID == id {
                model.pendingAttachmentPicker = nil
                DispatchQueue.main.async { attachmentPicker = pending.picker }
            } else if note.text.isEmpty {
                focusTitleTrigger += 1
            }
        } else if note.text != lastSyncedNoteText {
            let split = NoteText.split(note.text)
            titleText = split.title
            bodyText = split.body
            lastSyncedNoteText = note.text
            syncCaretOffset = nil
            titleSyncToken += 1
            bodySyncToken += 1
        }
    }

    /// "Edited 5m · 120 words".
    private func metadata(_ note: NoteContent) -> String {
        let words = note.text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        let edited = Date(timeIntervalSince1970: Double(note.modifiedMs) / 1000).compactRelative
        return "Edited \(edited) · \(words) word\(words == 1 ? "" : "s")"
    }

    /// What `#`, `[[` and `/` offer in this note, and what choosing does.
    private func editorContext(item: Item, isSubNote: Bool) -> EditorContext {
        let model = model
        let id = id
        return EditorContext(
            allowsTopics: !isSubNote,
            topics: { query in
                model.topicSuggestions(query).compactMap { topicItem in
                    guard let topic = topicItem.topic else { return nil }
                    return EditorSuggestion(id: topicItem.id.uuidString, title: model.topicPath(topicItem.id),
                                            systemImage: TopicStyle.icon(topic.icon), color: topic.color, action: .topic(topicItem.id))
                }
            },
            links: { query in
                model.linkSuggestions(query, excluding: id).map { note in
                    EditorSuggestion(id: note.id.uuidString, title: note.note?.title ?? "", systemImage: "doc.text",
                                     action: .link(note.note?.title ?? ""))
                }
            },
            commands: { query in
                guard let current = model.items[id] else { return [] }
                var all = [EditorSuggestion]()
                for field in model.suggestedFields(for: current) where current.note?.property(field.id) == nil {
                    all.append(EditorSuggestion(id: "field-\(field.id)", title: field.name, systemImage: PropertyFormat.icon(field.type),
                                                action: .field(field.id)))
                }
                all += [
                    EditorSuggestion(id: "checklist", title: "Checklist", systemImage: "checklist", action: .checklist),
                    EditorSuggestion(id: "heading", title: "Heading", systemImage: "textformat.size", action: .heading),
                    EditorSuggestion(id: "today", title: "Today's Date", systemImage: "calendar", action: .today),
                    EditorSuggestion(id: "link", title: "Link to Note", systemImage: "link", action: .linkNote),
                    EditorSuggestion(id: "field", title: "New Field", systemImage: "list.bullet.rectangle", action: .newField),
                    EditorSuggestion(id: "attach-photo", title: "Attach Photo", systemImage: "photo.on.rectangle", action: .attachPhoto),
                    EditorSuggestion(id: "attach-file", title: "Attach File", systemImage: "paperclip", action: .attachFile),
                ]
                if !isSubNote {
                    let label = model.entryTemplate(forParent: current).label
                    all.append(EditorSuggestion(id: "subnote", title: "Add to \(label)", systemImage: "plus.square.on.square", action: .subNote))
                }
                let wanted = SearchQuery.normalize(query)
                guard !wanted.isEmpty else { return all }
                return all.filter { SearchQuery.normalize($0.title).contains(wanted) }
            },
            perform: { action in
                switch action {
                case .topic(let topicID):
                    model.addTopic(topicID, to: id)
                case .newTopic(let name):
                    if let topicID = model.createTopic(TopicContent(name: name, icon: "number", color: "blue", createdMs: 0, modifiedMs: 0)) {
                        model.addTopic(topicID, to: id)
                    }
                case .field(let fieldID):
                    if let current = model.items[id], let field = model.suggestedFields(for: current).first(where: { $0.id == fieldID }) {
                        if field.type == .bool {
                            model.setProperty(id, field: field.id, name: field.name, data: .bool(true))
                        } else {
                            editingProperty = PropertyEditTarget(definition: field)
                        }
                    }
                case .newField:
                    addingField = true
                case .subNote:
                    addingSubNote = true
                case .attachPhoto:
                    attachmentPicker = .photos
                case .attachFile:
                    attachmentPicker = .files
                default:
                    break
                }
            },
            openLink: { title in
                if let target = model.note(titled: title) {
                    path.append(.note(target.id))
                } else if let created = model.createNote(titled: title) {
                    path.append(.note(created))
                }
            },
            onAttach: {
                choosingRibbonAttachment = true
            }
        )
    }

    private func openParent(_ parent: Item?) {
        guard let parent else { return }
        if path.count >= 2, path[path.count - 2] == .note(parent.id), path.last == .note(id) {
            path.removeLast()
        } else {
            path.append(.note(parent.id))
        }
    }

    /// Opens a section from the page's chip. With two columns it shows in the
    /// list column (once, even if tapped again) and this page stays open.
    private func openTopic(_ topicID: UUID) {
        let route = Route.notes(.topic(topicID))
        switch pageLayout {
        case .stacked:
            path.append(route)
        case .split:
            var lists = path.listRoutes
            if lists.last != route { lists.append(route) }
            path = lists + path.pageRoutes
            revealList()
        }
    }
}

/// OneNote date & time line directly under the title rule (`6/12/24    10:25 AM`),
/// paired with a quiet trailing section/parent pill and compact `+` menu, plus an
/// optional fields row shown only when the page has custom properties.
struct OneNotePageMetaBar: View {
    @Environment(NotesStore.self) private var model
    let item: Item
    let parent: Item?
    /// What this note's sub-notes are called; nil for a sub-note.
    let entriesLabel: String?
    let onOpenParent: () -> Void
    let onOpenTopic: (UUID) -> Void
    let onPickTopics: () -> Void
    let onEditProperty: (PropertyEditTarget) -> Void
    let onAddField: () -> Void
    let onAddSubNote: () -> Void
    let onAddAttachment: (AttachmentPicker) -> Void

    var body: some View {
        let note = item.note!
        let stamp = NoteText.pageDateAndTime(ms: note.createdMs)
        let suggested = model.suggestedFields(for: item).filter { field in note.property(field.id) == nil }
        let validTopicIDs = note.topicIDs.filter { model.items[$0]?.topic != nil }

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 18) {
                    Text(stamp.date)
                    Text(stamp.time)
                }
                .font(.system(size: 13, weight: .regular).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

                Spacer(minLength: 6)

                if let parent {
                    Button(action: onOpenParent) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.turn.left.up")
                                .font(.caption2)
                            Text(parent.note?.title.isEmpty == false ? parent.note!.title : "Parent")
                                .lineLimit(1)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(BinderPalette.cardFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open parent note")
                } else if let firstID = validTopicIDs.first, let topic = model.items[firstID]?.topic {
                    let tint = TopicStyle.color(topic.color)
                    let extra = validTopicIDs.count > 1 ? " +\(validTopicIDs.count - 1)" : ""
                    Menu {
                        ForEach(validTopicIDs, id: \.self) { topicID in
                            if let t = model.items[topicID]?.topic {
                                Button("Open \(t.name)", systemImage: "arrow.right") { onOpenTopic(topicID) }
                            }
                        }
                        Button("Change Topics…", systemImage: "number", action: onPickTopics)
                        if validTopicIDs.count == 1 {
                            Button("Remove from \(topic.name)", systemImage: "minus.circle", role: .destructive) {
                                model.setTopics(item.id, note.topicIDs.filter { $0 != firstID })
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(tint)
                                .frame(width: 3, height: 12)
                            Text("\(topic.name)\(extra)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(tint.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Menu {
                    if !suggested.isEmpty {
                        Section("Fields") {
                            ForEach(suggested) { field in
                                Button(field.name, systemImage: PropertyFormat.icon(field.type)) {
                                    if field.type == .bool {
                                        model.setProperty(item.id, field: field.id, name: field.name, data: .bool(true))
                                    } else {
                                        onEditProperty(PropertyEditTarget(definition: field))
                                    }
                                }
                            }
                        }
                    }
                    Button("New Field…", systemImage: "list.bullet.rectangle", action: onAddField)
                    if parent == nil {
                        Button(validTopicIDs.isEmpty ? "Add to Topic…" : "Topics…", systemImage: "number", action: onPickTopics)
                    }
                    if let entriesLabel {
                        Button("Add to \(entriesLabel)", systemImage: "plus.square.on.square", action: onAddSubNote)
                    }
                    Section("Attachment") {
                        AddAttachmentButtons(onAdd: onAddAttachment)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                        if !suggested.isEmpty {
                            Text("\(suggested.count)")
                                .font(.caption2.monospacedDigit())
                        }
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .frame(minHeight: 24)
                    .background(Color(uiColor: .tertiarySystemFill).opacity(0.7), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add")
                .accessibilityIdentifier("note-add-menu")
            }

            if !note.properties.isEmpty {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(note.properties) { value in
                        Button {
                            onEditProperty(PropertyEditTarget(value: value, definition: definition(for: value.id)))
                        } label: {
                            PropertyChip(value: value)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func definition(for fieldID: UUID) -> PropertyDefinition? {
        model.suggestedFields(for: item).first { $0.id == fieldID }
    }
}

/// Under the note's text: its attachments, sub-notes, then notes that link to it.
struct NoteFooter: View {
    @Environment(NotesStore.self) private var model
    let id: UUID
    let showsSubNotes: Bool
    let onOpen: (UUID) -> Void
    let onAddSubNote: () -> Void
    let onAddAttachment: (AttachmentPicker) -> Void
    let onOpenAttachment: (NoteAttachment) -> Void
    let onAttachmentAction: (AttachmentAction) -> Void
    @Binding var deleting: UUID?

    var body: some View {
        let children = showsSubNotes ? model.subNotes(of: id) : []
        let entries = model.items[id].map { model.entryTemplate(forParent: $0) }
        let backlinks = model.backlinks(to: id)
        let attachments = model.items[id]?.note?.attachments ?? []
        let importing = model.importingAttachments[id] ?? 0
        let showsEntriesSection = showsSubNotes && (entries?.defined == true || !children.isEmpty)
        let hasContent = !attachments.isEmpty || importing > 0 || showsEntriesSection || !backlinks.isEmpty

        if hasContent {
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(BinderPalette.pageRule.opacity(0.6))
                    .frame(height: 0.5)
                    .padding(.leading, 20)
                AttachmentStrip(noteID: id, onAdd: onAddAttachment, onOpen: onOpenAttachment, onAction: onAttachmentAction)
                if showsSubNotes, let entries, entries.defined || !children.isEmpty {
                    DenseSectionHeader(title: entries.label, count: children.isEmpty ? nil : children.count) {
                        Button(action: onAddSubNote) {
                            Label("Add", systemImage: "plus")
                        }
                        .accessibilityLabel("Add to \(entries.label)")
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 4)
                    ForEach(children) { child in
                        row(child, context: false)
                    }
                    if children.isEmpty {
                        Text("Sub-pages live under this page, with their own fields.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 4)
                    }
                }
                if !backlinks.isEmpty {
                    DenseSectionHeader(title: "Linked From", count: backlinks.count)
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                        .padding(.bottom, 4)
                    ForEach(backlinks) { item in
                        row(item, context: true)
                    }
                }
            }
            .padding(.bottom, 44)
            .background(BinderPalette.pageCanvas)
        }
    }

    private func row(_ item: Item, context: Bool) -> some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(BinderPalette.pageRule.opacity(0.6))
                .frame(height: 0.5)
                .padding(.leading, 20)
            Button { onOpen(item.id) } label: {
                NoteRow(item: item, showContext: context)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(item.note?.pinned == true ? "Unpin" : "Pin", systemImage: "pin") { model.togglePinned(item.id) }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = item.id }
            }
        }
    }
}

// MARK: - Chips

struct Chip: View {
    let text: String
    var systemImage: String?
    var tint: Color = .secondary
    var dashed = false

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage).imageScale(.small) }
            if !text.isEmpty { Text(text).lineLimit(1) }
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(dashed ? Color.secondary : tint)
        .padding(.horizontal, 9)
        .frame(minHeight: 28)
        .background {
            if dashed {
                Capsule().strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3]))
                    .foregroundStyle(.tertiary)
            } else {
                Capsule().fill(tint.opacity(0.13))
            }
        }
        .contentShape(Capsule().inset(by: -6))
    }
}

/// A field on a note: "★★★★☆", "✓ Booked", "Price 24", "Visited Nov 28".
/// The name is quiet and the value stands out, the same in every row and chip.
struct PropertyChip: View {
    let value: PropertyValue

    var body: some View {
        Group {
            switch value.data {
            case .rating(let stars):
                Text(String(repeating: "★", count: stars) + String(repeating: "☆", count: max(0, 5 - stars)))
                    .foregroundStyle(.yellow)
            case .bool(let yes):
                Text("\(Image(systemName: yes ? "checkmark" : "xmark")) \(value.name)")
                    .foregroundStyle(yes ? Color.primary : Color.secondary)
            default:
                Text("\(Text(value.name).foregroundStyle(.secondary)) \(PropertyFormat.display(value.data))")
                    .foregroundStyle(.primary)
            }
        }
        .font(.footnote.weight(.medium))
        .lineLimit(1)
        .padding(.horizontal, 9)
        .frame(minHeight: 28)
        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
        .contentShape(Capsule().inset(by: -6))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibility)
    }

    private var accessibility: String {
        switch value.data {
        case .rating(let stars): "\(value.name): \(stars) stars"
        case .bool(let yes): "\(value.name): \(yes ? "Yes" : "No")"
        default: "\(value.name): \(PropertyFormat.display(value.data))"
        }
    }
}

// MARK: - Editing fields

/// A field being edited on one note.
struct PropertyEditTarget: Identifiable {
    let fieldID: UUID
    let name: String
    let type: PropertyType
    let options: [String]
    let current: PropertyData?

    var id: UUID { fieldID }

    init(definition: PropertyDefinition) {
        fieldID = definition.id
        name = definition.name
        type = definition.type
        options = definition.options
        current = nil
    }

    init(value: PropertyValue, definition: PropertyDefinition?) {
        fieldID = value.id
        name = value.name
        type = value.type
        var options = definition?.options ?? []
        if case .select(let chosen) = value.data, !options.contains(chosen) { options.append(chosen) }
        self.options = options
        current = value.data
    }
}

struct PropertyEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let target: PropertyEditTarget
    let onSave: (PropertyData?) -> Void
    let onAddOption: (String) -> Void
    @State private var value: PropertyData?
    @State private var options: [String] = []

    var body: some View {
        NavigationStack {
            Form {
                Section(target.name) {
                    PropertyInput(type: target.type, options: $options, value: $value, onAddOption: onAddOption)
                }
                if target.current != nil {
                    Section {
                        Button("Remove \(target.name)", role: .destructive) {
                            onSave(nil)
                            dismiss()
                        }
                    }
                }
            }
            .listSectionSpacing(.compact)
            .navigationTitle(target.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(PropertyFormat.normalized(value))
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            value = target.current
            options = target.options
        }
    }
}

/// Adds a one-off field to a single note.
struct NewPropertySheet: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: (String, PropertyData) -> Void
    @State private var name = ""
    @State private var type = PropertyType.rating
    @State private var value: PropertyData?
    @State private var options: [String] = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. Rating, Price, Status)", text: $name)
                    Picker("Type", selection: $type) {
                        ForEach(PropertyType.allCases.filter { $0 != .select }, id: \.self) { type in
                            Text(type.label).tag(type)
                        }
                    }
                } footer: {
                    Text("This adds a field to this note only. To give every note in a topic the same fields, edit the topic.")
                }
                Section("Value") {
                    PropertyInput(type: type, options: $options, value: $value, onAddOption: nil)
                        .id(type)
                }
            }
            .listSectionSpacing(.compact)
            .navigationTitle("Add Field")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        if let data = PropertyFormat.normalized(value) {
                            onSave(name.trimmingCharacters(in: .whitespaces), data)
                        }
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || PropertyFormat.normalized(value) == nil)
                }
            }
            .onChange(of: type) { value = nil }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The input control for one field type.
struct PropertyInput: View {
    let type: PropertyType
    @Binding var options: [String]
    @Binding var value: PropertyData?
    var onAddOption: ((String) -> Void)?
    @State private var newOption = ""

    var body: some View {
        switch type {
        case .rating:
            StarPicker(stars: Binding(
                get: { if case .rating(let stars) = value { stars } else { 0 } },
                set: { value = $0 == 0 ? nil : .rating($0) }
            ))
        case .number:
            TextField("Number", text: Binding(
                get: { if case .number(let text) = value { text } else { "" } },
                set: { value = $0.isEmpty ? nil : .number($0) }
            ))
            .keyboardType(.decimalPad)
        case .text:
            TextField("Text", text: Binding(
                get: { if case .text(let text) = value { text } else { "" } },
                set: { value = $0.isEmpty ? nil : .text($0) }
            ), axis: .vertical)
        case .bool:
            Toggle("Yes", isOn: Binding(
                get: { if case .bool(let yes) = value { yes } else { false } },
                set: { value = .bool($0) }
            ))
        case .date:
            if case .date(let text) = value, let date = PropertyFormat.date(from: text) {
                DatePicker("Date", selection: Binding(
                    get: { date },
                    set: { value = .date(PropertyFormat.dateString($0)) }
                ), displayedComponents: .date)
                Button("Clear Date", role: .destructive) { value = nil }
            } else {
                Button("Set Date (Today)") { value = .date(PropertyFormat.dateString(Date())) }
            }
        case .select:
            Picker("Choice", selection: Binding(
                get: { if case .select(let chosen) = value { chosen } else { "" } },
                set: { value = $0.isEmpty ? nil : .select($0) }
            )) {
                Text("None").tag("")
                ForEach(options, id: \.self) { option in
                    Text(option).tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            if let onAddOption {
                HStack {
                    TextField("New choice", text: $newOption)
                    Button("Add") {
                        let option = newOption.trimmingCharacters(in: .whitespaces)
                        guard !option.isEmpty else { return }
                        if !options.contains(option) {
                            options.append(option)
                            onAddOption(option)
                        }
                        value = .select(option)
                        newOption = ""
                    }
                    .disabled(newOption.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

struct StarPicker: View {
    @Binding var stars: Int

    var body: some View {
        HStack(spacing: 10) {
            ForEach(1 ... 5, id: \.self) { index in
                Button {
                    stars = stars == index ? 0 : index
                } label: {
                    Image(systemName: index <= stars ? "star.fill" : "star")
                        .font(.title2)
                        .foregroundStyle(index <= stars ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(index) star\(index == 1 ? "" : "s")")
            }
        }
        .padding(.vertical, 4)
    }
}

enum PropertyFormat {
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func dateString(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    static func icon(_ type: PropertyType) -> String {
        switch type {
        case .rating: "star"
        case .number: "number"
        case .date: "calendar"
        case .text: "text.alignleft"
        case .bool: "checkmark.circle"
        case .select: "list.bullet"
        }
    }

    static func date(from string: String) -> Date? {
        dayFormatter.date(from: string)
    }

    /// A field value inside a one-line summary: stars for ratings, a check
    /// for yes/no, and "Name value" for the rest.
    static func inline(_ value: PropertyValue) -> Text {
        switch value.data {
        case .rating(let stars):
            Text(String(repeating: "★", count: stars) + String(repeating: "☆", count: max(0, 5 - stars)))
                .foregroundStyle(.yellow)
        case .bool(let yes):
            Text("\(yes ? "✓" : "✗") \(value.name)")
        default:
            Text("\(Text(value.name).foregroundStyle(.tertiary)) \(display(value.data))")
        }
    }

    static func display(_ data: PropertyData) -> String {
        switch data {
        case .date(let text):
            return date(from: text)?.shortDay ?? text
        case .number(let text):
            guard let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { return text }
            return decimal.formatted(.number)
        default:
            return data.displayText
        }
    }

    /// Cleans up typed values: numbers accept "," as the decimal mark and lose
    /// stray characters; empty text becomes no value.
    static func normalized(_ data: PropertyData?) -> PropertyData? {
        guard let data else { return nil }
        switch data {
        case .number(let raw):
            // "1,200.50" (thousands separators) and "4,5" (decimal comma) both work.
            let separatorsRemoved = raw.contains(".") ? raw.replacingOccurrences(of: ",", with: "") : raw.replacingOccurrences(of: ",", with: ".")
            let cleaned = separatorsRemoved.filter { "0123456789.-".contains($0) }
            guard let decimal = Decimal(string: cleaned, locale: Locale(identifier: "en_US_POSIX")),
                  cleaned.range(of: "^-?[0-9]*\\.?[0-9]*$", options: .regularExpression) != nil,
                  cleaned.contains(where: \.isNumber) else { return nil }
            var text = "\(decimal)"
            if text.hasPrefix(".") { text = "0" + text }
            return .number(text)
        case .text(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : .text(trimmed)
        case .rating(let stars):
            return (1 ... 5).contains(stars) ? data : nil
        default:
            return data
        }
    }
}

// MARK: - Topics and quick entry

/// Choose which topics a note is in.
struct TopicPickerSheet: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let noteID: UUID
    @State private var selected: [UUID] = []
    @State private var addingTopic = false
    @State private var newTopicName = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(flattened(), id: \.id) { entry in
                    Button {
                        if let index = selected.firstIndex(of: entry.id) { selected.remove(at: index) } else { selected.append(entry.id) }
                    } label: {
                        HStack(spacing: 12) {
                            SectionTabGlyph(color: TopicStyle.color(entry.color), style: .nested)
                                .scaleEffect(y: 0.72)
                                .padding(.leading, CGFloat(entry.depth) * 18)
                            Text(entry.name).foregroundStyle(.primary)
                            Spacer()
                            if selected.contains(entry.id) {
                                Image(systemName: "checkmark").foregroundStyle(libraryTint)
                            }
                        }
                    }
                }
                Button {
                    newTopicName = ""
                    addingTopic = true
                } label: {
                    Label("New Topic…", systemImage: "plus")
                }
            }
            .navigationTitle("Topics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        model.setTopics(noteID, selected)
                        dismiss()
                    }
                }
            }
            .alert("New Topic", isPresented: $addingTopic) {
                TextField("Name", text: $newTopicName)
                Button("Create") {
                    if let id = model.createTopic(TopicContent(name: newTopicName, icon: "number", color: "blue", createdMs: 0, modifiedMs: 0)) {
                        selected.append(id)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .onAppear { selected = model.items[noteID]?.note?.topicIDs ?? [] }
    }

    private struct Entry {
        let id: UUID
        let name: String
        let icon: String?
        let color: String?
        let depth: Int
    }

    private func flattened() -> [Entry] {
        var result = [Entry]()
        func walk(_ nodes: [TopicNode], depth: Int) {
            for node in nodes {
                result.append(Entry(id: node.id, name: node.name, icon: node.icon, color: node.color, depth: depth))
                walk(node.children ?? [], depth: depth + 1)
            }
        }
        walk(model.topicTree(), depth: 0)
        return result
    }
}

/// Fast entry of a sub-note: title, the topic's fields for sub-notes, and a
/// few lines of text. Saves immediately; "Save & Add Another" keeps going.
struct QuickEntrySheet: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let parentID: UUID
    let label: String
    let fields: [PropertyDefinition]
    var onSaved: () -> Void = {}

    @State private var title = ""
    @State private var bodyText = ""
    @State private var values: [UUID: PropertyData] = [:]
    @State private var savedCount = 0
    @FocusState private var titleFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                        .font(.headline)
                        .autocorrectionDisabled()
                        .focused($titleFocused)
                        .submitLabel(.next)
                    TextField("Notes (optional)", text: $bodyText, axis: .vertical)
                        .lineLimit(2 ... 6)
                        .autocorrectionDisabled()
                }
                ForEach(fields) { field in
                    Section(field.name) {
                        PropertyInput(type: field.type, options: .constant(field.options), value: Binding(
                            get: { values[field.id] },
                            set: { values[field.id] = $0 }
                        ), onAddOption: { option in model.addOption(option, toField: field.id) })
                    }
                }
                Section {
                    Button("Save & Add Another") { save(another: true) }
                        .disabled(!canSave)
                } footer: {
                    if savedCount > 0 { Text("Saved \(savedCount).") }
                }
            }
            .listSectionSpacing(.compact)
            .navigationTitle("Add to \(label)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(savedCount > 0 ? "Done" : "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(another: false) }
                        .disabled(!canSave)
                }
            }
            .onAppear { titleFocused = true }
        }
    }

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save(another: Bool) {
        let trimmedBody = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines) + (trimmedBody.isEmpty ? "" : "\n" + trimmedBody)
        let properties = fields.compactMap { field -> PropertyValue? in
            guard let data = PropertyFormat.normalized(values[field.id]) else { return nil }
            return PropertyValue(id: field.id, name: field.name, data: data)
        }
        guard model.createSubNote(parent: parentID, text: text, properties: properties) != nil else { return }
        savedCount += 1
        onSaved()
        if another {
            title = ""
            bodyText = ""
            values = [:]
            titleFocused = true
        } else {
            dismiss()
        }
    }
}
