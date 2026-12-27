import Foundation

/// An app whose calls Afterword can record on a Mac, as Settings lists them.
public enum CallApp: String, CaseIterable, Codable, Sendable, Hashable, Identifiable {
    case zoom
    case teams
    case browser
    case faceTime
    case slack
    case webex

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zoom: "Zoom"
        case .teams: "Microsoft Teams"
        case .browser: "Google Meet and other calls in a browser"
        case .faceTime: "FaceTime and iPhone calls"
        case .slack: "Slack"
        case .webex: "Webex"
        }
    }
}

/// What to do when a call starts in one app.
public enum CallRecordingMode: String, OpenEnded, CaseIterable, Sendable, Hashable, Identifiable {
    /// Start recording by itself.
    case auto
    /// Offer to record.
    case ask
    case off

    public static let whenUnknown = ask

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: "Auto"
        case .ask: "Ask"
        case .off: "Off"
        }
    }
}

/// The app a call is in: one of `CallApp`, and for a browser which one.
public struct CallSource: Sendable, Equatable, Hashable {
    public let app: CallApp
    /// The app's own bundle ID, whichever of its helpers has the microphone.
    public let bundleID: String
    /// "Zoom", "Chrome"; goes before "call".
    public let name: String

    /// The apps, and the processes outside an app's own bundle that do its audio. An ID also covers everything under
    /// it: `com.google.Chrome.helper` is Chrome.
    private static let known: [(source: CallSource, processes: [String])] = [
        (CallSource(app: .zoom, bundleID: "us.zoom.xos", name: "Zoom"), ["us.zoom"]),
        (CallSource(app: .teams, bundleID: "com.microsoft.teams2", name: "Teams"), ["com.microsoft.teams"]),
        (CallSource(app: .browser, bundleID: "com.google.Chrome", name: "Chrome"), []),
        (CallSource(app: .browser, bundleID: "com.apple.Safari", name: "Safari"), ["com.apple.WebKit.GPU"]),
        (CallSource(app: .browser, bundleID: "com.microsoft.edgemac", name: "Edge"), []),
        (CallSource(app: .browser, bundleID: "company.thebrowser.Browser", name: "Arc"), []),
        (CallSource(app: .browser, bundleID: "com.brave.Browser", name: "Brave"), []),
        (CallSource(app: .browser, bundleID: "org.mozilla.firefox", name: "Firefox"), ["org.mozilla.plugincontainer"]),
        // One source: a system service does the audio for both, without saying which app the call is in.
        (
            CallSource(app: .faceTime, bundleID: "com.apple.FaceTime", name: "FaceTime or iPhone"),
            ["com.apple.mobilephone", "com.apple.avconferenced", "com.apple.TelephonyUtilities"]
        ),
        (CallSource(app: .slack, bundleID: "com.tinyspeck.slackmacgap", name: "Slack"), []),
        (CallSource(app: .webex, bundleID: "com.cisco.webexmeetingsapp", name: "Webex"), ["com.webex.meetingmanager", "Cisco-Systems.Spark"]),
    ]

    /// The call app a process with this bundle ID belongs to, or nil for any other process.
    public static func of(bundleID: String) -> CallSource? {
        known.first { entry in
            ([entry.source.bundleID] + entry.processes).contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
        }?.source
    }
}

extension RecordingManifest {
    /// "Zoom call", or "Call" for one started by hand; nil when this isn't a recorded call.
    public var callLabel: String? {
        guard isCall else { return nil }
        return callApp.flatMap(CallSource.of).map { "\($0.name) call" } ?? "Call"
    }
}
