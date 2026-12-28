import SwiftUI
import VaultCore

/// Before there are any notes: move in from DARKO Notes, or start empty.
struct NotesSetupView: View {
    @Environment(NotesStore.self) private var notes
    /// Closes the sheet, when shown over an empty vault instead of in its place.
    var close: (() -> Void)?

    @State private var choosesArchive = false
    @State private var archive: URL?
    /// Asked for only when the archive's key isn't in iCloud Keychain.
    @State private var asksForWords = false
    @State private var words = ""
    @State private var problem: String?

    private var isRestoring: Bool { notes.phase == .restoring }

    var body: some View {
        Form {
            Section {
                Button(archive == nil ? "Choose Archive…" : "Choose Another Archive…", systemImage: "square.and.arrow.down") {
                    choosesArchive = true
                }
                if let archive { LabeledContent("Archive", value: archive.lastPathComponent) }
                if asksForWords, let archive {
                    RecoveryPhraseField(text: $words)
                    Button("Move Notes") { restore(archive, words: words) }
                        .disabled(words.isEmpty)
                    Button("Look in iCloud Keychain Again") { restore(archive, words: nil) }
                }
            } header: {
                Text("Move from DARKO Notes")
            } footer: {
                Text(problem ?? "In DARKO Notes, export an encrypted archive. Check it in Afterword on your Mac first (Settings › Notes): then it opens here without the 24 words. Your notes move with every version, deleted note and attachment. DARKO Notes and the archive aren’t changed.")
                    .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            }
            if close == nil {
                Section {
                    Button("Start Empty", systemImage: "note.text.badge.plus") { notes.startEmpty() }
                } footer: {
                    Text("You can still move in from DARKO Notes until you write your first note.")
                }
            }
        }
        .disabled(isRestoring)
        .overlay { if isRestoring { ProgressOverlay(message: "Moving and checking your notes.\nKeep Afterword open.") } }
        .navigationTitle(close == nil ? "Notes" : "Move Notes")
        .toolbar {
            if let close {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close).disabled(isRestoring) }
            }
        }
        .interactiveDismissDisabled(isRestoring)
        .fileImporter(isPresented: $choosesArchive, allowedContentTypes: [.darkoArchive, .data]) { result in
            switch result {
            case .success(let url):
                archive = url
                asksForWords = false
                restore(url, words: nil)
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }

    private func restore(_ url: URL, words text: String?) {
        problem = nil
        Task {
            do {
                try await notes.restore(archive: url, phrase: try text.map { try RecoveryPhrase(parsing: $0) })
                words = ""
                close?()
            } catch {
                if case NotesMigration.Problem.needsRecoveryKey = error { asksForWords = true }
                problem = notes.message(for: error)
            }
        }
    }
}

/// The vault is here but its key isn't: it may still be on its way from iCloud Keychain, or the 24 words open it.
struct NotesRecoveryView: View {
    @Environment(NotesStore.self) private var notes
    @State private var words = ""
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                Button("Try Again", systemImage: "arrow.clockwise") { notes.open() }
            } header: {
                Text("Your notes are here, but their key isn’t")
            } footer: {
                Text("After setting up an iPhone, iCloud Keychain can take a few minutes to bring it.")
            }
            Section {
                RecoveryPhraseField(text: $words)
                Button("Open Notes") {
                    do {
                        try notes.open(with: RecoveryPhrase(parsing: words))
                        words = ""
                    } catch { problem = notes.message(for: error) }
                }
                .disabled(words.isEmpty)
            } header: {
                Text("Recovery Key")
            } footer: {
                if let problem { Text(problem).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("Notes")
    }
}

/// The 24 words of a vault just started here. They're shown once.
struct NewRecoveryKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    let phrase: RecoveryPhrase

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Save these 24 words, in a password manager for example. Notes open by themselves with iCloud Keychain; the words are for when that’s lost, and for opening an exported archive. They’re shown only now.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    RecoveryWordsGrid(words: phrase.words)
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = phrase.phrase }
                        .buttonStyle(.bordered)
                }
                .padding(20)
            }
            .navigationTitle("Recovery Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("I’ve Saved Them") { dismiss() } }
            }
        }
        .interactiveDismissDisabled()
    }
}

/// What a restore checked, to compare with the receipt on the Mac.
struct NotesReceiptSheet: View {
    @Environment(\.dismiss) private var dismiss
    let receipt: MigrationReceipt

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Receipt") { Text(receipt.code).monospaced().textSelection(.enabled) }
                } footer: {
                    Text("Every item, version and attachment in the archive was found again in these notes and decrypted. The Mac shows the same receipt for the same archive.")
                }
                Section {
                    ForEach(receipt.rows, id: \.label) { LabeledContent($0.label, value: $0.value) }
                }
                Section {
                    LabeledContent("Archive SHA-256") {
                        Text(receipt.archiveSHA256).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                } footer: {
                    Text("Keep DARKO Notes and the archive for two weeks. Until then nothing that came with your notes is thinned out here, old versions and deleted notes included.")
                }
            }
            .navigationTitle("Your Notes Moved")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
