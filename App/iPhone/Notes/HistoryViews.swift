// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI
import VaultCore

// MARK: - Version history

/// A note's saved versions, newest first. Opening a version shows it read-only
/// with Restore and Save as Copy.
struct VersionHistoryView: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let noteID: UUID
    /// Opens the copy made from an older version.
    let onOpenCopy: (UUID) -> Void

    @State private var versions: [NotesStore.NoteVersion] = []
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            List {
                if loaded && versions.isEmpty {
                    ContentUnavailableView("No Saved Versions", systemImage: "clock",
                                           description: Text("Versions are saved when you leave a note or Afterword, or stop typing for a few minutes."))
                }
                ForEach(versions) { version in
                    NavigationLink {
                        VersionPreviewView(version: version, noteID: noteID) {
                            dismiss()
                        } onCopy: { copy in
                            dismiss()
                            onOpenCopy(copy)
                        }
                    } label: {
                        VersionRow(version: version)
                    }
                    .denseRow()
                }
                if !versions.isEmpty {
                    Text("Every version from the last 7 days is kept, then one a day, up to 100. Restoring adds a new version; nothing is deleted.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .denseRow()
                        .listRowSeparator(.hidden)
                }
            }
            .denseList()
            .navigationTitle("Version History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            versions = model.versions(of: noteID)
            loaded = true
        }
    }
}

struct VersionRow: View {
    let version: NotesStore.NoteVersion

    var body: some View {
        let note = version.note
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.date(version.savedMs))
                    .font(.callout.weight(.medium).monospacedDigit())
                if version.isCurrent {
                    Text("Current")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(libraryTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(libraryTint.opacity(0.13)))
                }
                Spacer(minLength: 6)
                Text(Self.words(note.text))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(note.title.isEmpty ? "Empty" : note.title)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    static func date(_ ms: UInt64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened)
    }

    static func words(_ text: String) -> String {
        let count = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        return "\(count) word\(count == 1 ? "" : "s")"
    }
}

/// One version, read-only.
struct VersionPreviewView: View {
    @Environment(NotesStore.self) private var model
    let version: NotesStore.NoteVersion
    let noteID: UUID
    let onRestored: () -> Void
    let onCopy: (UUID) -> Void

    @State private var confirmingRestore = false

    var body: some View {
        ReadOnlyNote(note: version.note)
            .navigationTitle(VersionRow.date(version.savedMs))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Button("Save as Copy") {
                        if let copy = model.saveCopy(of: version, from: noteID) {
                            Haptics.success()
                            onCopy(copy)
                        }
                    }
                }
                ToolbarItem(placement: .bottomBar) { Spacer() }
                ToolbarItem(placement: .bottomBar) {
                    Button("Restore This Version") { confirmingRestore = true }
                        .disabled(version.isCurrent)
                }
            }
            .confirmationDialog("Restore this version?", isPresented: $confirmingRestore, titleVisibility: .visible) {
                Button("Restore") {
                    model.restoreVersion(version, of: noteID)
                    Haptics.success()
                    onRestored()
                }
            } message: {
                Text("Its text, topics and fields replace the current ones. The current text stays in Version History.")
            }
    }
}

/// A note's text, topics and fields, not editable.
struct ReadOnlyNote: View {
    @Environment(NotesStore.self) private var model
    let note: NoteContent

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                let topics = note.topicIDs.compactMap { id in model.items[id]?.topic.map { (id, $0) } }
                if !topics.isEmpty || !note.properties.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(topics, id: \.0) { _, topic in
                            Chip(text: topic.name, systemImage: TopicStyle.icon(topic.icon), tint: TopicStyle.color(topic.color))
                        }
                        ForEach(note.properties) { PropertyChip(value: $0) }
                    }
                }
                Text(note.text.isEmpty ? " " : note.text)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
        .accessibilityIdentifier("read-only-note")
    }
}

// MARK: - Recently Deleted

