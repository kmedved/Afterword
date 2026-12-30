#if os(macOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Security

extension MacHandheldDesktop {
    private static let dotBundle = "com.openai.sky.app"
    private static let skydiveBundle = "com.openai.sky.dive"
    private static let openAITeam = "2DC432GLL2"

    func readPanel(_ panel: HandheldPanel, replyTo id: UUID?, open: Bool) async -> HandheldPMCard {
        if panel == .skydive {
            if open { return await openSkydive() }
            return skydive().state.card
        }
        guard unlocked, let app = signedApp(bundle: Self.dotBundle, team: Self.openAITeam) else {
            return panel.card("offline", "Open Dot on the Studio", "In ChatGPT, open Dot’s profile and enable Customize → Menu bar. Then tap Refresh.")
        }
        guard let id else {
            return panel.card("ready", "Ready", "Hold the gray button to ask your Dot.", options: [HandheldGrok.hello])
        }
        guard let current = await dotWindow(app, id: id, open: open) else {
            return panel.card("offline", "Dot panel closed", "Go back and tap Last reply to reopen Dot on the Studio.")
        }
        if open, let expand = current.expand, unlocked {
            AXUIElementPerformAction(expand, kAXPressAction as CFString)
            try? await Task.sleep(for: .milliseconds(230))
        }
        guard unlocked, let reading = dotContents(app, transcript: true) else {
            return panel.card("checking", "Checking delivery", "Waiting for the Dot panel…")
        }
        let card = HandheldPanel.dotReply(id, in: reading.turns)
        if card.state == "ready", openedDot?.id == id {
            await returnDotPanel(app)
        }
        return card
    }

