#if os(macOS)
import AppKit
import Combine
import Foundation
import ServiceManagement

/// Launch at Login, and restart after a crash (CBT-90, DEC-75: "yes to auto-restart").
///
/// A per-user LaunchAgent (`~/Library/LaunchAgents/com.kmedved.afterword.mac.agent.plist`) runs this
/// app. launchd starts it again whenever it ends any way other than a normal Quit (a crash, or a
/// kill): `KeepAlive` › `SuccessfulExit = false`. Quit exits with status 0, so it stays closed.
/// `RunAtLoad` is Launch at Login. The agent is always installed (auto-restart is on for every Mac);
/// the switch only decides whether it also starts at login.
///
/// launchd can only restart a process it started. So a launch it didn't make (Finder, `open`, a
/// login item from an older build) hands itself over at once: it asks launchd to start the agent
/// and quits (`adoptLaunch`). The old `SMAppService.mainApp` login item is moved over to the agent,
/// so the app never starts twice at login.
@MainActor
final class LoginItemService: ObservableObject {
    static let label = "com.kmedved.afterword.mac.agent"
    private static let launchAtLoginKey = "afterword.launchAtLogin"
    /// Seconds launchd waits before starting a job that just ended (its default, kept explicit).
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

    private static var domain: String { "gui/\(getuid())" }

    /// This process is the one the agent started (launchd names its jobs in `XPC_SERVICE_NAME`).
    static var isRunningUnderAgent: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label
    }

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
    /// refreshes the agent, and hands a launch the agent didn't make over to it. Returns true when
    /// this process should quit because launchd is starting the app.
    func adoptLaunch() -> Bool {
        // After a crash AppKit asks, before the app even finishes launching, whether to reopen its
        // windows; on an unattended Mac a restarted copy waited on that alert for good (the hub,
        // CBT-90). Afterword doesn't restore window state, so it never asks.
        defaults.set(true, forKey: "ApplePersistenceIgnoreState")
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
            refreshStatus()
            return false
        }
        refreshStatus()
        guard !Self.isRunningUnderAgent else { return false }
        // The agent's copy may already be running: loading the agent with Launch at Login on starts
        // it at once, and `kickstart` then fails as "already running". Two copies must never run
        // together (both sync with CloudKit, which traps), so this one quits whenever the agent's
        // copy is running, and otherwise asks launchd to start it first.
        if Self.agentIsRunning { return true }
        _ = Self.launchctl(["kickstart", "\(Self.domain)/\(Self.label)"])
        for _ in 0..<20 {
            if Self.agentIsRunning { return true }
            usleep(100_000)
        }
        return false
    }

    /// launchd is running the agent's copy of the app now.
    static var agentIsRunning: Bool {
        guard let output = launchctlOutput(["print", "\(domain)/\(label)"]) else { return false }
        return output.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "state = running" }
    }

    /// Writes the agent's plist when it changed, and loads it unless it already is. A loaded job is
    /// never unloaded here while it may be running this very process: its new `RunAtLoad` takes
    /// effect at the next login.
    private func installAgent() throws {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileNoSuchFile)
        }
        let plist: [String: Any] = [
            "Label": Self.label,
            // `-ApplePersistenceIgnoreState YES`: never the "reopen windows?" alert after a crash.
            "ProgramArguments": [executable, "-ApplePersistenceIgnoreState", "YES"],
            "RunAtLoad": launchAtLogin,
            "KeepAlive": ["SuccessfulExit": false],
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "ThrottleInterval": Self.throttleSeconds,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let url = Self.plistURL
        let existing = try? Data(contentsOf: url)
        let oldProgram = existing.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
            .flatMap { ($0["ProgramArguments"] as? [String])?.first }
        if existing != data {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        let loaded = Self.launchctl(["print", "\(Self.domain)/\(Self.label)"]) == 0
        if loaded, oldProgram != nil, oldProgram != executable, !Self.isRunningUnderAgent {
            // The app moved: the loaded job still points at the old copy, and isn't running this one.
            _ = Self.launchctl(["bootout", "\(Self.domain)/\(Self.label)"])
            _ = Self.launchctl(["bootstrap", Self.domain, url.path])
        } else if !loaded {
            _ = Self.launchctl(["bootstrap", Self.domain, url.path])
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
