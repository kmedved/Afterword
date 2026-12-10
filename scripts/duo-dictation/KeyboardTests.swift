import XCTest

final class KeyboardTests: XCTestCase {
    private struct Fixture: Decodable {
        let id: String
        let reference: String
        let seconds: Double
    }

    @MainActor
    func testDictateIntoAnotherApp() {
        runDictation(requireInKeyboard: false, sequence: ["quick-message"])
    }

    @MainActor
    func testAutomaticFromIdle() {
        guard prepareAutomatic() else { return }
        runDictation(requireInKeyboard: true, sequence: ["quick-message", "keyboard-long", "quick-message"])
        verifyLastDictationRow()
    }

    @MainActor
    func testSilenceInKeyboard() {
        guard prepareAutomatic() else { return }
        runDictation(requireInKeyboard: true, sequence: ["silence"])
    }

    @MainActor
    func testLivePreviewInKeyboard() {
        guard prepareAutomatic() else { return }
        guard setLivePreview(enabled: true) else { return }
        defer { _ = setLivePreview(enabled: false) }
        runDictation(requireInKeyboard: true, sequence: ["quick-message"])
    }

    /// Fast Local in the keyboard: picks the tier (the app downloads the model on the phone),
    /// then warm-up clips (Cohere Nano, the typing model and the cleanup model load) and the
    /// self-correction clip, graded against the cleaned sentence. Restores the tier after.
    @MainActor
    func testFastLocalInKeyboard() {
        guard prepareAutomatic() else { return }
        let fastLocal = "Fast Local (On-Device · ~3 ms)"
        guard let found = setCleanupTier(fastLocal) else { return }
        // A run stopped before its restore leaves Fast Local on; put back the default then.
        let previous = found == fastLocal ? "Rules Only (Fastest)" : found
        defer { _ = setCleanupTier(previous) }
        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        // SwiftUI reads the status row as one element ("Fast Local Model, Ready (On-Device)").
        let ready = settings.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS 'Ready (On-Device)'"
        )).firstMatch
        guard ready.waitForExistence(timeout: 240) else {
            XCTFail("The Fast Local model did not become ready in the app.")
            return
        }
        // Four warm-ups: Cohere Nano compiles after an install (about 27 s), and Fast Local loads
        // only after a dictation Nano transcribed, never while the microphone opens.
        runDictation(requireInKeyboard: true, sequence: [
            "quick-message", "quick-message", "quick-message", "quick-message", "fast-local-correction",
        ])
    }

    /// Fast Local + Live Word Preview concurrently in the keyboard: proves both features coexist
    /// with Cohere Nano and TypingLM inside the 177 MB extension limit without Jetsam.
    @MainActor
    func testFastLocalWithLivePreviewInKeyboard() {
        guard prepareAutomatic() else { return }
        guard setLivePreview(enabled: true) else { return }
        defer { _ = setLivePreview(enabled: false) }
        let fastLocal = "Fast Local (On-Device · ~3 ms)"
        guard let found = setCleanupTier(fastLocal) else { return }
        let previous = found == fastLocal ? "Rules Only (Fastest)" : found
        defer { _ = setCleanupTier(previous) }
        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        let ready = settings.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS 'Ready (On-Device)'"
        )).firstMatch
        guard ready.waitForExistence(timeout: 240) else {
            XCTFail("The Fast Local model did not become ready in the app.")
            return
        }
        runDictation(requireInKeyboard: true, sequence: [
            "quick-message", "quick-message", "quick-message", "quick-message", "fast-local-correction",
        ])
    }

    /// Live BYOK Gemini 3.5 Flash-Lite directly inside the keyboard extension via shared Keychain.
    /// Reads the temporary key from `AFTERWORD_TEST_GEMINI_KEY` (never logged or attached) and
    /// removes it in `defer` if this test saved it.
    @MainActor
    func testCloudGeminiInKeyboard() {
        guard prepareAutomatic() else { return }
        let cloudTier = "Cloud AI (Text-Only BYOK)"
        guard let found = setCleanupTier(cloudTier) else { return }
        let previous = found == cloudTier ? "Rules Only (Fastest)" : found
        defer { _ = setCleanupTier(previous) }

        let modelName = "Gemini 3.5 Flash-Lite (Fastest · Recommended)"
        guard setCloudModel(modelName) else { return }

        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        let savedBadge = settings.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS 'Google Gemini key saved in Keychain'"
        )).firstMatch
        var shouldRemoveKey = ProcessInfo.processInfo.environment["AFTERWORD_TEST_REMOVE_KEY_AFTER"] == "1"
        defer {
            if shouldRemoveKey {
                removeSavedCloudKey()
            }
        }
        if !savedBadge.waitForExistence(timeout: 2) {
            guard let key = ProcessInfo.processInfo.environment["AFTERWORD_TEST_GEMINI_KEY"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !key.isEmpty else {
                XCTFail("No Google Gemini key saved in Keychain and AFTERWORD_TEST_GEMINI_KEY is unset.")
                return
            }
            let field = settings.secureTextFields.firstMatch
            for _ in 0..<4 where !field.isHittable { settings.swipeUp() }
            guard field.waitForExistence(timeout: 4), field.isHittable else {
                XCTFail("The Google Gemini key SecureField did not appear.")
                return
            }
            field.tap()
            field.typeText(key)
            let saveButton = settings.buttons["Save"].firstMatch
            guard saveButton.waitForExistence(timeout: 4) else {
                XCTFail("The Save button for the Google Gemini key did not appear.")
                return
            }
            saveButton.tap()
            guard savedBadge.waitForExistence(timeout: 6) else {
                XCTFail("The Google Gemini key did not report saved in Keychain.")
                return
            }
            shouldRemoveKey = true
        }
        runDictation(
            requireInKeyboard: true,
            sequence: ["quick-message", "fast-local-correction"],
            grading: .semanticCleanup
        )
    }

    /// Live Apple Foundation Models XPC directly inside the keyboard extension.
    /// Captures the real on-device outcome (applied, unavailable, failed, or timedOut) cleanly
    /// without crashing and restores the previous cleanup tier afterward.
    @MainActor
    func testAppleFMInKeyboard() {
        guard prepareAutomatic() else { return }
        let fmTier = "Apple Foundation Models (On-Device)"
        guard let found = setCleanupTier(fmTier) else { return }
        let previous = found == fmTier ? "Rules Only (Fastest)" : found
        defer { _ = setCleanupTier(previous) }

        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        let statusRow = settings.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH 'Apple Intelligence'"
        )).firstMatch
        if statusRow.waitForExistence(timeout: 3) {
            let attachment = XCTAttachment(string: "Host App Apple Intelligence row: \(statusRow.label)")
            attachment.name = "Apple Intelligence status"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        runDictation(
            requireInKeyboard: true,
            sequence: ["quick-message", "fast-local-correction"],
            grading: .observeCleanup
        )
    }

    @MainActor
    private func setCloudModel(_ option: String) -> Bool {
        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        let picker = settings.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Cloud Model'")).firstMatch
        for _ in 0..<4 where !picker.isHittable { settings.swipeUp() }
        guard picker.waitForExistence(timeout: 4), picker.isHittable else {
            XCTFail("The Cloud Model picker did not appear.")
            return false
        }
        let current = picker.label.components(separatedBy: ", ").dropFirst().joined(separator: ", ")
        if current == option { return true }
        picker.tap()
        let choice = settings.buttons[option].firstMatch
        guard choice.waitForExistence(timeout: 4) else {
            XCTFail("Cloud Model has no option \(option).")
            return false
        }
        choice.tap()
        return true
    }

    @MainActor
    private func removeSavedCloudKey() {
        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        settings.activate()
        guard settings.navigationBars["Keyboard"].waitForExistence(timeout: 5) else { return }
        let remove = settings.buttons["Remove"].firstMatch
        for _ in 0..<2 where !remove.isHittable { settings.swipeDown() }
        for _ in 0..<6 where !remove.isHittable { settings.swipeUp() }
        guard remove.waitForExistence(timeout: 4), remove.isHittable else { return }
        remove.tap()
        _ = remove.waitForNonExistence(timeout: 5)
    }

    /// Picks `option` in Text Cleanup; returns the option it replaced, or nil after a failure.
    @MainActor
    private func setCleanupTier(_ option: String) -> String? {
        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        settings.activate()
        guard settings.navigationBars["Keyboard"].waitForExistence(timeout: 5) else {
            XCTFail("The Afterword keyboard settings did not open for the cleanup tier.")
            return nil
        }
        let picker = settings.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Text Cleanup'")).firstMatch
        for _ in 0..<2 where !picker.isHittable { settings.swipeDown() }
        for _ in 0..<6 where !picker.isHittable { settings.swipeUp() }
        guard picker.waitForExistence(timeout: 4), picker.isHittable else {
            XCTFail("The Text Cleanup picker did not appear.")
            return nil
        }
        let current = picker.label.components(separatedBy: ", ").dropFirst().joined(separator: ", ")
        if current == option { return current }
        picker.tap()
        let choice = settings.buttons[option].firstMatch
        guard choice.waitForExistence(timeout: 4) else {
            XCTFail("Text Cleanup has no option \(option).")
            return nil
        }
        choice.tap()
        return current.isEmpty ? "Rules Only (Fastest)" : current
    }

    @MainActor
    private func prepareAutomatic() -> Bool {
        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        settings.activate()
        guard settings.navigationBars["Keyboard"].waitForExistence(timeout: 5) else {
            XCTFail("The Afterword keyboard settings did not open.")
            return false
        }
        let captureMode = settings.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS 'Automatic (In-Keyboard)'"
        )).firstMatch
        for _ in 0..<2 where !captureMode.exists { settings.swipeDown() }
        for _ in 0..<3 where !captureMode.exists { settings.swipeUp() }
        guard captureMode.exists else {
            XCTFail("Capture Mode was not set to Automatic (In-Keyboard).")
            return false
        }
        // In the polished UI, warm session controls live under "Advanced & Warm Session" and
        // auto-expand whenever a warm session is active; stop any active session if visible.
        let stop = settings.buttons["Stop"].firstMatch
        if stop.exists && stop.isHittable {
            let ready = settings.descendants(matching: .any).matching(NSPredicate(
                format: "label BEGINSWITH 'Warm session: Warm'"
            )).firstMatch
            guard ready.exists else {
                XCTFail("The warm session is busy.")
                return false
            }
            stop.tap()
            guard stop.waitForNonExistence(timeout: 5) else {
                XCTFail("The warm session was still active.")
                return false
            }
        }
        return true
    }

    @MainActor
    private func setLivePreview(enabled: Bool) -> Bool {
        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        settings.activate()
        guard settings.navigationBars["Keyboard"].waitForExistence(timeout: 5) else {
            XCTFail("The Afterword keyboard settings did not open for live preview toggle.")
            return false
        }
        let toggle = settings.switches["Live preview while dictating"].firstMatch
        for _ in 0..<2 where !toggle.isHittable { settings.swipeDown() }
        for _ in 0..<4 where !toggle.isHittable { settings.swipeUp() }
        guard toggle.waitForExistence(timeout: 4) else {
            XCTFail("The 'Live preview while dictating' switch did not appear.")
            return false
        }
        let isOn = (toggle.value as? String) == "1"
        if isOn != enabled {
            // In SwiftUI Form on iOS, tapping the center of a Toggle row hits the text label;
            // tap the trailing UISwitch control directly.
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let target = enabled ? "1" : "0"
            let switched = NSPredicate(format: "value == %@", target)
            let wait = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: switched, object: toggle)], timeout: 4)
            guard wait == .completed else {
                XCTFail("The 'Live preview while dictating' switch did not change to \(target).")
                return false
            }
        }
        return true
    }

    @MainActor
    private func verifyLastDictationRow() {
        let settings = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
        settings.activate()
        guard settings.navigationBars["Keyboard"].waitForExistence(timeout: 5) else {
            XCTFail("Could not return to Afterword keyboard settings to check Last dictation.")
            return
        }
        let row = settings.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS 'Last dictation'"
        )).firstMatch
        for _ in 0..<2 where !row.isHittable { settings.swipeDown() }
        for _ in 0..<4 where !row.isHittable { settings.swipeUp() }
        guard row.waitForExistence(timeout: 4) else {
            XCTFail("The 'Last dictation' row did not appear in Keyboard Settings.")
            return
        }
        let summary = row.label
        let attachment = XCTAttachment(string: "Last dictation row: \(summary)")
        attachment.name = "Last dictation UI"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(
            summary.contains("Cohere Nano"),
            "Expected Last dictation row to mention Cohere Nano, got: \(summary)"
        )
    }

    private enum GradingMode {
        /// Exact word equality (or <= 3% WER on `keyboard-long`).
        case exact
        /// Semantic verification for live LLM cleanup (allows minor contraction/wording polish while
        /// proving self-correction actually resolved).
        case semanticCleanup
        /// Observation mode (verifies non-empty insertion, 0 background transitions, no crash;
        /// `keyboard.log` carries the exact cleanup engine verdict).
        case observeCleanup
    }

    @MainActor
    private func runDictation(
        requireInKeyboard: Bool,
        sequence: [String],
        grading: GradingMode = .exact
    ) {
        let app = XCUIApplication()
        app.launch()
        let field = app.textFields["fixture-input"]
        guard field.waitForExistence(timeout: 5) else { return fail("The fixture input did not appear.", in: app) }
        field.tap()

        // Apple's built-in keyboard also labels its mic button "Dictate" with identifier "dictation";
        // exclude it so the harness switches to Afterword whenever iOS reverted to the system keyboard.
        let dictate = app.buttons.matching(NSPredicate(
            format: "(label == 'Dictate' AND identifier != 'dictation') OR label == 'Open Afterword to dictate'"
        )).firstMatch
        let cancel = app.buttons["Cancel dictation"].firstMatch
        if !dictate.waitForExistence(timeout: 3), !cancel.exists {
            let globe = app.buttons.matching(NSPredicate(
                format: "label == 'Next keyboard' OR label == 'Switch Keyboard'"
            )).firstMatch
            guard globe.exists else { return fail("The keyboard chooser is unavailable.", in: app) }
            if let location = keyboardCoordinate(globe, in: app) {
                location.press(forDuration: 1)
            } else {
                globe.press(forDuration: 1)
            }
            let afterword = app.descendants(matching: .any).matching(NSPredicate(
                format: "label == 'Afterword'"
            )).firstMatch
            guard afterword.waitForExistence(timeout: 4) else {
                return fail("Afterword did not appear in the keyboard chooser.", in: app)
            }
            afterword.tap()
        }
        guard !cancel.exists else { return fail("A dictation was already active before the fixture.", in: app) }

        let fixtures: [Fixture]
        do {
            let index = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "index", withExtension: "json"))
            fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: index))
        } catch {
            return fail("Could not read the test fixtures. \(error.localizedDescription)", in: app)
        }
        for (index, id) in sequence.enumerated() {
            guard let fixture = fixtures.first(where: { $0.id == id }) else {
                return fail("Missing fixture \(id).", in: app)
            }
            if index > 0 {
                app.buttons["fixture-clear"].tap()
                guard text(in: field).isEmpty else { return fail("The fixture field did not clear.", in: app) }
            }
            if index == 2 {
                field.typeText("Draft ")
                guard words(text(in: field)) == ["draft"] else {
                    return fail("Typing did not reach the fixture field.", in: app)
                }
            }
            guard record(fixture, index: index + 1, requireInKeyboard: requireInKeyboard, grading: grading,
                         app: app, field: field, dictate: dictate, cancel: cancel) else { return }
        }
    }

    @MainActor
    private func record(
        _ fixture: Fixture, index: Int, requireInKeyboard: Bool, grading: GradingMode, app: XCUIApplication,
        field: XCUIElement, dictate: XCUIElement, cancel: XCUIElement
    ) -> Bool {
        let prefix = text(in: field)
        guard dictate.waitForExistence(timeout: 5) else {
            fail("The Afterword Dictate key did not appear.", in: app)
            return false
        }

        let initialRoute = dictate.label
        if requireInKeyboard && initialRoute != "Dictate" {
            fail("Automatic offered to open Afterword with the warm session off.", in: app)
            return false
        }
        defer { if app.state == .runningForeground, cancel.exists { tapKeyboardKey(cancel, in: app) } }
        tapKeyboardKey(dictate, in: app)
        if initialRoute == "Open Afterword to dictate" {
            let afterword = XCUIApplication(bundleIdentifier: "com.kmedved.afterword")
            guard afterword.wait(for: .runningForeground, timeout: 8) else {
                fail("The warm-session handoff did not open Afterword.", in: app)
                return false
            }
            let microphonePrompt = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                .alerts.matching(identifier: "kTCCServiceMicrophone-alert").firstMatch
            if microphonePrompt.waitForExistence(timeout: 3), microphonePrompt.label.contains("Afterword") {
                microphonePrompt.buttons.matching(identifier: "kTCCServiceMicrophone-allow-button").firstMatch.tap()
            }
            app.activate()
            if !app.buttons["Cancel dictation"].exists { field.tap() }
        }
        let done = app.buttons["Done"].firstMatch
        guard cancel.waitForExistence(timeout: 8), done.waitForExistence(timeout: 8), done.isEnabled else {
            fail("The Afterword dictation panel did not reach recording.", in: app)
            return false
        }

        app.buttons["play-\(fixture.id)"].tap()
        let playback = app.staticTexts["fixture-playback"]
        let completedLabel = "Finished \(fixture.id) #\(index) via Speaker,"
        let playbackFinished = NSPredicate(format: "label BEGINSWITH %@", completedLabel)
        let result = XCTWaiter.wait(
            for: [XCTNSPredicateExpectation(predicate: playbackFinished, object: playback)], timeout: fixture.seconds + 10
        )
        guard result == .completed else {
            fail("Speaker playback did not complete. \(playback.label)", in: app)
            return false
        }

        let finished = ProcessInfo.processInfo.systemUptime
        tapKeyboardKey(done, in: app)
        if fixture.id == "silence" {
            let notice = app.staticTexts["No speech heard"].firstMatch
            guard notice.waitForExistence(timeout: 5) else {
                fail("The keyboard did not report silence.", in: app)
                return false
            }
            XCTAssertEqual(text(in: field), prefix)
            XCTAssertEqual(app.state, .runningForeground)
            XCTAssertEqual(app.staticTexts["fixture-backgrounds"].label, "Background transitions 0")
            return true
        }
        let inserted = NSPredicate { _, _ in
            guard let value = field.value as? String else { return false }
            return !value.isEmpty && value != "Fixture input" && value != prefix
        }
        let insertion = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: inserted, object: field)], timeout: 15)
        guard insertion == .completed else {
            fail("No text appeared after \(fixture.id). \(playback.label)", in: app)
            return false
        }

        let elapsedMs = (ProcessInfo.processInfo.systemUptime - finished) * 1_000
        guard cancel.waitForNonExistence(timeout: 5) else {
            fail("The dictation panel did not close after \(fixture.id).", in: app)
            return false
        }
        let output = text(in: field)
        let reference = prefix.isEmpty ? fixture.reference : "\(prefix) \(fixture.reference)"
        let actualWords = words(output)
        let expectedWords = words(reference)
        let edits = wordEditDistance(expectedWords, actualWords)
        let wer = expectedWords.isEmpty ? 0.0 : Double(edits) / Double(expectedWords.count)
        let attachment = XCTAttachment(string: "Initial route: \(initialRoute)\n\(playback.label)\nReference: \(reference)\nField: \(output)\nWER: \(String(format: "%.2f%%", wer * 100)) (\(edits)/\(expectedWords.count))\nStop to observed insertion: \(Int(elapsedMs)) ms")
        attachment.name = "Keyboard fixture \(index) \(fixture.id)"
        attachment.lifetime = .keepAlways
        add(attachment)
        if fixture.id == "keyboard-long" {
            // Long clips route to Apple Speech; grade by strict WER (<= 3%) and single-insertion length bounds.
            XCTAssertLessThanOrEqual(
                wer, 0.03,
                "Long-clip WER \(String(format: "%.2f%%", wer * 100)) (\(edits)/\(expectedWords.count)) exceeded 3.0%"
            )
            XCTAssertGreaterThan(actualWords.count, expectedWords.count * 8 / 10)
            XCTAssertLessThan(actualWords.count, expectedWords.count * 12 / 10)
        } else if grading == .semanticCleanup {
            if fixture.id == "fast-local-correction" {
                XCTAssertTrue(actualWords.contains("maya"), "Expected 'maya' in cleaned output: \(output)")
                XCTAssertTrue(actualWords.contains("wednesday"), "Expected 'wednesday' in cleaned output: \(output)")
                XCTAssertTrue(actualWords.contains("blue") && actualWords.contains("folder"), "Expected 'blue folder' in cleaned output: \(output)")
                XCTAssertFalse(actualWords.contains("tuesday"), "Self-correction did not remove 'tuesday': \(output)")
                XCTAssertFalse(actualWords.contains("actually"), "Self-correction did not remove 'actually': \(output)")
            } else {
                XCTAssertLessThanOrEqual(
                    wer, 0.25,
                    "Cloud cleanup prose WER \(String(format: "%.2f%%", wer * 100)) exceeded 25% (\(output))"
                )
            }
        } else if grading == .observeCleanup {
            XCTAssertFalse(actualWords.isEmpty, "Expected non-empty insertion for \(fixture.id)")
        } else {
            XCTAssertEqual(actualWords, expectedWords)
        }
        XCTAssertEqual(app.state, .runningForeground)
        if requireInKeyboard {
            XCTAssertEqual(app.staticTexts["fixture-backgrounds"].label, "Background transitions 0")
        }
        // A recognition mismatch still leaves the field ready for the next fixture.
        return true
    }

    @MainActor
    private func text(in field: XCUIElement) -> String {
        guard let text = field.value as? String, text != "Fixture input" else { return "" }
        return text
    }

    private func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private func wordEditDistance(_ reference: [String], _ hypothesis: [String]) -> Int {
        if reference.isEmpty { return hypothesis.count }
        if hypothesis.isEmpty { return reference.count }
        var prev = Array(0...hypothesis.count)
        var curr = [Int](repeating: 0, count: hypothesis.count + 1)
        for i in 1...reference.count {
            curr[0] = i
            for j in 1...hypothesis.count {
                let cost = reference[i - 1] == hypothesis[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[hypothesis.count]
    }

    @MainActor
    private func tapKeyboardKey(_ key: XCUIElement, in app: XCUIApplication) {
        if let location = keyboardCoordinate(key, in: app) {
            location.tap()
        } else {
            key.tap()
        }
    }

    @MainActor
    private func keyboardCoordinate(_ key: XCUIElement, in app: XCUIApplication) -> XCUICoordinate? {
        let inputView = app.otherElements["inputView"].firstMatch
        guard inputView.exists else { return nil }
        // On the unfolded Duo, XCTest reports extension controls in the remote view's coordinates.
        let frame = inputView.frame
        let keyFrame = key.frame
        let center = CGPoint(x: keyFrame.midX, y: keyFrame.midY)
        guard CGRect(origin: .zero, size: frame.size).contains(center), !frame.contains(center) else { return nil }
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: frame.minX + center.x - app.frame.minX,
            dy: frame.minY + center.y - app.frame.minY
        ))
    }

    @MainActor
    private func fail(_ message: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(string: app.debugDescription)
        attachment.name = "Fixture accessibility tree"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTFail(message)
    }
}
