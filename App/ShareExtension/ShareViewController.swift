import AfterwordCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The share sheet: audio and video become recordings, and anything becomes a note, in the library or in the Private
/// section. It only leaves them in the App Group's inbox (`ShareInbox`), and Afterword takes them in when it is next open.
/// What is for Private is sealed here with a key that can't open anything; this extension never has the other one.
///
/// No `@objc(...)` rename: `NSExtensionPrincipalClass` is `$(PRODUCT_MODULE_NAME).ShareViewController`,
/// which only resolves while the class keeps its module-qualified Objective-C name.
final class ShareViewController: UIViewController {
    private lazy var model = ShareModel(items: (extensionContext?.inputItems as? [NSExtensionItem]) ?? []) { [weak self] in
        self?.extensionContext?.completeRequest(returningItems: nil)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let hosting = UIHostingController(rootView: ShareSheet(model: model))
        addChild(hosting)
        hosting.view.frame = view.bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)
    }
}

/// What another app handed over, and what is to become of it.
@MainActor @Observable
private final class ShareModel {
    struct Attachment: Identifiable {
        let id = UUID()
        let provider: NSItemProvider
        let type: UTType
        var isMedia: Bool { ShareModel.mediaTypes.contains { type.conforms(to: $0) } }
        /// As far as it is known before the file is there.
        var name: String

        init(provider: NSItemProvider, type: UTType) {
            (self.provider, self.type) = (provider, type)
            name = provider.suggestedName ?? type.localizedDescription ?? "File"
        }
    }

    enum Phase: Equatable {
        case composing, saving, saved
        case failed(String)
    }

    var kind: SharedItem.Kind
    var isPrivate = false
    /// What the note says.
    var text = ""
    /// Words and links are still coming from the other app. Until they are here a note can't be typed in or saved.
    private(set) var isReading = true
    private(set) var phase = Phase.composing
    private(set) var files: [Attachment]
    /// Nil until the Private section was opened on this iPhone.
    let privateKey: PrivateInboxKey?

    @ObservationIgnored private let items: [NSExtensionItem]
    @ObservationIgnored private let inbox = ShareInbox.shared
    @ObservationIgnored private let close: () -> Void
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// Every file being loaded. Cancelling it also cancels the ones added later.
    @ObservationIgnored private let loading = Progress(totalUnitCount: 1)

    nonisolated static let mediaTypes: [UTType] = [.audio, .movie, .audiovisualContent]

    init(items: [NSExtensionItem], close: @escaping () -> Void) {
        (self.items, self.close) = (items, close)
        let files = items.flatMap { $0.attachments ?? [] }.compactMap { provider in Self.fileType(of: provider).map { Attachment(provider: provider, type: $0) } }
        self.files = files
        kind = !files.isEmpty && files.allSatisfy(\.isMedia) ? .recording : .note
        privateKey = inbox?.privateKey
    }

    var hasMedia: Bool { files.contains(where: \.isMedia) }
    /// The files that are saved: a recording is made of audio and video only.
    var chosenFiles: [Attachment] { kind == .recording ? files.filter(\.isMedia) : files }
    var canSave: Bool {
        guard phase == .composing, kind == .recording || !isReading else { return false }
        return !chosenFiles.isEmpty || (kind == .note && !NoteText.isEffectivelyEmpty(text))
    }
    var isTypingForPrivate: Bool { isPrivate && kind == .note && phase == .composing }

    // MARK: - What was shared

    func read() async {
        // The Files app says what a file is called in its URL only.
        for index in files.indices where files[index].provider.suggestedName == nil {
            guard files[index].provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                  let url = await Self.words(of: files[index].provider).flatMap(URL.init(string:)), url.isFileURL else { continue }
            files[index].name = url.lastPathComponent
        }
        text = await sharedText()
        isReading = false
    }

