// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113): its Notebooks, Home and Search tabs, as one screen.

import SwiftUI
import UniformTypeIdentifiers
import VaultCore

enum Route: Hashable {
    case notes(NoteFilter)
    case note(UUID)
    case recentlyDeleted
}

extension View {
    /// The line under a screen's title, from iOS 26 on.
    @ViewBuilder
    func notesSubtitle(_ text: String) -> some View {
        if #available(iOS 26.0, *) { navigationSubtitle(text) } else { self }
    }
}

/// The Notes tab.
struct NotesRootView: View {
    @Bindable var notes: NotesStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var path: [Route] = []
    @State private var windowWidth: CGFloat = 0
    @State private var showsImport = false

    /// One sheet at a time, changing from one to the next. It's up here because what's under it changes while notes move in.
    private enum Sheet: Identifiable {
        case importing
        case recoveryKey(RecoveryPhrase)
        case receipt(MigrationReceipt)

        var id: String {
            switch self {
            case .importing: "importing"
            case .recoveryKey: "recovery-key"
            case .receipt(let receipt): receipt.code
            }
        }
    }

    private var sheet: Binding<Sheet?> {
        Binding {
            if let receipt = notes.finishedMigration { return .receipt(receipt) }
            if let phrase = notes.newRecoveryPhrase { return .recoveryKey(phrase) }
            return showsImport ? .importing : nil
        } set: { new in
            guard new == nil else { return }
            notes.finishedMigration = nil
            notes.newRecoveryPhrase = nil
            showsImport = false
        }
    }

    /// Two columns (lists | page) only when the window is regular in both directions and at least 800 points wide:
    /// iPhone Duo held open sideways. Everything else keeps the single stack.
    private var layout: PageLayout {
        horizontalSizeClass == .regular && verticalSizeClass == .regular && windowWidth >= 800 ? .split : .stacked
    }

    var body: some View {
        Group {
            switch notes.phase {
            case .open:
                NotesColumns(path: $path, layout: layout) { NotesBinderView(path: $path, showsImport: $showsImport) }
            case .opening:
                ProgressView()
            case .setup, .restoring:
                NavigationStack { NotesSetupView() }
            case .needsRecoveryKey:
                NavigationStack { NotesRecoveryView() }
            case .unavailable(let reason):
                ContentUnavailableView {
                    Label("Notes Can’t Open", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(reason)
                } actions: {
                    Button("Try Again") { notes.open() }
                }
            }
        }
        .environment(notes)
        .tint(libraryTint)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing
        } action: { windowWidth = $0 }
        .onChange(of: notes.items.count) {
            // A deleted page (or a sub-page deleted with its parent) leaves the path, including the right column where
            // Back can't reach it.
            path.removeAll { route in route.pageID.map { notes.items[$0]?.note == nil } ?? false }
        }
        .alert(notes.alert?.title ?? "", isPresented: Binding(get: { notes.alert != nil }, set: { if !$0 { notes.alert = nil } }),
               presenting: notes.alert) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0.message) }
        .sheet(item: sheet) { sheet in
            Group {
                switch sheet {
                case .importing: NavigationStack { NotesSetupView(close: { showsImport = false }) }
                case .recoveryKey(let phrase): NewRecoveryKeySheet(phrase: phrase)
                case .receipt(let receipt): NotesReceiptSheet(receipt: receipt)
                }
            }
            .environment(notes)
            .tint(libraryTint)
        }
    }
}

