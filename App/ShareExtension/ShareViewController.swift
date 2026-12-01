import Combine
import Foundation
import os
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
    /// `failedCount` > 0 means a multi-file share only partly succeeded; `failureMessage` explains the first failure.
    case succeeded(count: Int, failedCount: Int, failureMessage: String?)
    case failed(String)
}

/// Thread-safe cancellation shared between the MainActor UI and `NSItemProvider` background callbacks.
private final class ShareStagingCancellation: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock<(cancelled: Bool, progresses: [Progress])>(
        uncheckedState: (false, [])
    )

    var isCancelled: Bool {
        state.withLockUnchecked { $0.cancelled }
    }

    func register(_ progress: Progress) {
        let alreadyCancelled = state.withLockUnchecked { current -> Bool in
            if !current.cancelled {
                current.progresses.append(progress)
            }
            return current.cancelled
        }
        if alreadyCancelled {
            progress.cancel()
        }
    }

    func cancel() {
        let progresses = state.withLockUnchecked { current -> [Progress] in
            current.cancelled = true
            let pending = current.progresses
            current.progresses = []
            return pending
        }
        progresses.forEach { $0.cancel() }
    }
}

@MainActor
private final class ShareExtensionModel: ObservableObject {
    @Published var state: ShareStagingState = .staging
}

private struct ShareExtensionSheet: View {
    @ObservedObject var model: ShareExtensionModel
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

                case .succeeded(let count, let failedCount, let failureMessage):
                    Image(systemName: failedCount == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 52))
                        .foregroundStyle(failedCount == 0 ? .green : .orange)
                    Text(Self.successTitle(count: count, failedCount: failedCount))
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    if failedCount > 0, let failureMessage {
                        Text(failureMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                    Text("Afterword imports it the next time you open the app. You can then transcribe, clean background noise, or identify speakers.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                    Button(action: onDone) {
                        Text("Done")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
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

    private static func successTitle(count: Int, failedCount: Int) -> String {
        if failedCount > 0 {
            let total = count + failedCount
            return "Saved \(count) of \(total) Clips to Afterword"
        }
        return count == 1 ? "Saved to Afterword" : "Saved \(count) Clips to Afterword"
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
    private let cancellation = ShareStagingCancellation()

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
        var failedCount = 0
        var firstError: String?

        for provider in providers {
            if Task.isCancelled || cancellation.isCancelled { return }
            guard let typeID = Self.preferredMediaTypeIdentifier(for: provider) else { continue }
            do {
                try await Self.copyAttachment(
                    provider: provider,
                    typeIdentifier: typeID,
                    into: inboxDir,
                    cancellation: cancellation
                )
                stagedCount += 1
            } catch {
                if Task.isCancelled || cancellation.isCancelled { return }
                failedCount += 1
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        if stagedCount > 0 {
            model.state = .succeeded(
                count: stagedCount,
                failedCount: failedCount,
                failureMessage: firstError.map { "\(failedCount) could not be saved: \($0)" }
            )
        } else {
            model.state = .failed(firstError ?? "No supported audio or video file was found.")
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
        cancellation: ShareStagingCancellation
    ) async throws {
        let suggestedName = provider.suggestedName
        let fallbackExt = fallbackFilenameExtension(for: typeIdentifier)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let progress = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { ephemeralURL, error in
                if cancellation.isCancelled {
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
                    if cancellation.isCancelled {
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
            cancellation.register(progress)
        }
    }

    private func finishExtension() {
        cancellation.cancel()
        stagingTask?.cancel()
        stagingTask = nil
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
