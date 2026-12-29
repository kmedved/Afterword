#if os(macOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import AppKit
import ApplicationServices
import Security

/// The signed-in personal desktop Bot. Never redirects keyboard focus, switches
/// conversations, uses the pasteboard, accepts an approval or starts a voice call.
/// Accessibility calls run serially off the dictation and UI threads.
actor MacHandheldGrok {
    private let bundle = "com.anysphere.sand"
    private let log: AppLog

    init(log: AppLog) { self.log = log }

    private struct Chat {
        let window: AXUIElement
        let prompt: AXUIElement
        let draft: String
        let send: AXUIElement?
        let lines: [String]
        let occupied: Bool
    }

    func read(replyTo id: UUID?) -> HandheldPMCard {
        guard let app = signedApp() else {
            return HandheldGrok.card("offline", "Open Grok Bot", "Open Grok Bot on the Studio and choose the main Bot. Then tap Refresh.")
        }
        guard let chat = chat(in: app, readMessages: id != nil) else {
            return HandheldGrok.card("offline", "Check the main chat", "On the Studio, select the main Grok Bot and close any dialogs. Tap Refresh.")
        }
        // The first read can arrive while the Electron editor is still clearing.
        // Delivery belongs to the tagged turn and never depends on the next draft.
        if let id { return HandheldGrok.reply(id, in: chat.lines) }
        guard !chat.occupied else {
            return HandheldGrok.card("offline", "Chat in use", "Finish the draft or pending action in Grok Bot on the Studio. Tap Refresh.")
        }
        return HandheldGrok.card("ready", "Main Bot connected",
            "Hold the gray button and ask a question. Release to review, then tap Send to Grok.", greeting: true)
    }

    /// An AX press can time out after taking effect. The handset checks for the
    /// tagged echo in either case. Only a new, reviewed question may press again.
    func send(id: UUID, text: String) -> String {
        guard let app = signedApp(), let before = chat(in: app, readMessages: false) else { return "changed" }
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
                  CFEqual(after.prompt, before.prompt), unlocked else {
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

    private var unlocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true && session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    private func signedApp() -> AXUIElement? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
        guard apps.count == 1, let pid = apps.first?.processIdentifier, AXIsProcessTrusted() else { return nil }
        var code: SecCode?
        var requirement: SecRequirement?
        let signature = "anchor apple generic and identifier \"\(bundle)\" and certificate leaf[subject.OU] = \"DCNK4UB866\""
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code, SecRequirementCreateWithString(signature as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        return AXUIElementCreateApplication(pid)
    }

    private func attribute(_ node: AXUIElement, _ name: String) -> AnyObject? {
        AXUIElementSetMessagingTimeout(node, 0.35)
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &result) == .success else { return nil }
        return result
    }

    private func value(_ node: AXUIElement, _ name: String) -> String? { attribute(node, name) as? String }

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
        var main = false, heading = false, details = false, composer = false
        var blocked = false, voice = false
        var prompts: [AXUIElement] = [], buttons: [AXUIElement] = [], lines: [String] = []

        func walk(_ node: AXUIElement, _ depth: Int) -> Bool {
            count += 1
            guard depth < 40, count <= 6000, ContinuousClock.now < deadline,
                  let role = value(node, "AXRole") else { return false }
            switch role {
            case "AXSheet", "AXDialog": return false
            case "AXHeading":
                if value(node, "AXDescription") == "Grok Bot" { heading = true }
            case "AXButton", "AXPopUpButton":
                switch value(node, "AXDescription") {
                case "Grok Bot, Main Bot", "Grok Bot, Main Bot, Unread activity": main = true
                case "View conversation details": details = true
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
                if readMessages, details, prompts.isEmpty, let line = value(node, "AXValue"), !line.isEmpty {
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
        guard complete, main, heading, details, composer, prompts.count == 1, let prompt = prompts.first,
              let draft = draftText(prompt),
              !draft.isEmpty || value(prompt, "AXPlaceholderValue") == "Message Grok Bot" else {
            log.info("R1 Grok: chat unavailable, complete \(complete), main \(main), title \(heading), details \(details), composer \(composer), prompts \(prompts.count)")
            return nil
        }
        let occupied = blocked || !draft.isEmpty || !buttons.isEmpty || !voice
        if occupied && buttons.count != 1 {
            log.info("R1 Grok: busy, blocked \(blocked), draft \(!draft.isEmpty), voice \(voice), send \(buttons.count)")
        }
        return Chat(window: window, prompt: prompt, draft: draft,
                    send: !blocked && buttons.count == 1 ? buttons.first : nil, lines: lines, occupied: occupied)
    }
}
#endif