/// The root screen: search, pinned notes, the binder of topics, and recent notes.
struct NotesBinderView: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.openPage) private var openPage
    @Binding var path: [Route]
    @Binding var showsImport: Bool

    @State private var query = ""
    @State private var collapsedGroups = Set<UUID>()
    @State private var editingTopic: TopicEditorView.Target?
    @State private var deletingTopic: UUID?
    @State private var deletingNote: UUID?
    @State private var showsReceipt: MigrationReceipt?
    @State private var choosesExportFolder = false
    @State private var isExporting = false

    private static let recentLimit = 40

    private struct Entry: Identifiable {
        let node: TopicNode
        let depth: Int
        let isGroup: Bool
        let isExpanded: Bool
        var id: UUID { node.id }
    }

    private var entries: [Entry] {
        var result = [Entry]()
        func walk(_ nodes: [TopicNode], depth: Int) {
            for node in nodes {
                let children = node.children ?? []
                let expanded = !collapsedGroups.contains(node.id)
                result.append(Entry(node: node, depth: depth, isGroup: !children.isEmpty, isExpanded: expanded))
                if expanded { walk(children, depth: depth + 1) }
            }
        }
        walk(model.topicTree(), depth: 0)
        return result
    }

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespaces).isEmpty { binder } else { results }
            Color.clear
                .frame(height: 80)
                .plainNotesRow(EdgeInsets())
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(BinderPalette.listCanvas.ignoresSafeArea())
        .environment(\.defaultMinListRowHeight, 40)
        .overlay(alignment: .bottomTrailing) {
            FloatingCreateStack(onNewNote: {
                guard let id = model.createNote(inTopic: nil) else { return }
                Haptics.tap()
                openPage(id)
            })
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search notes, or try is:pinned")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle("Notes")
        .notesSubtitle(NoteListView.count(model.noteCount(.all)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("New Topic…", systemImage: "plus") { editingTopic = .new(parent: nil) }
                    Section {
                        Button("Export Archive…", systemImage: "square.and.arrow.up") { choosesExportFolder = true }
                        if model.canImportArchive {
                            Button("Move from DARKO Notes…", systemImage: "square.and.arrow.down") { showsImport = true }
                        }
                        if let receipt = model.migrationReceipt {
                            Button("Migration Receipt", systemImage: "checkmark.seal") { showsReceipt = receipt }
                        }
                    }
                    if let id = model.recoveryKeyID { Section("Recovery Key \(id)") {} }
                } label: {
                    if isExporting { ProgressView() } else { Image(systemName: "ellipsis") }
                }
                .accessibilityLabel("Notes Options")
            }
        }
        .sheet(item: $editingTopic) { TopicEditorView(target: $0) }
        .sheet(isPresented: Binding(get: { showsReceipt != nil }, set: { if !$0 { showsReceipt = nil } })) {
            if let showsReceipt { NotesReceiptSheet(receipt: showsReceipt) }
        }
        .fileImporter(isPresented: $choosesExportFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let folder) = result { export(to: folder) }
        }
        .confirmationDialog(
            "Delete this topic?",
            isPresented: Binding(get: { deletingTopic != nil }, set: { if !$0 { deletingTopic = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Topic", role: .destructive) { if let deletingTopic { model.deleteTopic(deletingTopic) } }
        } message: {
            Text("Its notes aren’t deleted; they just leave this topic. Subtopics move up a level.")
        }
        .modifier(DeleteNoteDialog(deleting: $deletingNote))
    }

    private func export(to folder: URL) {
        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                let name = try await model.exportArchive(to: folder)
                model.alert = AlertMessage(title: "Archive Saved", message: "“\(name)” holds every note, version and attachment. Your 24-word Recovery Key opens it.")
            } catch {
                model.alert = AlertMessage(title: "Couldn’t Export", message: model.message(for: error))
            }
        }
    }

    // MARK: Search

    @ViewBuilder
    private var results: some View {
        let found = model.search(query)
        let words = model.parseSearch(query).words
        heading(found.isEmpty ? "No Results" : found.count == 1 ? "1 Result" : "\(found.count) Results")
        ForEach(found) { NoteLink(item: $0, showContext: true, highlight: words, deleting: $deletingNote) }
        if found.isEmpty { SearchTips(query: $query) }
    }

    // MARK: Binder

    @ViewBuilder
    private var binder: some View {
        let pinned = model.pinnedNotes
        if !pinned.isEmpty {
            heading("Pinned")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(pinned) { item in
                        Button { openPage(item.id) } label: { PinnedPageCard(item: item) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Unpin", systemImage: "pin.slash") {
                                    model.togglePinned(item.id)
                                    Haptics.tap()
                                }
                                Button("Delete", systemImage: "trash", role: .destructive) { deletingNote = item.id }
                            }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
            .plainNotesRow(EdgeInsets(top: 2, leading: 0, bottom: 10, trailing: 0))
        }

        ForEach(entries) { sectionRow($0) }
        libraryRow("All Notes", color: libraryTint, count: model.noteCount(.all), route: .notes(.all))
        let unfiled = model.noteCount(.unfiled)
        if unfiled > 0, !model.topics.isEmpty {
            libraryRow("Unfiled", color: BinderPalette.quickNoteTab, count: unfiled, route: .notes(.unfiled))
        }
        let deleted = model.recentlyDeleted.count
        if deleted > 0 {
            libraryRow("Recently Deleted", color: .secondary.opacity(0.6), count: deleted, route: .recentlyDeleted)
        }

        let recent = model.recentNotes(limit: Self.recentLimit, excludingPinned: true)
        if recent.isEmpty, pinned.isEmpty {
            ContentUnavailableView("No Notes Yet", systemImage: "note.text", description: Text("Tap + to write your first note."))
                .plainNotesRow(EdgeInsets(top: 40, leading: 16, bottom: 0, trailing: 16))
        } else if !recent.isEmpty {
            heading("Recent")
            ForEach(recent) { NoteLink(item: $0, showContext: true, deleting: $deletingNote) }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .plainNotesRow(EdgeInsets(top: 10, leading: 16, bottom: 4, trailing: 16))
    }

    private func libraryRow(_ title: String, color: Color, count: Int, route: Route) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 16) {
                SectionTabGlyph(color: color, style: .flushLeft)
                rowTitle(title, count: count)
            }
        }
        .navigationLinkIndicatorVisibility(.hidden)
        .plainNotesRow(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 16))
    }

    @ViewBuilder
    private func rowTitle(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 17))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if count > 0 {
                Text("\(count)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }

    private func sectionRow(_ entry: Entry) -> some View {
        let node = entry.node
        return HStack(spacing: 0) {
            if entry.isGroup {
                Button {
                    withAnimation(.snappy(duration: 0.22)) { collapsedGroups.formSymmetricDifference([node.id]) }
                    Haptics.selection()
                } label: {
                    HStack(spacing: 6) {
                        SectionGroupTabGlyph()
                        Image(systemName: entry.isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                    }
                    .padding(.trailing, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entry.isExpanded ? "Collapse \(node.name)" : "Expand \(node.name)")
            }
            NavigationLink(value: Route.notes(.topic(node.id))) {
                HStack(spacing: 16) {
                    if !entry.isGroup {
                        SectionTabGlyph(color: TopicStyle.color(node.color), style: entry.depth == 0 ? .flushLeft : .nested)
                    }
                    rowTitle(node.name, count: node.count)
                }
            }
            .navigationLinkIndicatorVisibility(.hidden)
        }
        .plainNotesRow(EdgeInsets(top: 2, leading: CGFloat(entry.depth) * 20, bottom: 2, trailing: 16))
        .contextMenu {
            Button("Edit Topic…", systemImage: "pencil") { editingTopic = .edit(node.id) }
            Button("New Subtopic…", systemImage: "plus") { editingTopic = .new(parent: node.id) }
            Button("Delete Topic…", systemImage: "trash", role: .destructive) { deletingTopic = node.id }
        }
    }
}

private extension View {
    func plainNotesRow(_ insets: EdgeInsets) -> some View {
        listRowInsets(insets)
            .listRowSeparator(.hidden)
            .listRowBackground(BinderPalette.listCanvas)
    }
}

private struct PinnedPageCard: View {
    @Environment(NotesStore.self) private var model
    let item: Item

    var body: some View {
        let note = item.note!
        let accent = model.primaryTopicColor(for: item) ?? libraryTint
        let preview = NotePreview.text(note, limit: 90)
        HStack(spacing: 0) {
            Rectangle()
                .fill(accent)
                .frame(width: 4)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(note.title.isEmpty ? "New Note" : note.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if !preview.isEmpty {
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    if let firstTopicID = model.effectiveTopicIDs(item).first,
                       let name = model.items[firstTopicID]?.topic?.name {
                        Text(name)
                            .font(.caption2)
                            .foregroundStyle(accent)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(Date(timeIntervalSince1970: Double(note.modifiedMs) / 1000).compactRelative)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
        }
        .frame(width: 176, height: 96, alignment: .topLeading)
        .background(BinderPalette.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(BinderPalette.cardBorder, lineWidth: 0.75)
        )
    }
}
