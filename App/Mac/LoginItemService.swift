#if os(macOS)
import AppKit
import Combine
import Foundation
import ServiceManagement

/// Launch at Login, and restart after a crash (CBT-90, DEC-75: "yes to auto-restart").
///
/// A per-user LaunchAgent (`~/Library/LaunchAgents/com.kmedved.afterword.mac.agent.plist`) runs a
/// small supervisor script, never the app's binary itself: CloudKit traps in a copy of the app that
/// launchd starts directly (measured on the hub: every such launch crashed within 4 s), so the
/// script opens the app through LaunchServices (`open -W -a`) and waits until it exits.
/// - A normal Quit leaves a marker (`cleanQuitMarkerURL`, written in `applicationWillTerminate`):
///   the script exits 0, and launchd leaves it closed (`KeepAlive` › `SuccessfulExit = false`).
/// - A crash or a kill leaves none: the script exits 1, and launchd runs it again (10 s throttle),
///   which opens the app again.
/// - `RunAtLoad` is Launch at Login. The agent itself is always installed, so every Mac restarts.
/// - A copy opened any other way (Finder, `open`) starts the supervisor if it isn't running;
///   `open -W` then waits on that same copy, so two copies never run.
/// The old `SMAppService.mainApp` login item is moved over to the agent, so the app never starts
/// twice at login.
@MainActor
final class LoginItemService: ObservableObject {
    static let label = "com.kmedved.afterword.mac.agent"
    private static let launchAtLoginKey = "afterword.launchAtLogin"
    /// Seconds launchd waits before running a job that just ended (its default, kept explicit).
    static let throttleSeconds = 10

    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var statusDescription: String = "Off"
    @Published private(set) var lastError: String?
    /// Kept for Settings; the LaunchAgent needs no approval.
    @Published private(set) var requiresApproval: Bool = false

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        refreshStatus()
    }

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    private static var supportURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Afterword/LaunchAgent", isDirectory: true)
    }

    static var scriptURL: URL { supportURL.appendingPathComponent("supervise.sh") }
    /// Written when the app quits normally; removed as it launches.
    static var cleanQuitMarkerURL: URL { supportURL.appendingPathComponent("clean-quit") }

    private static var domain: String { "gui/\(getuid())" }

    private var launchAtLogin: Bool {
        get { defaults.bool(forKey: Self.launchAtLoginKey) }
        set { defaults.set(newValue, forKey: Self.launchAtLoginKey) }
    }

    func refreshStatus() {
        isEnabled = launchAtLogin
        statusDescription = launchAtLogin
            ? "Enabled · restarts by itself after a crash"
            : "Off · still restarts by itself after a crash"
    }

    func setEnabled(_ enabled: Bool) {
        lastError = nil
        launchAtLogin = enabled
        do {
            try installAgent()
        } catch {
            lastError = error.localizedDescription
        }
        refreshStatus()
    }

    /// At every launch of the app, before anything else: moves an old login item over, installs or
    /// refreshes the agent, and makes sure the supervisor watches this copy.
    func adoptLaunch() {
        // After a crash AppKit asks, before the app even finishes launching, whether to reopen its
        // windows; on an unattended Mac a restarted copy waited on that alert for good (the hub,
        // CBT-90). Afterword doesn't restore window state, so it never asks.
        defaults.set(true, forKey: "ApplePersistenceIgnoreState")
        try? FileManager.default.removeItem(at: Self.cleanQuitMarkerURL)
        // The old login item becomes the agent's Launch at Login, and is removed so the app never
        // starts twice at login.
        if defaults.object(forKey: Self.launchAtLoginKey) == nil {
            launchAtLogin = SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval
        }
        if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
            try? SMAppService.mainApp.unregister()
        }
        do {
            try installAgent()
        } catch {
            lastError = error.localizedDescription
        }
        refreshStatus()
        // Opened some other way: the supervisor starts and attaches to this copy (`open -W`).
        if !Self.supervisorIsRunning {
            Self.launchctl(["kickstart", "\(Self.domain)/\(Self.label)"])
        }
    }

    /// A normal Quit (`applicationWillTerminate`): the supervisor leaves the app closed.
    static func markCleanQuit() {
        try? FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: cleanQuitMarkerURL.path, contents: Data())
    }

    static var supervisorIsRunning: Bool {
        guard let output = launchctlOutput(["print", "\(domain)/\(label)"]) else { return false }
        return output.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "state = running" }
    }

    /// Writes the supervisor script and the agent's plist when they changed, and loads the agent
    /// unless it already is (a changed `RunAtLoad` takes effect at the next login).
    private func installAgent() throws {
        let appPath = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        let fm = FileManager.default
        try fm.createDirectory(at: Self.supportURL, withIntermediateDirectories: true)
        // `open -W` waits for this app to exit, even when it was already open. Exit 0 only after a
        // normal Quit, so launchd opens it again after anything else.
        let script = """
        #!/bin/sh
        # Afterword's supervisor (CBT-90): opens the app and waits; launchd runs this again unless the
        # app quit normally.
        app="$1"; marker="$2"
        rm -f "$marker"
        /usr/bin/open -W -a "$app" --args -ApplePersistenceIgnoreState YES
        [ -f "$marker" ] && exit 0
        exit 1

        """
        let scriptData = Data(script.utf8)
        if (try? Data(contentsOf: Self.scriptURL)) != scriptData {
            try scriptData.write(to: Self.scriptURL, options: .atomic)
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Self.scriptURL.path)
        let plist: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": ["/bin/sh", Self.scriptURL.path, appPath, Self.cleanQuitMarkerURL.path],
            "RunAtLoad": launchAtLogin,
            "KeepAlive": ["SuccessfulExit": false],
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "ThrottleInterval": Self.throttleSeconds,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let url = Self.plistURL
        let existing = try? Data(contentsOf: url)
        let oldApp = existing.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            .flatMap { ($0["ProgramArguments"] as? [String]).flatMap { $0.count > 2 ? $0[2] : nil } }
        if existing != data {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        let loaded = Self.launchctl(["print", "\(Self.domain)/\(Self.label)"]) == 0
        if loaded, existing != data, oldApp != appPath, !Self.supervisorIsRunning {
            // An older agent (another app path, or the earlier one that ran the binary): reload it.
            Self.launchctl(["bootout", "\(Self.domain)/\(Self.label)"])
            Self.launchctl(["bootstrap", Self.domain, url.path])
        } else if !loaded {
            Self.launchctl(["bootstrap", Self.domain, url.path])
        }
    }

    private static func launchctlOutput(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
        } catch {
            return nil
        }
    }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
#endif
