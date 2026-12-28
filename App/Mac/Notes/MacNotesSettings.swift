#if os(macOS)
import SwiftUI
import VaultCore

/// Checks a DARKO Notes archive on the Mac (DEC-113). The 24-word Recovery Key is typed here once: its key then
/// reaches the iPhone through iCloud Keychain, which restores the same archive without it (`NotesMigration`).
struct MacNotesSettings: View {
    let store: AfterwordStore

    @State private var choosesArchive = false
    @State private var archive: URL?
    @State private var words = ""
    @State private var isChecking = false
    @State private var receipt: MigrationReceipt?
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("Archive") {
                    HStack {
                        Text(archive?.lastPathComponent ?? "None").foregroundStyle(.secondary)
                        Button("Choose…") { choosesArchive = true }
                    }
                }
                TextField("Recovery Key", text: $words, prompt: Text("24 words"), axis: .vertical)
                    .lineLimit(3...6)
                    .autocorrectionDisabled()
                    .monospaced()
                HStack {
                    if isChecking {
                        ProgressView().controlSize(.small)
                        Text("Reading every note, version and attachment…").foregroundStyle(.secondary)
                    } else if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    Spacer()
                    Button("Check Archive") { check() }
                        .disabled(archive == nil || words.isEmpty)
                }
            } header: {
                Text("Move from DARKO Notes")
            } footer: {
                Text("In DARKO Notes on your iPhone, export an encrypted archive to iCloud Drive or AirDrop it here. Afterword checks all of it and puts its key in your iCloud Keychain. The archive isn’t changed.")
                    .caption()
            }
            .disabled(isChecking)

            if let receipt {
                Section {
                    LabeledContent("Receipt") { Text(receipt.code).monospaced().textSelection(.enabled) }
                    ForEach(receipt.rows, id: \.label) { LabeledContent($0.label, value: $0.value) }
                    LabeledContent("Archive SHA-256") {
                        Text(receipt.archiveSHA256).font(.caption.monospaced()).textSelection(.enabled)
                    }
                } header: {
                    Label("The archive is complete", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                } footer: {
                    Text("Now open Notes in Afterword on your iPhone and choose the same archive. It won’t ask for the 24 words, and ends with this same receipt.")
                        .caption()
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosesArchive, allowedContentTypes: [.darkoArchive, .data]) { result in
            switch result {
            case .success(let url):
                archive = url
                receipt = nil
                problem = nil
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }

    private func check() {
        guard let archive else { return }
        isChecking = true
        receipt = nil
        problem = nil
        Task {
            defer { isChecking = false }
            do {
                receipt = try await NotesMigration.verify(archive: archive, phrase: RecoveryPhrase(parsing: words),
                                                          keys: NotesKeyStore(synchronizes: !AfterwordStore.isDemoMode),
                                                          folder: NotesFolder(appRoot: store.rootURL))
                words = ""
            } catch {
                problem = NotesMigration.message(for: error)
            }
        }
    }
}
#endif