    /// The words and links among it, as a note would say them.
    private func sharedText() async -> String {
        var parts: [String] = []
        func add(_ part: String?) {
            guard let part = part?.trimmingCharacters(in: .whitespacesAndNewlines), !part.isEmpty,
                  // A page's link is often in the words that come with it too.
                  !parts.contains(where: { $0 == part || $0.components(separatedBy: .whitespacesAndNewlines).contains(part) }) else { return }
            parts.append(part)
        }
        for item in items {
            add(item.attributedTitle?.string)
            add(item.attributedContentText?.string)
            for provider in item.attachments ?? [] where Self.fileType(of: provider) == nil {
                add(await Self.words(of: provider))
            }
        }
        if parts.isEmpty, let file = files.first { add((file.name as NSString).deletingPathExtension) }
        return parts.joined(separator: "\n")
    }

    /// The type to load a file as. Nil for words and links, which go into the note's text. Sound and video go before a picture
    /// of them, and both before a caption. Types are listed by fidelity, so a concrete one (`com.apple.quicktime-movie`) wins
    /// over `public.movie`, which has no filename extension.
    private static func fileType(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        let isFile = types.contains { $0.conforms(to: .fileURL) }
        let data = types.filter { $0.conforms(to: .data) && !$0.conforms(to: .url) }
        func best(of types: [UTType]) -> UTType? { types.first { $0.preferredFilenameExtension != nil } ?? types.first }
        if let media = best(of: data.filter { type in mediaTypes.contains { type.conforms(to: $0) } })
            ?? best(of: data.filter { $0.conforms(to: .image) }) { return media }
        if !isFile, types.contains(where: { $0.conforms(to: .url) || $0.conforms(to: .text) }) { return nil }
        return best(of: data) ?? (isFile ? .data : nil)
    }

    private static func words(of provider: NSItemProvider) async -> String? {
        if provider.canLoadObject(ofClass: URL.self) {
            return await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url?.absoluteString) }
            }
        }
        guard provider.canLoadObject(ofClass: String.self) else { return nil }
        return await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: String.self) { text, _ in continuation.resume(returning: text) }
        }
    }

    // MARK: - Saving

    func save() {
        guard canSave else { return }
        phase = .saving
        saving = Task {
            phase = await write()
            guard phase == .saved else { return }
            try? await Task.sleep(for: .seconds(1.4))
            close()
        }
    }

    func cancel() {
        loading.cancel()
        // What was being added goes first.
        Task {
            await saving?.value
            close()
        }
    }

    private func write() async -> Phase {
        guard let inbox else { return .failed("Open Afterword once, then try again.") }
        let key = isPrivate ? privateKey : nil
        guard !isPrivate || key != nil else { return .failed("Open Private in Afterword once, then try again.") }
        let files = chosenFiles
        loading.totalUnitCount = Int64(max(1, files.count))
        var (savedCount, failure): (Int, String?) = (0, nil)

        /// Nil when it couldn't be read, or when Cancel was tapped.
        func add(_ file: Attachment, to id: UUID) async -> SharedItem.File? {
            guard !loading.isCancelled else { return nil }
            do {
                return try await Self.copy(file, to: inbox, item: id, sealedWith: key, loading: loading)
            } catch {
                failure = failure ?? "“\(file.name)” couldn’t be read. \(error.localizedDescription)"
                return nil
            }
        }
        func commit(_ item: SharedItem) {
            do {
                if loading.isCancelled { throw CancellationError() }
                try inbox.add(item, sealedWith: key)
                savedCount += 1
            } catch {
                inbox.remove(item.id)
                failure = failure ?? error.localizedDescription
            }
        }

        if kind == .recording {
            var items: [SharedItem] = []
            for file in files {
                let id = UUID()
                guard let copy = await add(file, to: id) else { inbox.remove(id); continue }
                let name = file.provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                items.append(SharedItem(id: id, kind: .recording, title: name.isEmpty ? (copy.name as NSString).deletingPathExtension : name, files: [copy]))
            }
            // Only now, so Cancel leaves none of them behind.
            items.forEach(commit)
        } else {
            let id = UUID()
            var copies: [SharedItem.File] = []
            for file in files { if let copy = await add(file, to: id) { copies.append(copy) } }
            if copies.isEmpty, NoteText.isEffectivelyEmpty(text) {
                inbox.remove(id)
            } else {
                commit(SharedItem(id: id, kind: .note, text: text, files: copies))
            }
        }
        guard let failure else { return .saved }
        return .failed(savedCount == 0 ? failure : "Everything else was saved. \(failure)")
    }

    /// iOS deletes the file as soon as the callback returns, so it is copied, or sealed, in there.
    private static func copy(
        _ file: Attachment, to inbox: ShareInbox, item id: UUID, sealedWith key: PrivateInboxKey?, loading: Progress
    ) async throws -> SharedItem.File {
        try await withCheckedThrowingContinuation { continuation in
            let type = file.type
            let progress = file.provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                continuation.resume(with: Result {
                    if loading.isCancelled { throw CancellationError() }
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    var name = url.lastPathComponent
                    // A video has to stay one by name too: its sound is taken out of it, not read as if it were all of it.
                    if url.pathExtension.isEmpty {
                        let isVideo = type.conforms(to: .audiovisualContent) && !type.conforms(to: .audio)
                        name += (type.preferredFilenameExtension ?? (isVideo ? "mov" : type.conforms(to: .audio) ? "m4a" : nil)).map { ".\($0)" } ?? ""
                    }
                    let copy = SharedItem.File(name: name, contentType: type.identifier)
                    try inbox.addFile(url, copy, of: id, sealedWith: key)
                    return copy
                })
            }
            loading.addChild(progress, withPendingUnitCount: 1)
        }
    }
}

