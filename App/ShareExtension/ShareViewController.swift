import Combine
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct StagedShareManifest: Codable, Sendable {
    let id: UUID
    let filename: String
    let suggestedTitle: String?
    let stagedAt: Date
}

/// What the sheet says: saving, saved, or why not.
private struct ShareStatus {
    /// nil while saving.
    var symbol: String?
    var tint = Color.orange
    let title: String
    let details: [String]
    var button = "Close"

    static let saving = ShareStatus(
        title: "Saving to Afterword…",
        details: ["Copying audio or video so Afterword can transcribe it privately on your device."]
    )

    static func failed(_ message: String) -> ShareStatus {
        ShareStatus(symbol: "exclamationmark.triangle.fill", title: "Could Not Import", details: [message])
    }

    /// `failure` explains the first of the clips that couldn't be saved.
    static func saved(_ count: Int, failedCount: Int, failure: String?) -> ShareStatus {
        let title = failedCount > 0 ? "Saved \(count) of \(count + failedCount) Clips to Afterword"
            : count == 1 ? "Saved to Afterword" : "Saved \(count) Clips to Afterword"
        return ShareStatus(
            symbol: failedCount == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
            tint: failedCount == 0 ? .green : .orange,
            title: title,
            details: [
                failure.map { "\(failedCount) could not be saved: \($0)" },
                "Afterword imports it the next time you open the app. You can then transcribe, clean background noise, or identify speakers.",
            ].compactMap { $0 },
            button: "Done"
        )
    }
}

@MainActor
private final class ShareExtensionModel: ObservableObject {
    @Published var status = ShareStatus.saving
}

private struct ShareExtensionSheet: View {
    @ObservedObject var model: ShareExtensionModel
    let onDone: () -> Void

    var body: some View {
        let status = model.status
        NavigationStack {
            VStack(spacing: 18) {
                Spacer(minLength: 12)
                if let symbol = status.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 52))
                        .foregroundStyle(status.tint)
                } else {
                    ProgressView()
                        .controlSize(.large)
                }
                Text(status.title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                ForEach(status.details, id: \.self) { detail in
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                if status.symbol != nil {
                    Button(action: onDone) {
                        Text(status.button)
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.top, 8)
                    .padding(.horizontal, 24)
                }
                Spacer(minLength: 12)
            }
            .padding()
            .navigationTitle("Afterword")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onDone)
                }
            }
        }
    }
}

