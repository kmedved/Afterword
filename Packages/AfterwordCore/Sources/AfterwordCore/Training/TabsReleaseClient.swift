#if !AFTERWORD_DISTRIBUTION
import CoreFoundation
import Foundation

/// One-shot release-to-send exchange between the Afterword iOS keyboard and the owner's T3 Tabs
/// app over the narrow shared-speech App Group (`group.com.kmedved.afterword.shared-speech`).
///
/// Personal builds only (`AFTERWORD_OWNER_BUILD`). Never touches `group.com.kmedved.afterword`.
public enum TabsReleaseContract {
    public static let version = 1
    public static let folderRelativePath = "Library/Application Support/tabs-release"
    public static let requestFilename = "request.json"
    public static let responseFilename = "response.json"
    public static let maxFileBytes = 32 * 1024
    public static let maxTextBytes = 16 * 1024
    public static let requestNotification = "com.kmedved.afterword.shared-speech.tabs-release.request"
    public static let responseNotification = "com.kmedved.afterword.shared-speech.tabs-release.response"

    public static func directoryURL(bundle: Bundle = .main) -> URL? {
        SharedSpeechExport.containerURL(bundle: bundle)?
            .appendingPathComponent(folderRelativePath, isDirectory: true)
    }
}

public enum TabsReleasePhase: String, Codable, Equatable, Sendable {
    case hold
    case release
    case cancel
}

public enum TabsReleaseState: String, Codable, Equatable, Sendable {
    case armed
    case refused
    case submitted
    case changed
    case unconfirmed
    case cancelled
}

public struct TabsReleaseRequest: Codable, Equatable, Sendable {
    public let v: Int
    public let id: String
    public let phase: TabsReleasePhase
    public let at: Int64
    public let text: String?

    public init(id: String, phase: TabsReleasePhase, at: Int64, text: String? = nil) {
        self.v = TabsReleaseContract.version
        self.id = id
        self.phase = phase
        self.at = at
        self.text = text
    }
}

public struct TabsReleaseResponse: Codable, Equatable, Sendable {
    public let v: Int
    public let id: String
    public let phase: TabsReleasePhase
    public let at: Int64
    public let state: TabsReleaseState
    public let reason: String?

    public init(v: Int = TabsReleaseContract.version, id: String, phase: TabsReleasePhase, at: Int64,
                state: TabsReleaseState, reason: String? = nil) {
        self.v = v
        self.id = id
        self.phase = phase
        self.at = at
        self.state = state
        self.reason = reason
    }
}

/// Atomic file writer/reader + Darwin notifier for `tabs-release/`.
public struct TabsReleaseTransport: Sendable {
    public let directoryURL: URL
    private let postNotification: @Sendable (String) -> Void
    private let nowMs: @Sendable () -> Int64

    public init(
        directoryURL: URL,
        postNotification: @escaping @Sendable (String) -> Void = Self.postDarwinNotification,
        nowMs: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1_000).rounded()) }
    ) {
        self.directoryURL = directoryURL
        self.postNotification = postNotification
        self.nowMs = nowMs
    }

    public var requestURL: URL {
        directoryURL.appendingPathComponent(TabsReleaseContract.requestFilename, isDirectory: false)
    }

    public var responseURL: URL {
        directoryURL.appendingPathComponent(TabsReleaseContract.responseFilename, isDirectory: false)
    }

    /// Writes `request.json` atomically and posts the request Darwin notification. Returns true if sent.
    @discardableResult
    public func send(_ request: TabsReleaseRequest) -> Bool {
        guard request.v == TabsReleaseContract.version, !request.id.isEmpty else { return false }
        if request.phase == .release {
            guard let text = request.text, !text.isEmpty,
                  !text.contains(where: \.isNewline),
                  text.utf8.count <= TabsReleaseContract.maxTextBytes else { return false }
        } else if request.text != nil {
            return false
        }
        guard let data = try? JSONEncoder().encode(request),
              data.count <= TabsReleaseContract.maxFileBytes else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directoryURL, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: requestURL, options: .atomic)
        } catch {
            return false
        }
        postNotification(TabsReleaseContract.requestNotification)
        return true
    }

    /// Reads and validates `response.json`, ignoring unknown versions, missing fields, or oversized files.
    public func readResponse() -> TabsReleaseResponse? {
        guard let values = try? responseURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true,
              let size = values.fileSize, size > 0, size <= TabsReleaseContract.maxFileBytes,
              let data = try? Data(contentsOf: responseURL),
              data.count <= TabsReleaseContract.maxFileBytes,
              let response = try? JSONDecoder().decode(TabsReleaseResponse.self, from: data),
              response.v == TabsReleaseContract.version, !response.id.isEmpty else {
            return nil
        }
        return response
    }

    public func currentTimestampMs() -> Int64 { nowMs() }

    public static func postDarwinNotification(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil, nil, true
        )
    }
}