private struct ShareSheet: View {
    @Bindable var model: ShareModel
    @FocusState private var isTyping: Bool

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .composing: form
                case .saving: ProgressView(model.isPrivate ? "Sealing…" : "Saving…").frame(maxWidth: .infinity, maxHeight: .infinity)
                case .saved:
                    ContentUnavailableView(
                        model.isPrivate ? "Saved for Private" : "Saved", systemImage: model.isPrivate ? "lock.fill" : "checkmark.circle.fill",
                        description: Text(model.isPrivate ? "It’s there the next time you unlock Private." : "It’s there the next time you open Afterword.")
                    )
                case .failed(let reason):
                    ContentUnavailableView("Couldn’t Save Everything", systemImage: "exclamationmark.triangle", description: Text(reason))
                }
            }
            .navigationTitle("Afterword")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .failed = model.phase { Button("Close", action: model.cancel) } else if model.phase != .saved { Button("Cancel", action: model.cancel) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.phase == .composing { Button("Save", action: model.save).disabled(!model.canSave) }
                }
            }
        }
        .task { await model.read() }
        // What is typed or dictated for Private stays on this iPhone, as in the section itself (`PrivateSection.tellKeyboard`).
        .task(id: model.isTypingForPrivate) {
            guard model.isTypingForPrivate, let bridge = KeyboardBridge.shared() else { return }
            let start = Date()
            repeat { bridge.setPrivateShare(from: start, until: .now + 30) } while (try? await Task.sleep(for: .seconds(10))) != nil
            bridge.setPrivateShare(from: start, until: nil)
        }
    }

    private var form: some View {
        Form {
            if model.hasMedia {
                Picker("Save As", selection: $model.kind) {
                    Text("Recording").tag(SharedItem.Kind.recording)
                    Text("Note").tag(SharedItem.Kind.note)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            if model.kind == .note {
                Section("Note") {
                    if model.isReading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        TextField("Text", text: $model.text, axis: .vertical)
                            .lineLimit(3...12)
                            .focused($isTyping)
                            .accessibilityIdentifier("share-text")
                    }
                }
            }
            if !model.chosenFiles.isEmpty {
                Section(model.kind == .recording ? "To Transcribe" : "Attachments") {
                    ForEach(model.chosenFiles) { file in
                        Label(file.name, systemImage: Self.symbol(for: file.type)).lineLimit(1)
                    }
                }
            }
            Section {
                Toggle(isOn: $model.isPrivate) { Label("Private", systemImage: "lock") }
                    .disabled(model.privateKey == nil)
                    .accessibilityIdentifier("share-private")
            } footer: {
                Text(
                    model.privateKey == nil ? "Open Private in Afterword once to share into it."
                        : "It’s sealed right away, and opens only in Private."
                )
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private static func symbol(for type: UTType) -> String {
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .audiovisualContent) { return "video" }
        return "doc"
    }
}
