import Foundation

/// Quick-capture actions triggered on Apple Watch from App Intents (Action Button / Siri / Shortcuts)
/// or from a Watch face complication deep link (`afterword-watch://...`).
public enum WatchQuickCaptureAction: String, Sendable, Equatable, Codable {
    case startRecording
    case stopRecording
    case toggleRecording
    case openOutbox
}

/// Top-level pages presented by the Watch app.
public enum WatchQuickCapturePage: String, Sendable, Equatable, Codable {
    case record
    case outbox
}

/// Pure transition decision produced before mutating audio capture state.
public enum WatchQuickCaptureDecision: String, Sendable, Equatable {
    case start
    case alreadyRecording
    case stop
    case alreadyStopped
    case busy
    case openOutbox
}

/// Terminal outcome returned after handling a Watch quick-capture trigger.
public enum WatchQuickCaptureOutcome: String, Sendable, Equatable {
    case started
    case alreadyRecording
    case stopped
    case alreadyStopped
    case busy
    case failed
    case openedOutbox
}

/// Canonical URL scheme used by Watch complications to deep-link into Afterword Watch.
public enum WatchQuickCaptureURL {
    public static let scheme = "afterword-watch"

    public static let recordURL = URL(string: "afterword-watch://record")!
    public static let stopURL = URL(string: "afterword-watch://stop")!
    public static let toggleURL = URL(string: "afterword-watch://toggle")!
    public static let outboxURL = URL(string: "afterword-watch://outbox")!

    /// Parses an incoming Watch quick-capture URL. Unknown schemes or hosts return `nil`.
    public static func parse(_ url: URL) -> WatchQuickCaptureAction? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        switch url.host?.lowercased() {
        case "record", "start":
            return .startRecording
        case "stop":
            return .stopRecording
        case "toggle":
            return .toggleRecording
        case "outbox":
            return .openOutbox
        default:
            return nil
        }
    }
}

/// Pure, idempotent decision logic for Watch quick-capture triggers.
public enum WatchQuickCapturePlanner {
    /// The Action Button and the on-screen button can both be pressed to start the same recording. Whichever
    /// arrives second, within this long of the start, must not stop it.
    public static let sameStartWindow: Duration = .seconds(1)

    public static func resolve(
        action: WatchQuickCaptureAction,
        isRecording: Bool,
        isTransitioning: Bool,
        justStarted: Bool = false
    ) -> WatchQuickCaptureDecision {
        switch action {
        case .openOutbox:
            return .openOutbox
        case .startRecording:
            if isRecording { return .alreadyRecording }
            if isTransitioning { return .busy }
            return .start
        case .stopRecording:
            if isTransitioning { return .busy }
            return isRecording ? .stop : .alreadyStopped
        case .toggleRecording:
            if isTransitioning { return .busy }
            if isRecording, justStarted { return .alreadyRecording }
            return isRecording ? .stop : .start
        }
    }
}

/// Serializes Watch quick-capture triggers so rapid Action Button presses, complication taps,
/// or overlapping intent + URL launches never double-start or race an in-flight capture transition.
@MainActor
public final class WatchQuickCaptureDispatcher {
    private var isHandlingAction = false

    public init() {}

    public func handle(
        _ action: WatchQuickCaptureAction,
        isRecording: () -> Bool,
        isTransitioning: () -> Bool,
        justStarted: () -> Bool = { false },
        selectPage: (WatchQuickCapturePage) -> Void,
        startRecording: () async -> Bool,
        stopRecording: () async -> Void
    ) async -> WatchQuickCaptureOutcome {
        if action == .openOutbox {
            selectPage(.outbox)
            return .openedOutbox
        }

        guard !isHandlingAction else {
            if action == .startRecording {
                selectPage(.record)
                return isRecording() ? .alreadyRecording : .busy
            }
            return .busy
        }

        let decision = WatchQuickCapturePlanner.resolve(
            action: action,
            isRecording: isRecording(),
            isTransitioning: isTransitioning(),
            justStarted: justStarted()
        )

        switch decision {
        case .openOutbox:
            selectPage(.outbox)
            return .openedOutbox
        case .alreadyRecording:
            selectPage(.record)
            return .alreadyRecording
        case .alreadyStopped:
            return .alreadyStopped
        case .busy:
            if action == .startRecording {
                selectPage(.record)
            }
            return .busy
        case .start:
            isHandlingAction = true
            defer { isHandlingAction = false }
            selectPage(.record)
            let started = await startRecording()
            if started { return .started }
            return isRecording() ? .alreadyRecording : .failed
        case .stop:
            isHandlingAction = true
            defer { isHandlingAction = false }
            selectPage(.record)
            await stopRecording()
            return isRecording() ? .failed : .stopped
        }
    }
}

/// Shared constants for the Watch WidgetKit complication extension and Watch app.
public enum WatchComplicationConstants {
    public static let kind = "com.kmedved.afterword.watch.quick-capture"
    public static let snapshotDefaultsKey = "afterword.watch.complication.snapshot.v1"
    public static let appGroupInfoPlistKey = "AfterwordAppGroup"
}

/// Minimal state shared between the Watch app and its WidgetKit complication.
/// Written only on recording start/stop and outbox count changes (zero background polling).
public struct WatchComplicationSnapshot: Codable, Equatable, Sendable {
    public let isRecording: Bool
    public let recordingStartedAt: Date?
    public let waitingOutboxCount: Int

    public static let idle = WatchComplicationSnapshot(
        isRecording: false,
        recordingStartedAt: nil,
        waitingOutboxCount: 0
    )

    public init(isRecording: Bool, recordingStartedAt: Date?, waitingOutboxCount: Int) {
        self.isRecording = isRecording
        self.recordingStartedAt = isRecording ? recordingStartedAt : nil
        self.waitingOutboxCount = max(0, waitingOutboxCount)
    }
}

/// Persists `WatchComplicationSnapshot` in the shared App Group `UserDefaults` suite (falling back
/// to `.standard` when an App Group is unavailable, such as unsigned simulator builds or unit tests).
public struct WatchComplicationSnapshotStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String

    public init(
        defaults: UserDefaults,
        key: String = WatchComplicationConstants.snapshotDefaultsKey
    ) {
        self.defaults = defaults
        self.key = key
    }

    public static func appGroup(
        suiteName: String?,
        key: String = WatchComplicationConstants.snapshotDefaultsKey
    ) -> WatchComplicationSnapshotStore {
        let suite = suiteName
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : UserDefaults(suiteName: $0) }
        return WatchComplicationSnapshotStore(defaults: suite ?? .standard, key: key)
    }

    public static func mainBundleAppGroup() -> WatchComplicationSnapshotStore {
        let suiteName = Bundle.main.object(forInfoDictionaryKey: WatchComplicationConstants.appGroupInfoPlistKey) as? String
        return appGroup(suiteName: suiteName)
    }

    public func load() -> WatchComplicationSnapshot {
        guard let data = defaults.data(forKey: key),
              let snapshot = try? JSONDecoder().decode(WatchComplicationSnapshot.self, from: data) else {
            return .idle
        }
        return snapshot
    }

    /// Saves `snapshot` only when it differs from the currently persisted value.
    /// Returns `true` when the persisted snapshot changed (indicating callers should reload timelines).
    @discardableResult
    public func saveIfChanged(_ snapshot: WatchComplicationSnapshot) -> Bool {
        guard load() != snapshot else { return false }
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}
