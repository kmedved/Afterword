#if os(macOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import AppKit
import ApplicationServices
import Security

/// The signed-in desktop app. Browsing the R1 picker only reads the sidebar.
/// Only a send or an explicit Last reply may change the desktop chat.
/// Accessibility calls run serially off the dictation and UI threads.
actor MacHandheldDesktop {
    private let bundle = "com.anysphere.sand"
    let log: AppLog
    // Dot is a floating panel. It can own the keyboard while T3 still appears
    // frontmost to NSWorkspace. Only return a panel the handset opened.
    var openedDot: (id: UUID, window: AXUIElement)?

    init(log: AppLog) { self.log = log }

    private struct Row {
        let bot: HandheldGrok
        let button: AXUIElement
    }

    private struct Chat {
        let window: AXUIElement
        let rows: [Row]
        let heading: String
        let owner: String?
        let details: AXUIElement
        let prompt: AXUIElement
        let draft: String
        let send: AXUIElement?
        let lines: [String]
        let occupied: Bool

        func shows(_ bot: HandheldGrok) -> Bool {
            heading == bot.title && owner == bot.title && rows.contains { $0.bot == bot }
        }
    }

    func read(key: String, replyTo id: UUID?, open: Bool) async -> [HandheldPMCard] {
        if let panel = HandheldPanel(rawValue: key) {
            return [await readPanel(panel, replyTo: id, open: open)]
        }
        guard let app = signedApp(), let current = chat(in: app, readMessages: id != nil) else { return [] }
        if key == HandheldGrok.list {
            return current.rows.prefix(64).map { $0.bot.invitation }
        }
        guard let row = current.rows.first(where: { $0.bot.key == key }) else { return [] }
        let bot = row.bot
        guard let id else { return [bot.invitation] } // Original single-Bot handheld.
        if current.shows(bot) { return [bot.reply(id, in: current.lines)] }
        guard open, !current.occupied,
              let selected = select(row, from: current, in: app, readMessages: true) else {
            return [bot.card("offline", "Check the chat", "Finish any draft on the Studio. Go back to Bots and tap Last reply to reopen this chat.")]
        }
        return [bot.reply(id, in: selected.lines)]
    }

    /// A sidebar click is asynchronous. During the transition the old heading and
    /// the new prompt can coexist. Require the personal Bot settings to agree too.
    private func select(_ row: Row, from current: Chat, in app: AXUIElement, readMessages: Bool) -> Chat? {
        guard unlocked else { return nil }
        if current.shows(row.bot) { return current }
        if current.heading != row.bot.title {
            guard AXUIElementPerformAction(row.button, kAXPressAction as CFString) == .success else { return nil }
        }
        var revealDetails = current.owner == nil
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            Thread.sleep(forTimeInterval: 0.08)
            guard unlocked else { return nil }
            guard let next = chat(in: app, readMessages: readMessages),
                  CFEqual(next.window, current.window), next.heading == row.bot.title else { continue }
            if next.shows(row.bot) { return next }
            if revealDetails, next.owner == nil, !next.occupied {
                revealDetails = false
                AXUIElementPerformAction(next.details, kAXPressAction as CFString)
            }
        } while ContinuousClock.now < deadline
        return nil
    }

    /// An AX press can time out after taking effect. The handset checks for the
    /// tagged echo in either case. Only a new question may press again.
    func send(key: String, id: UUID, text: String) async -> String {
        if let panel = HandheldPanel(rawValue: key) {
            return await sendPanel(panel, id: id, text: text)
        }
        return sendGrok(key: key, id: id, text: text)
    }

    private func sendGrok(key: String, id: UUID, text: String) -> String {
        guard let app = signedApp(), let current = chat(in: app, readMessages: false),
              let row = current.rows.first(where: { $0.bot.key == key }) else { return "changed" }
        guard !current.occupied else { return "draft" }
        guard let before = select(row, from: current, in: app, readMessages: false) else { return "changed" }
        guard !before.occupied else { return "draft" }
        let words = HandheldGrok.tag(id) + " " + text.replacingOccurrences(of: "\u{00A0}", with: " ")
        guard unlocked, draftText(before.prompt) == "",
              AXUIElementSetAttributeValue(before.prompt, kAXValueAttribute as CFString, words as CFString) == .success
        else { return "refused" }

        // Electron publishes text and Send in separate updates. Only repeat reads.
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            Thread.sleep(forTimeInterval: 0.06)
            guard let after = chat(in: app, readMessages: false), CFEqual(after.window, before.window),
                  CFEqual(after.prompt, before.prompt), after.shows(row.bot), unlocked else {
                log.info("R1 Grok: composer changed during review")
                return "changed"
            }
            guard after.draft == words, let button = after.send else { continue }
            guard draftText(after.prompt) == words, value(button, "AXDescription") == "Send message", unlocked else {
                return "changed"
            }
            let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
            return result == .success ? "checking" : "unconfirmed"
        } while ContinuousClock.now < deadline
        // No press was attempted. Clean up only our own unchanged draft.
        let matches = draftText(before.prompt) == words
        log.info("R1 Grok: no verified send control, draft matched \(matches)")
        if matches, unlocked {
            AXUIElementSetAttributeValue(before.prompt, kAXValueAttribute as CFString, "" as CFString)
        }
        return "refused"
    }

    var unlocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true && session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    private func signedApp() -> AXUIElement? {
        signedApp(bundle: bundle, team: "DCNK4UB866")
    }

    func signedApp(bundle: String, team: String) -> AXUIElement? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        guard apps.count == 1, let pid = apps.first?.processIdentifier, AXIsProcessTrusted() else { return nil }
        var code: SecCode?
        var requirement: SecRequirement?
        let signature = "anchor apple generic and identifier \"\(bundle)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code, SecRequirementCreateWithString(signature as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return AXUIElementCreateApplication(pid)
    }

    func attribute(_ node: AXUIElement, _ name: String) -> AnyObject? {
        AXUIElementSetMessagingTimeout(node, 0.35)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &result) == .success else { return nil }
        return result
    }

    func value(_ node: AXUIElement, _ name: String) -> String? { attribute(node, name) as? String }

    /// Electron's empty contenteditable can expose a terminal line break for its
    /// caret. Keep spaces and any actual draft intact. Also require the voice
    /// control and absence of a Send button before treating the box as empty.
    private func draftText(_ prompt: AXUIElement) -> String? {
        value(prompt, "AXValue")?.trimmingCharacters(in: .newlines.union(CharacterSet(charactersIn: "\u{200B}")))
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private func chat(in app: AXUIElement, readMessages: Bool) -> Chat? {
        guard let windows = attribute(app, "AXWindows") as? [AXUIElement], windows.count == 1,
              let window = windows.first, value(window, "AXTitle") == "Grok Bot" else { return nil }
        let deadline = ContinuousClock.now + .seconds(3)
        var count = 0
        var sidebar = false, composer = false, editableAvatar = false
        var heading: String?, owner: String?, details: AXUIElement?
        var rows: [Row] = []
        var blocked = false, voice = false
        var prompts: [AXUIElement] = [], buttons: [AXUIElement] = [], lines: [String] = []

        func walk(_ node: AXUIElement, _ depth: Int) -> Bool {
            count += 1
            guard depth < 40, count <= 6000, ContinuousClock.now < deadline,
                  let role = value(node, "AXRole") else { return false }
            switch role {
            case "AXSheet", "AXDialog": return false
            case "AXHeading":
                if details == nil { heading = value(node, "AXDescription") }
            case "AXTextField":
                if value(node, "AXDescription") == "Bot name" { owner = value(node, "AXValue") }
            case "AXButton", "AXPopUpButton":
                let label = value(node, "AXDescription")
                // Only the Bot buttons between these controls. Do not use row
                // previews, account menus or buttons inside message content.
                if role == "AXButton", let label, details == nil {
                    if label == "New Bot" { sidebar = true }
                    else if label == "Connect apps" { sidebar = false }
                    else if sidebar, let bot = HandheldGrok(sidebarLabel: label) {
                        rows.append(Row(bot: bot, button: node))
                    }
                }
                switch label {
                case "View conversation details": details = node
                case "Edit Bot avatar": editableAvatar = true
                case "Composer actions": composer = true
                case "Start voice chat": voice = true
                case "Send message":
                    if attribute(node, "AXEnabled") as? Bool == true { buttons.append(node) }
                case "Remove attachment", "Cancel reply", "Cancel edit", "Stop generating", "Stop response",
                     "Approve", "Deny", "Allow once": blocked = true
                default: break
                }
            case "AXTextArea":
                if value(node, "AXDescription") == "Prompt" { prompts.append(node) }
                return true
            case "AXStaticText":
                if readMessages, details != nil, prompts.isEmpty, let line = value(node, "AXValue"), !line.isEmpty {
                    lines.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return true
            default: break
            }
            for child in attribute(node, "AXChildren") as? [AXUIElement] ?? [] {
                if !walk(child, depth + 1) { return false }
            }
            return true
        }

        let complete = walk(window, 0)
        let names = Dictionary(grouping: rows, by: { $0.bot.title })
        rows.removeAll { names[$0.bot.title]?.count != 1 }
        guard complete, !sidebar, !rows.isEmpty, let heading, let details, composer,
              prompts.count == 1, let prompt = prompts.first, let draft = draftText(prompt),
              !draft.isEmpty || value(prompt, "AXPlaceholderValue") == "Message \(heading)" else {
            log.info("R1 Grok: chat unavailable, complete \(complete), rows \(rows.count), title \(heading != nil), details \(details != nil), composer \(composer), prompts \(prompts.count)")
            return nil
        }
        let occupied = blocked || !draft.isEmpty || !buttons.isEmpty || !voice
        if occupied && buttons.count != 1 {
            log.info("R1 Grok: busy, blocked \(blocked), draft \(!draft.isEmpty), voice \(voice), send \(buttons.count)")
        }
        return Chat(window: window, rows: rows, heading: heading, owner: editableAvatar ? owner : nil,
                    details: details, prompt: prompt, draft: draft,
                    send: !blocked && buttons.count == 1 ? buttons.first : nil, lines: lines, occupied: occupied)
    }
}
#endif