    /// Each destination has a separate signed process. Neither uses the
    /// current ChatGPT thread, ordinary dictation, a voice call or a paste.
    func sendPanel(_ panel: HandheldPanel, id: UUID, text: String) async -> String {
        if panel == .skydive { return await startSkydive(text) }
        guard unlocked, let app = signedApp(bundle: Self.dotBundle, team: Self.openAITeam),
              let current = await dotWindow(app, id: id, open: true) else { return "unavailable" }
        guard !current.busy, attribute(current.send, "AXEnabled") as? Bool == false,
              value(current.field, "AXValue") == "" else {
            log.info("R1 Dot: panel busy or no empty field")
            return "draft"
        }
        let words = HandheldGrok.tag(id) + " " + text
        guard unlocked, AXUIElementSetAttributeValue(current.field, kAXValueAttribute as CFString, words as CFString) == .success
        else { return "refused" }
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            try? await Task.sleep(for: .milliseconds(65))
            guard unlocked, let next = dotContents(app), CFEqual(current.window, next.window),
                  CFEqual(current.field, next.field), !next.busy else {
                log.info("R1 Dot: panel changed before confirmation")
                return "changed"
            }
            guard enabled(next.send), value(next.field, "AXValue") == words else { continue }
            // A timeout after pressing Send is ambiguous. Never press twice.
            return AXUIElementPerformAction(next.send, kAXPressAction as CFString) == .success ? "checking" : "unconfirmed"
        } while ContinuousClock.now < deadline
        if unlocked, value(current.field, "AXValue") == words {
            AXUIElementSetAttributeValue(current.field, kAXValueAttribute as CFString, "" as CFString)
        }
        return "refused"
    }

    private func enabled(_ control: AXUIElement) -> Bool {
        attribute(control, "AXEnabled") as? Bool == true
    }

    private struct DotWindow {
        let window: AXUIElement
        let field: AXUIElement
        let send: AXUIElement
        let expand: AXUIElement?
        let busy: Bool
        let turns: [[HandheldPanel.Bubble]]
    }

    /// The menu bar helper is a separate, signed native application. Reopening
    /// its existing instance reveals the panel without activating the main app.
    private func dotWindow(_ app: AXUIElement, id: UUID, open: Bool) async -> DotWindow? {
        if let current = dotContents(app) { return current }
        openedDot = nil
        var pid: pid_t = 0
        guard open, unlocked, AXUIElementGetPid(app, &pid) == .success,
              let url = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return nil }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        guard let running = try? await NSWorkspace.shared.openApplication(at: url, configuration: config),
              running.processIdentifier == pid else { return nil }
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(80))
            guard unlocked else { return nil }
            if let current = dotContents(app) {
                openedDot = (id, current.window)
                return current
            }
        }
        return dotContents(app, diagnose: true)
    }

    /// Dot's menu panel has no close button or AXCancel. One Escape folds an
    /// expanded transcript and another dismisses it. Never send a global key
    /// or activate a different app. The owner may already have moved on.
    private func returnDotPanel(_ app: AXUIElement) async {
        guard let opened = openedDot else { return }
        openedDot = nil
        var pid: pid_t = 0
        guard AXUIElementGetPid(app, &pid) == .success else { return }
        for _ in 0..<2 {
            guard unlocked, openedDot == nil,
                  let current = dotContents(app), CFEqual(opened.window, current.window),
                  !current.busy, value(current.field, "AXValue") == "",
                  attribute(current.send, "AXEnabled") as? Bool == false else { return }
            for down in [true, false] {
                let escape = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: down)
                escape?.flags = []
                escape?.postToPid(pid)
            }
            try? await Task.sleep(for: .milliseconds(180))
        }
        if dotContents(app) != nil { log.info("R1 Dot: panel remained open after reply") }
    }

    private func dotContents(_ app: AXUIElement, transcript: Bool = false, diagnose: Bool = false) -> DotWindow? {
        let windows = attribute(app, "AXWindows") as? [AXUIElement] ?? []
        // The menu bar panel can have a WindowServer title without an AX title.
        // Its labeled controls identify the editor even in compact mode.
        let matches = windows.compactMap { matchDot($0, transcript: transcript, diagnose: diagnose) }
        guard matches.count == 1 else {
            if diagnose { log.info("R1 Dot: windows \(windows.count), matching panels \(matches.count)") }
            return nil
        }
        return matches[0]
    }

    private func matchDot(_ window: AXUIElement, transcript: Bool, diagnose: Bool) -> DotWindow? {
        var fields: [AXUIElement] = [], sends: [AXUIElement] = []
        var expand: AXUIElement?, identity = false, busy = false
        var turns: [[HandheldPanel.Bubble]] = []
        var bounds: [CGRect?] = []
        let deadline = ContinuousClock.now + .seconds(2)
        var buttons = 0, editors = 0

        func frame(_ node: AXUIElement) -> CGRect? {
            var rect = CGRect.zero
            guard let position = attribute(node, "AXPosition"), let size = attribute(node, "AXSize"),
                  CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
                  AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin),
                  AXValueGetValue(size as! AXValue, .cgSize, &rect.size), !rect.isEmpty else { return nil }
            return rect
        }

        func walk(_ node: AXUIElement, depth: Int, turn: Int? = nil) -> Bool {
            guard depth < 32, ContinuousClock.now < deadline else { return false }
            let role = value(node, "AXRole") ?? "AXUnknown"
            var group = turn
            switch role {
            case "AXSheet", "AXDialog": return false
            case "AXList" where !transcript: return true
            case "AXList" where group == nil:
                group = turns.count
                turns.append([])
                bounds.append(frame(node))
            case "AXTextArea":
                editors += 1
                let label = value(node, "AXDescription") ?? value(node, "AXTitle") ?? ""
                if label == "Message dot", group == nil { fields.append(node) }
                else if let group, let body = value(node, "AXValue"), !body.isEmpty {
                    // Dot labels the live user bubble, then drops its label when
                    // reopening the transcript. Older turns keep left/right layout.
                    if label.hasPrefix("You: ") {
                        turns[group].append(.question(body))
                    } else if label.isEmpty, let list = bounds[group], let field = frame(node) {
                        if field.midX > list.midX { turns[group].append(.question(body)) }
                        if field.midX < list.midX { turns[group].append(.answer(body)) }
                    }
                }
                return true
            case "AXUnknown" where transcript:
                if let group, value(node, "AXDescription") == "Dot is typing" { turns[group].append(.typing) }
            case "AXButton" where group == nil:
                buttons += 1
                switch value(node, "AXDescription") ?? value(node, "AXTitle") {
                case "Open dot in Codex": identity = true
                case "Send": sends.append(node)
                case "Expand transcript": expand = node
                case "Remove attachment", "End call", "Stop dictation", "Approve", "Deny": busy = true
                default: break
                }
            default: break
            }
            for child in attribute(node, "AXChildren") as? [AXUIElement] ?? [] {
                if !walk(child, depth: depth + 1, turn: group) { return false }
            }
            return true
        }
        let complete = walk(window, depth: 0)
        guard complete, identity, fields.count == 1, sends.count == 1 else {
            if diagnose {
                log.info("R1 Dot: complete \(complete), identified \(identity), editors \(editors), prompts \(fields.count), buttons \(buttons), send \(sends.count)")
            }
            return nil
        }
        return DotWindow(window: window, field: fields[0], send: sends[0], expand: expand, busy: busy, turns: turns)
    }
}