/// Notes deleted in the last 30 days, with the sub-notes deleted with them.
struct RecentlyDeletedView: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var erasing: UUID?
    @State private var confirmingEraseAll = false
    @State private var previewing: DeletedItem?
    /// What was chosen in the preview, done once its sheet has closed (a
    /// confirmation can't be presented while a sheet is still dismissing).
    @State private var afterPreview: (id: UUID, erase: Bool)?

    var body: some View {
        let rows = model.recentlyDeleted
        List {
            if rows.isEmpty {
                ContentUnavailableView("No Deleted Notes", systemImage: "trash",
                                       description: Text("Deleted notes stay here for \(NotesStore.recentlyDeletedDays) days."))
            } else {
                Text("Notes are erased for good \(NotesStore.recentlyDeletedDays) days after you delete them.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .denseRow()
                    .listRowSeparator(.hidden)
            }
            ForEach(rows, id: \.entry.id) { row in
                Button { previewing = row.entry } label: {
                    DeletedNoteRow(entry: row.entry, subNotes: row.subNotes.count)
                }
                .foregroundStyle(.primary)
                .denseRow()
                .swipeActions(edge: .leading) {
                    Button("Restore", systemImage: "arrow.uturn.backward") { restore(row.entry.id) }
                        .tint(libraryTint)
                }
                .swipeActions(edge: .trailing) {
                    // Not .destructive: that would animate the row away before
                    // the confirmation.
                    Button("Erase", systemImage: "trash.slash") { erasing = row.entry.id }
                        .tint(.red)
                }
                .contextMenu {
                    Button("Restore", systemImage: "arrow.uturn.backward") { restore(row.entry.id) }
                    Button("Erase Now", systemImage: "trash.slash", role: .destructive) { erasing = row.entry.id }
                }
            }
        }
        .denseList()
        .navigationTitle("Recently Deleted")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !rows.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Erase All", role: .destructive) { confirmingEraseAll = true }
                }
            }
        }
        .sheet(item: $previewing, onDismiss: {
            guard let action = afterPreview else { return }
            afterPreview = nil
            if action.erase { erasing = action.id } else { restore(action.id) }
        }) { entry in
            DeletedNotePreview(entry: entry) {
                afterPreview = (entry.id, false)
            } onErase: {
                afterPreview = (entry.id, true)
            }
        }
        .confirmationDialog(
            eraseTitle,
            isPresented: Binding(get: { erasing != nil }, set: { if !$0 { erasing = nil } }),
            titleVisibility: .visible
        ) {
            Button("Erase", role: .destructive) {
                if let erasing { model.eraseDeleted(erasing) }
                Haptics.warning()
            }
        } message: {
            Text("This can't be undone.")
        }
        .confirmationDialog("Erase all deleted notes?", isPresented: $confirmingEraseAll, titleVisibility: .visible) {
            Button("Erase", role: .destructive) {
                model.eraseAllDeleted()
                Haptics.warning()
            }
        } message: {
            Text("This can't be undone.")
        }
        .onChange(of: rows.isEmpty) { _, empty in
            if empty { dismiss() }
        }
    }

    private var eraseTitle: String {
        guard let erasing, let row = model.recentlyDeleted.first(where: { $0.entry.id == erasing }) else { return "Erase this note?" }
        let count = row.subNotes.count
        return count > 0 ? "Erase this note and its \(count) sub-note\(count == 1 ? "" : "s")?" : "Erase this note?"
    }

    private func restore(_ id: UUID) {
        model.restoreDeleted(id)
        Haptics.success()
    }
}

struct DeletedNoteRow: View {
    @Environment(NotesStore.self) private var model
    let entry: DeletedItem
    let subNotes: Int

    var body: some View {
        let note = entry.item.note
        let title = (note?.title).flatMap { $0.isEmpty ? nil : $0 } ?? "New Note"
        let deleted = Date(timeIntervalSince1970: Double(entry.deletedAt.milliseconds) / 1000)
        let days = model.daysUntilErased(entry)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if subNotes > 0 {
                    Text("\(Image(systemName: "list.bullet.indent")) \(subNotes)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 6)
                Text(deleted.compactRelative)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(days <= 1 ? "Erased within a day" : "Erased in \(days) days")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A deleted note, read-only, with Restore and Erase.
struct DeletedNotePreview: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    let entry: DeletedItem
    let onRestore: () -> Void
    let onErase: () -> Void

    var body: some View {
        NavigationStack {
            ReadOnlyNote(note: entry.item.note ?? NoteContent(text: "", createdMs: 0, modifiedMs: 0))
                .navigationTitle("Deleted Note")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem(placement: .bottomBar) {
                        // Text, not icons: the bottom bar shows only the icon otherwise.
                        Button("Erase", role: .destructive) {
                            dismiss()
                            onErase()
                        }
                    }
                    ToolbarItem(placement: .bottomBar) { Spacer() }
                    ToolbarItem(placement: .bottomBar) {
                        Button("Restore") {
                            dismiss()
                            onRestore()
                        }
                        .bold()
                    }
                }
        }
    }
}
