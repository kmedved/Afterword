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

private enum ShareStagingState: Sendable {
    case staging
    case succeeded(count: Int)
    case failed(String)
}

@MainActor
private final class ShareExtensionModel: ObservableObject {
    @Published var state: ShareStagingState = .staging
}

private struct ShareExtensionSheet: View {
    @ObservedObject var model: ShareExtensionModel
    let onOpenAfterword: () -> Void
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Spacer(minLength: 12)
                switch model.state {
                case .staging:
                    ProgressView()
                        .controlSize(.large)
                    Text("Saving to Afterword…")
                        .font(.headline)
                    Text("Copying audio or video so Afterword can transcribe it privately on your device.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                case .succeeded(let count):
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(.green)
                    Text(count == 1 ? "Saved to Afterword" : "Saved \(count) Clips to Afterword")
                        .font(.headline)
                    Text("Open Afterword to transcribe, clean background noise, or identify speakers.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                    VStack(spacing: 10) {
                        Button(action: onOpenAfterword) {
                            Text("Open Afterword")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)

                        Button("Done", action: onDone)
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                    }
                    .padding(.top, 8)
                    .padding(.horizontal, 24)

                case .failed(let message):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(.orange)
                    Text("Could Not Import")
                        .font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                    Button("Close", action: onDone)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .padding(.top, 8)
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
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let model = ShareExtensionModel()
    private var didStartStaging = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let rootView = ShareExtensionSheet(
            model: model,
            onOpenAfterword: { [weak self] in
                self?.openContainingAppAndFinish()
            },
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
        Task { [weak self] in
            await self?.stageIncomingAttachments()
        }
    }

    private func stageIncomingAttachments() async {
        guard let inboxDir = Self.sharedInboxDirectoryURL() else {
            model.state = .failed("Shared App Group container is unavailable. Open Afterword once and try again.")
            return
        }

        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            model.state = .failed("No audio or video attachment was shared.")
            return
        }

        var stagedCount = 0
        var lastError: String?

        for provider in providers {
            guard let typeID = Self.preferredMediaTypeIdentifier(for: provider) else { continue }
            do {
                try await Self.copyAttachment(provider: provider, typeIdentifier: typeID, into: inboxDir)
                stagedCount += 1
            } catch {
                lastError = error.localizedDescription
            }
        }

        if stagedCount > 0 {
            model.state = .succeeded(count: stagedCount)
        } else {
            model.state = .failed(lastError ?? "No supported audio or video file was found.")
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

    private static func preferredMediaTypeIdentifier(for provider: NSItemProvider) -> String? {
        let preferredTypes: [UTType] = [
            .audio,
            .movie,
            .audiovisualContent,
            .mpeg4Audio,
            .mpeg4Movie,
            .quickTimeMovie,
            .mp3,
            .wav,
            .aiff,
        ]
        for utType in preferredTypes {
            if provider.hasItemConformingToTypeIdentifier(utType.identifier) {
                return utType.identifier
            }
        }
        for registered in provider.registeredTypeIdentifiers {
            if let utType = UTType(registered),
               utType.conforms(to: .audio) || utType.conforms(to: .movie) || utType.conforms(to: .audiovisualContent) {
                return registered
            }
        }
        return nil
    }

    /// Synchronously copies the ephemeral file provided by iOS inside `loadFileRepresentation`
    /// BEFORE the callback returns, then writes `<UUID>.ready.json` atomically.
    private static func copyAttachment(
        provider: NSItemProvider,
        typeIdentifier: String,
        into inboxDir: URL
    ) async throws {
        let suggestedName = provider.suggestedName
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { ephemeralURL, error in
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

                do {
                    let fm = FileManager.default
                    let id = UUID()
                    let payloadDir = inboxDir.appendingPathComponent(id.uuidString, isDirectory: true)
                    try fm.createDirectory(at: payloadDir, withIntermediateDirectories: true)

                    let rawFilename = ephemeralURL.lastPathComponent
                    let fallbackExt = UTType(typeIdentifier)?.preferredFilenameExtension ?? "m4a"
                    let safeName: String
                    if rawFilename.isEmpty || rawFilename == "/" {
                        safeName = "SharedMedia.\(fallbackExt)"
                    } else if ephemeralURL.pathExtension.isEmpty {
                        safeName = "\(rawFilename).\(fallbackExt)"
                    } else {
                        safeName = rawFilename
                    }

                    let destinationURL = payloadDir.appendingPathComponent(safeName)
                    if fm.fileExists(atPath: destinationURL.path) {
                        try fm.removeItem(at: destinationURL)
                    }
                    try fm.copyItem(at: ephemeralURL, to: destinationURL)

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
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func openContainingAppAndFinish() {
        guard let url = URL(string: "afterword://import-shared"),
              let context = extensionContext else {
            finishExtension()
            return
        }
        context.open(url) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finishExtension()
            }
        }
    }

    private func finishExtension() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