extension MacHandheldDesktop {
    private struct SkydivePanel {
        let state: HandheldPanel.SkydiveState
        var stop: AXUIElement?
        var field: AXUIElement?
        var send: AXUIElement?
        var launcherPID: pid_t?
        var minimized: AXUIElement?
        var missingLauncher = false
    }

    private func restoreFocus(_ previous: NSRunningApplication?, from pid: pid_t?) {
        guard let previous, let pid, previous.processIdentifier != pid,
              !previous.isTerminated, !previous.isHidden, unlocked,
              attribute(AXUIElementCreateApplication(pid), "AXFrontmost") as? Bool == true else { return }
        let original = AXUIElementCreateApplication(previous.processIdentifier)
        AXUIElementSetAttributeValue(original, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    /// Opening the launcher can start voice. Only a deliberate tab selection
    /// and an existing typing preference may reveal it. Never toggle a shortcut.
    private func openSkydive() async -> HandheldPMCard {
        let panel = skydive()
        let bundle = Self.skydiveBundle
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        guard unlocked, AXIsProcessTrusted(), apps.count <= 1,
              panel.state != .active, panel.state != .controls else { return panel.state.card }
        let running = apps.first
        if let running {
            guard panel.state != .closed,
                  running.isHidden || panel.minimized != nil || panel.missingLauncher else { return panel.state.card }
        }
        guard CFPreferencesCopyAppValue("skydive.launcherInput" as CFString, bundle as CFString) as? String == "text"
        else {
            return HandheldPanel.skydive.card("offline", "Use typing mode",
                "Open Skydive on the Studio. Switch to typing with ⌘D, then tap Skydive again.")
        }

        let previous = NSWorkspace.shared.frontmostApplication
        var launcherPID = running?.processIdentifier
        defer { restoreFocus(previous, from: launcherPID) }
        let hidden = running?.isHidden == true
        if hidden { running?.unhide() }
        if let window = panel.minimized {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        } else if running == nil || (!hidden && panel.missingLauncher) {
            // Validate the installed app before launching, then verify the
            // running process again when reading the controls below.
            var code: SecStaticCode?
            var requirement: SecRequirement?
            let signature = "anchor apple generic and identifier \"\(bundle)\" and certificate leaf[subject.OU] = \"\(Self.openAITeam)\""
            guard let url = running?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle),
                  SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(signature as CFString, [], &requirement) == errSecSuccess,
                  let requirement, SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess,
                  unlocked else { return HandheldPanel.SkydiveState.closed.card }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            guard let opened = try? await NSWorkspace.shared.openApplication(at: url, configuration: config),
                  running == nil || running?.processIdentifier == opened.processIdentifier else {
                return HandheldPanel.SkydiveState.closed.card
            }
            launcherPID = opened.processIdentifier
        }

        let deadline = ContinuousClock.now + .seconds(8)
        var handedBack = false
        repeat {
            try? await Task.sleep(for: .milliseconds(100))
            guard unlocked else { break }
            // A nonactivating launcher can intercept keys before its text
            // field exists. Hand back the keyboard as soon as its window
            // appears, independently of the slower editor readiness check.
            if !handedBack, let previous, let pid = launcherPID, pid != previous.processIdentifier,
               !previous.isHidden, !previous.isTerminated,
               let app = signedApp(bundle: bundle, team: Self.openAITeam),
               let windows = attribute(app, "AXWindows") as? [AXUIElement],
               windows.contains(where: { value($0, "AXTitle") == "Skydive Launcher" }) {
                handedBack = true
                if previous.isActive {
                    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    for _ in 0..<10 {
                        try? await Task.sleep(for: .milliseconds(40))
                        if !unlocked || attribute(app, "AXFrontmost") as? Bool == true { break }
                    }
                }
                restoreFocus(previous, from: pid)
            }
            let current = skydive()
            if current.state == .ready || current.state == .draft || current.state == .active {
                return current.state.card
            }
        } while ContinuousClock.now < deadline
        return skydive().state.card
    }

    /// Read only. The menu reports whether a task can be stopped even when
    /// the composer itself is hidden.
    private func skydive() -> SkydivePanel {
        guard unlocked, let app = signedApp(bundle: Self.skydiveBundle, team: Self.openAITeam)
        else { return .init(state: .closed) }
        guard let menu = attribute(app, "AXMenuBar"), CFGetTypeID(menu) == AXUIElementGetTypeID()
        else { return .init(state: .controls) }
        func children(_ node: AXUIElement) -> [AXUIElement] {
            attribute(node, "AXChildren") as? [AXUIElement] ?? []
        }
        let items = children(menu as! AXUIElement).flatMap(children).flatMap(children)
        let stops = items.filter { value($0, "AXTitle") == HandheldPanel.stopSkydive }
        guard stops.count == 1, let active = attribute(stops[0], "AXEnabled") as? Bool
        else { return .init(state: .controls) }
        if active { return .init(state: .active, stop: stops[0]) }

        var fields: [AXUIElement] = [], sends: [AXUIElement] = []
        var typing = false
        let deadline = ContinuousClock.now + .seconds(2)
        func inspect(_ node: AXUIElement, depth: Int) -> Bool {
            guard depth < 24, ContinuousClock.now < deadline else { return false }
            let role = value(node, "AXRole")
            let label = value(node, "AXDescription") ?? value(node, "AXTitle") ?? ""
            switch role {
            case "AXDialog", "AXSheet": return false
            case "AXTextArea":
                if label == "Instructions", value(node, "AXSubrole") != "AXSecureTextField",
                   attribute(node, "AXEnabled") as? Bool != false { fields.append(node) }
                return true
            case "AXButton":
                if ["Stop listening", "Mute microphone", "Switch to typing", "Stop dictation"].contains(label) { return false }
                if label == "Speak to Skydive" { typing = true }
                if ["Send", "Submit", "Send instructions", "Submit instructions"].contains(label) { sends.append(node) }
            case "AXUnknown" where label == "Working" || label == "Listening": return false
            default: break
            }
            return children(node).allSatisfy { inspect($0, depth: depth + 1) }
        }

        var editor: SkydivePanel?
        var minimized: AXUIElement?
        var hasLauncher = false
        guard let windows = attribute(app, "AXWindows") as? [AXUIElement] else { return .init(state: .controls) }
        for window in windows {
            let launcher = value(window, "AXTitle") == "Skydive Launcher"
            if attribute(window, "AXMinimized") as? Bool == true {
                if launcher { minimized = window }
                continue
            }
            if launcher { hasLauncher = true }
            fields.removeAll()
            sends.removeAll()
            typing = false
            guard inspect(window, depth: 0) else { return .init(state: .typing) }
            if fields.isEmpty { continue }
            guard editor == nil, fields.count == 1, sends.count <= 1,
                  let draft = value(fields[0], "AXValue") else { return .init(state: .typing) }
            editor = .init(state: draft.isEmpty ? .ready : .draft, field: fields[0], send: sends.first)
            var pid: pid_t = 0
            if typing, launcher,
               AXUIElementGetPid(app, &pid) == .success, pid > 0 {
                editor?.launcherPID = pid
            }
        }
        return editor ?? .init(state: .typing, minimized: minimized, missingLauncher: !hasLauncher && minimized == nil)
    }

    private func skydiveHasFocus(_ pid: pid_t, field: AXUIElement) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        return attribute(app, "AXFrontmost") as? Bool == true
            && attribute(field, "AXFocused") as? Bool == true
    }