/// Observes the Darwin notification posted by T3 Tabs after updating `response.json`.
public final class TabsReleaseResponseObserver: @unchecked Sendable {
    private let name: String
    private let onNotify: @Sendable () -> Void

    public init(name: String = TabsReleaseContract.responseNotification, onNotify: @escaping @Sendable () -> Void) {
        self.name = name
        self.onNotify = onNotify
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                Unmanaged<TabsReleaseResponseObserver>.fromOpaque(observer).takeUnretainedValue().onNotify()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(name as CFString),
            nil
        )
    }
}

/// Tracks one Dictate-key hold's release-to-send lifecycle in the iOS keyboard.
///
/// Guarantees:
/// - At most one terminal message (`release` or `cancel`) per operation ID.
/// - `release` is sent ONLY after `armed` was received for this exact `id` and finger-release occurred.
/// - Unarmed holds never send `release` or `cancel` and leave dictation untouched.
/// - Empty, failed, cancelled, interrupted, or target-changed armed holds send `cancel` and never redirect.
@MainActor
public final class TabsReleaseOperation {
    public let id: String
    public let startedDocument: UUID?
    public var warmJobID: String?
    public private(set) var isArmed = false
    public private(set) var isRefused = false
    public private(set) var isReleasedByFinger = false
    public private(set) var isTargetInvalidated = false
    public private(set) var isSettled = false
    private var sentTerminal = false
    public private(set) var lastState: TabsReleaseState?
    public private(set) var lastReason: String?

    private let transport: TabsReleaseTransport

    public init(id: String = UUID().uuidString, startedDocument: UUID?, transport: TabsReleaseTransport) {
        self.id = id
        self.startedDocument = startedDocument
        self.transport = transport
    }

    /// Writes `{phase: "hold"}` and posts the Darwin notification.
    @discardableResult
    public func beginHold() -> Bool {
        guard !isSettled else { return false }
        return transport.send(TabsReleaseRequest(id: id, phase: .hold, at: transport.currentTimestampMs()))
    }

    /// Reads `response.json` and updates armed/refused/terminal state when matching this operation `id`.
    @discardableResult
    public func pollResponse() -> TabsReleaseResponse? {
        guard let response = transport.readResponse(), response.id == id else { return nil }
        lastState = response.state
        lastReason = response.reason
        if response.phase == .hold {
            switch response.state {
            case .armed:
                if isSettled || isTargetInvalidated {
                    // Late `armed` arrived after we already cancelled/invalidated: tell T3 once to drop it.
                    if !sentTerminal {
                        sentTerminal = true
                        _ = transport.send(TabsReleaseRequest(id: id, phase: .cancel, at: transport.currentTimestampMs()))
                    }
                } else if !isRefused {
                    isArmed = true
                }
            case .refused, .changed, .cancelled:
                isArmed = false
                isRefused = true
            default:
                break
            }
        }
        return response
    }

    public func markReleasedByFinger() {
        guard !isSettled else { return }
        isReleasedByFinger = true
    }

    public func invalidateTarget() {
        isTargetInvalidated = true
        cancelIfArmed()
    }

    /// Whether a final non-empty transcript may insert into the same field and emit `release`.
    /// Call `pollResponse()` first so any racing `armed` reply is observed.
    public var readyToReleaseAfterInsert: Bool {
        !isSettled && !sentTerminal && isArmed && isReleasedByFinger && !isTargetInvalidated
    }

    /// Sends `{phase: "release", text}` once after `insertText(text)` succeeded in the armed field.
    /// Returns true if sent; if `text` fails validation (empty, newline, >16 KiB), cancels instead.
    @discardableResult
    public func sendRelease(insertedText: String) -> Bool {
        pollResponse()
        guard readyToReleaseAfterInsert else {
            cancelIfArmed()
            return false
        }
        let sent = transport.send(TabsReleaseRequest(
            id: id, phase: .release, at: transport.currentTimestampMs(), text: insertedText
        ))
        if sent {
            isSettled = true
            sentTerminal = true
            return true
        }
        cancelIfArmed()
        return false
    }

    /// Sends `{phase: "cancel"}` once if this operation was armed; marks settled regardless.
    @discardableResult
    public func cancelIfArmed() -> Bool {
        guard !isSettled else { return false }
        pollResponse()
        let wasArmed = isArmed
        isArmed = false
        isSettled = true
        guard wasArmed, !sentTerminal else { return false }
        sentTerminal = true
        return transport.send(TabsReleaseRequest(id: id, phase: .cancel, at: transport.currentTimestampMs()))
    }
}
#endif