/// Lightweight iOS Share Extension that stages shared audio and video files (Voice Memos, WhatsApp,
/// Photos, Files, Screen Recordings) into the shared App Group inbox for `Afterword-iPhone`.
///
/// No `@objc(...)` rename: `NSExtensionPrincipalClass` is `$(PRODUCT_MODULE_NAME).ShareViewController`,
/// which only resolves while the class keeps its module-qualified Objective-C name.
final class ShareViewController: UIViewController {
    private let model = ShareExtensionModel()
    private var didStartStaging = false
    private var stagingTask: Task<Void, Never>?
    /// Every file being loaded. Cancelling it also cancels the ones added later.
    private let loading = Progress(totalUnitCount: 1)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let rootView = ShareExtensionSheet(
            model: model,
            onDone: { [weak self] in
                self?.finishExtension()
            }
        )
        let hosting = UIHostingController(rootView: rootView)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hosting.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStartStaging else { return }
        didStartStaging = true
        stagingTask = Task { [weak self] in
            await self?.stageIncomingAttachments()
        }
    }

    private func stageIncomingAttachments() async {
        guard let inboxDir = Self.sharedInboxDirectoryURL() else {
            model.status = .failed("Shared App Group container is unavailable. Open Afterword once and try again.")
            return
        }

        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            model.status = .failed("No audio or video attachment was shared.")
            return
        }

        loading.totalUnitCount = Int64(providers.count)
        var stagedCount = 0
        var failedCount = 0
        var firstError: String?

        for provider in providers {
            if Task.isCancelled || loading.isCancelled { return }
            guard let typeID = Self.preferredMediaTypeIdentifier(for: provider) else { continue }
            do {
                try await Self.copyAttachment(provider: provider, typeIdentifier: typeID, into: inboxDir, loading: loading)
                stagedCount += 1
            } catch {
                if Task.isCancelled || loading.isCancelled { return }
                failedCount += 1
                firstError = firstError ?? error.localizedDescription
            }
        }

        if stagedCount > 0 {
            model.status = .saved(stagedCount, failedCount: failedCount, failure: firstError)
        } else {
            model.status = .failed(firstError ?? "No supported audio or video file was found.")
        }
    }

    private static func sharedInboxDirectoryURL() -> URL? {
        let groupID: String
        if let configured = Bundle.main.object(forInfoDictionaryKey: "AfterwordAppGroup") as? String,
           !configured.isEmpty,
           !configured.contains("$(") {
            groupID = configured
        } else {
            groupID = "group.com.kmedved.afterword"
        }
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return nil
        }
        let inbox = container.appendingPathComponent("SharedInbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return inbox
    }

    /// Picks the most specific media type the provider offers. `registeredTypeIdentifiers` is ordered by
    /// fidelity, so a concrete type (e.g. `com.apple.quicktime-movie`) wins over abstract `public.movie`,
    /// whose missing filename extension would otherwise mislabel a video as `.m4a`.
    private static func preferredMediaTypeIdentifier(for provider: NSItemProvider) -> String? {
        let mediaRoots: [UTType] = [.audio, .movie, .audiovisualContent]
        let registered = provider.registeredTypeIdentifiers.compactMap { identifier -> UTType? in
            guard let type = UTType(identifier), mediaRoots.contains(where: { type.conforms(to: $0) }) else {
                return nil
            }
            return type
        }
        if let concrete = registered.first(where: { $0.preferredFilenameExtension != nil }) {
            return concrete.identifier
        }
        if let anyMedia = registered.first {
            return anyMedia.identifier
        }
        for abstract in [UTType.movie, .audiovisualContent, .audio]
        where provider.hasItemConformingToTypeIdentifier(abstract.identifier) {
            return abstract.identifier
        }
        return nil
    }

    /// Filename extension for an extensionless shared file. Videos must keep a video extension so the app
    /// extracts their audio track instead of treating the container as audio.
    private static func fallbackFilenameExtension(for typeIdentifier: String) -> String {
        guard let type = UTType(typeIdentifier) else { return "mov" }
        if let preferred = type.preferredFilenameExtension {
            return preferred
        }
        if type.conforms(to: .movie) || (type.conforms(to: .audiovisualContent) && !type.conforms(to: .audio)) {
            return "mov"
        }
        return type.conforms(to: .audio) ? "m4a" : "mov"
    }

    /// Synchronously copies the ephemeral file provided by iOS inside `loadFileRepresentation`
    /// BEFORE the callback returns, then writes `<UUID>.ready.json` atomically.
    private static func copyAttachment(
        provider: NSItemProvider,
        typeIdentifier: String,
        into inboxDir: URL,
        loading: Progress
    ) async throws {
        let suggestedName = provider.suggestedName
        let fallbackExt = fallbackFilenameExtension(for: typeIdentifier)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let progress = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { ephemeralURL, error in
                if loading.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let ephemeralURL else {
                    continuation.resume(throwing: NSError(
                        domain: "AfterwordShare",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "iOS did not provide a readable media file."]
                    ))
                    return
                }

                let fm = FileManager.default
                let id = UUID()
                let payloadDir = inboxDir.appendingPathComponent(id.uuidString, isDirectory: true)
                do {
                    try fm.createDirectory(at: payloadDir, withIntermediateDirectories: true)

                    let rawFilename = ephemeralURL.lastPathComponent
                    let safeName: String
                    if rawFilename.isEmpty || rawFilename == "/" {
                        safeName = "SharedMedia.\(fallbackExt)"
                    } else if ephemeralURL.pathExtension.isEmpty {
                        safeName = "\(rawFilename).\(fallbackExt)"
                    } else {
                        safeName = rawFilename
                    }

                    let destinationURL = payloadDir.appendingPathComponent(safeName)
                    try fm.copyItem(at: ephemeralURL, to: destinationURL)
                    if loading.isCancelled {
                        throw CancellationError()
                    }

                    let cleanedSuggested = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let baseTitle = destinationURL.deletingPathExtension().lastPathComponent
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let title = (cleanedSuggested?.isEmpty == false) ? cleanedSuggested : (baseTitle.isEmpty ? nil : baseTitle)

                    let manifest = StagedShareManifest(
                        id: id,
                        filename: safeName,
                        suggestedTitle: title,
                        stagedAt: Date()
                    )
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    let manifestData = try encoder.encode(manifest)
                    let markerURL = inboxDir.appendingPathComponent("\(id.uuidString).ready.json")
                    try manifestData.write(to: markerURL, options: .atomic)

                    continuation.resume(returning: ())
                } catch {
                    // Never leave a half-copied payload behind without its `.ready.json` marker.
                    try? fm.removeItem(at: payloadDir)
                    continuation.resume(throwing: error)
                }
            }
            loading.addChild(progress, withPendingUnitCount: 1)
        }
    }

    private func finishExtension() {
        loading.cancel()
        stagingTask?.cancel()
        stagingTask = nil
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