    /// A launcher can show a caret with the keyboard still in another app.
    /// Reactivate just Skydive on an intentional hold, never on Refresh.
    private func focusSkydive(_ pid: pid_t, field: AXUIElement) async {
        guard unlocked, !skydiveHasFocus(pid, field: field) else { return }
        // An ordinary activation request from a long-running background
        // receiver can be refused. Ask the existing launcher directly.
        let target = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(target, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(80))
            if skydiveHasFocus(pid, field: field) || !unlocked { return }
        }
    }

    // The launcher can report an AXValue while it still displays an empty
    // editor. Send text to its native editor and confirm the entire result.
    private func typeSkydive(_ text: String, field: AXUIElement, pid: pid_t) async -> Bool {
        let units = Array(text.utf16)
        var start = 0
        while start < units.count {
            var end = min(units.count, start + 16)
            if (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
            let chunk = Array(units[start..<end])
            guard unlocked, skydiveHasFocus(pid, field: field),
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return false }
            down.flags = []
            up.flags = []
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            down.postToPid(pid)
            up.postToPid(pid)
            start = end
            if start < units.count { try? await Task.sleep(for: .milliseconds(20)) }
        }
        return true
    }

    /// The handset requests this once on an intentional release. The launcher
    /// can enable Stop before submission, so the draft must also clear.
    private func startSkydive(_ text: String) async -> String {
        let current = skydive()
        guard current.state == .ready, let field = current.field, !text.isEmpty, unlocked,
              value(field, "AXValue") == "" else { return current.state == .draft ? "draft" : "changed" }
        let start = ProcessInfo.processInfo.systemUptime
        // Do not take focus from someone typing on the Mac.
        func keyboardIdle() -> Bool {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
                > ProcessInfo.processInfo.systemUptime - start + 0.5
        }
        // A floating launcher can keep receiving the next keystrokes even
        // after finishing. Return only the focus this hold borrowed.
        var previous: NSRunningApplication?
        defer { restoreFocus(previous, from: current.launcherPID) }
        var typed = false
        if let pid = current.launcherPID, current.send == nil, keyboardIdle(), CGPreflightPostEventAccess() {
            previous = NSWorkspace.shared.frontmostApplication
            await focusSkydive(pid, field: field)
            let focused = skydive()
            guard focused.state == .ready, focused.launcherPID == pid, let same = focused.field,
                  CFEqual(same, field), unlocked, value(field, "AXValue") == "" else { return "changed" }
            if skydiveHasFocus(pid, field: field), keyboardIdle() {
                guard await typeSkydive(text, field: field, pid: pid) else { return "changed" }
                typed = true
            }
        }
        if !typed {
            guard writeSkydiveDraft(text, field: field) else { return "refused" }
        }

        let deadline = ContinuousClock.now + .milliseconds(1400)
        repeat {
            try? await Task.sleep(for: .milliseconds(90))
            let next = skydive()
            if next.state == .active, typed, value(field, "AXValue") == text { continue }
            guard let same = next.field, CFEqual(field, same), unlocked else { return "changed" }
            guard next.state == .draft, value(same, "AXValue") == text else { continue }
            if let button = next.send {
                guard enabled(button) else { continue }
                AXUIElementPerformAction(button, kAXPressAction as CFString)
            } else {
                var actions: CFArray?
                guard AXUIElementCopyActionNames(same, &actions) == .success,
                      let names = actions as? [String] else { continue }
                if names.contains(kAXConfirmAction) {
                    AXUIElementPerformAction(same, kAXConfirmAction as CFString)
                } else {
                    // Only this signed, focused Skydive launcher's dedicated
                    // hold may send Return. Never post a system-wide key.
                    guard typed, let pid = next.launcherPID, pid == current.launcherPID,
                          skydiveHasFocus(pid, field: same), CGPreflightPostEventAccess(),
                          let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: true),
                          let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: false)
                    else { continue }
                    guard unlocked, value(same, "AXValue") == text else { return "changed" }
                    guard keyboardIdle() else {
                        log.info("R1 Skydive: kept draft after Mac keyboard input")
                        return "drafted"
                    }
                    down.flags = []
                    up.flags = []
                    down.postToPid(pid)
                    up.postToPid(pid)
                }
            }
            if await observeSkydive(active: true, editor: same) { return "started" }
            return unlocked && value(same, "AXValue") == text ? "drafted" : "unconfirmed"
        } while ContinuousClock.now < deadline
        log.info(typed ? "R1 Skydive: could not confirm the complete draft before submit"
                       : "R1 Skydive: left a draft because the typing panel could not take focus")
        return unlocked && value(field, "AXValue") == text ? "drafted" : "changed"
    }

    private func writeSkydiveDraft(_ text: String, field: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        let key = kAXValueAttribute as CFString
        let canSet = AXUIElementIsAttributeSettable(field, key, &writable) == .success && writable.boolValue
        let write = canSet ? key : kAXSelectedTextAttribute as CFString
        return unlocked && value(field, "AXValue") == ""
            && AXUIElementSetAttributeValue(field, write, text as CFString) == .success
    }

    func stopSkydive() async -> String {
        guard let stop = skydive().stop, unlocked, enabled(stop) else { return "changed" }
        AXUIElementPerformAction(stop, kAXPressAction as CFString)
        return await observeSkydive(active: false) ? "stopped" : "unconfirmed"
    }

    private func observeSkydive(active: Bool, editor: AXUIElement? = nil) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            try? await Task.sleep(for: .milliseconds(120))
            let state = skydive().state
            if state == .closed || state == .controls { return false }
            if let editor, value(editor, "AXValue") != "" { continue }
            if (state == .active) == active { return true }
        } while ContinuousClock.now < deadline
        return false
    }
}
#endif
