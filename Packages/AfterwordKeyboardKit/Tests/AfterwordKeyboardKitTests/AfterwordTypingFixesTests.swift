import AVFoundation
import AfterwordCore
import Foundation
import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// Regression and behavior tests for Afterword's typing, layout, touch, and local diagnostic
/// upgrades on top of Hex `25604a4d`.
@MainActor
final class AfterwordTypingFixesTests: XCTestCase {
    private func makeEngine(width: CGFloat = 402) throws -> (AutocorrectEngine, TypingDecoderModel, TypingDecoder.Keys) {
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: width)))
        let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: nil))
        ac.decoder = TypingDecoder(model: model)
        ac.decoderKeys = keys
        return (ac, model, keys)
    }

    // MARK: - Short-Word Diagonal & UITextChecker Fallbacks (`bepow`, `bpow`, `pelow`)

    func testBepowCenteredAndShiftedDiagonalAutoCorrectsToBelow() throws {
        let (ac, _, keys) = try makeEngine()
        // 1. Centered taps on "bepow" (p<->l diagonal at ~8.88 nats)
        ac.decoderTaps = "bepow".compactMap { keys.centres[$0] }
        let centeredFix = ac.replacementOnSpace(
            beforeInput: "I was trying to type out bepow",
            field: .text,
            autocorrectionType: .default
        )
        XCTAssertEqual(centeredFix?.replacement, "below")

        // 2. Tap on 'p' shifted +2 pt right and -2 pt up (pushes p->l > 9.0 nats, formerly pruned!)
        let shiftedTaps: [CGPoint] = try "bepow".map { ch in
            let pt = try XCTUnwrap(keys.centres[ch])
            return ch == "p" ? CGPoint(x: pt.x + 2, y: pt.y - 2) : pt
        }
        ac.decoderTaps = shiftedTaps
        let shiftedFix = ac.replacementOnSpace(
            beforeInput: "look bepow",
            field: .text,
            autocorrectionType: .default
        )
        XCTAssertEqual(shiftedFix?.replacement, "below")
    }

    func testPelowAndBpowRecoverViaDiagonalAndSpellFallbacks() throws {
        let (ac, _, keys) = try makeEngine()
        // "pelow" -> "below" (same-length non-adjacent substitution via guarded UITextChecker fallback)
        ac.decoderTaps = "pelow".compactMap { keys.centres[$0] }
        let pelowFix = ac.replacementOnSpace(beforeInput: "see pelow", field: .text, autocorrectionType: .default)
        XCTAssertEqual(pelowFix?.replacement, "below")

        // "bpow" -> "blow" (diagonal p->l single substitution)
        ac.decoderTaps = "bpow".compactMap { keys.centres[$0] }
        let bpowFix = ac.replacementOnSpace(beforeInput: "the wind will bpow", field: .text, autocorrectionType: .default)
        XCTAssertEqual(bpowFix?.replacement, "blow")

        // Same-length 5–7 letter misspellings formerly blocked by spellingFixLength == 8
        for (prefix, typed, want) in [("that is ", "wierd", "weird"), ("my ", "freind", "friend"), ("did ", "recieve", "receive")] {
            ac.decoderTaps = typed.compactMap { keys.centres[$0] }
            let fix = ac.replacementOnSpace(beforeInput: prefix + typed, field: .text, autocorrectionType: .default)
            XCTAssertEqual(fix?.replacement, want, "Expected '\(typed)' -> '\(want)'")
        }
    }

    // MARK: - Guarded Exact 2-Word Missed-Space Recovery & Compound Protection

    func testEverydayTwoWordMissedSpacesAutoSplitAndCompoundsStayLiteral() throws {
        let (ac, _, keys) = try makeEngine()
        let shouldAutoSplit: [(prefix: String, typed: String, want: String)] = [
            ("it ", "missedspace", "missed space"),
            ("please ", "sendemail", "send email"),
            ("one ", "quickquestion", "quick question"),
            ("catching ", "moreerrors", "more errors"),
            ("it is ", "notcatching", "not catching"),
            ("share ", "meetingnotes", "meeting notes"),
            ("say ", "goodmorning", "good morning"),
        ]
        for item in shouldAutoSplit {
            ac.decoderTaps = item.typed.compactMap { keys.centres[$0] }
            let fix = ac.replacementOnSpace(
                beforeInput: item.prefix + item.typed,
                field: .text,
                autocorrectionType: .default
            )
            XCTAssertEqual(fix?.replacement, item.want, "Expected '\(item.typed)' to auto-split into '\(item.want)'")
        }

        // Content-noun pairs between 22.0 and 24.5 nats are safely offered #1 in the suggestion strip
        // (never silently ignored, while avoiding aggressive auto-splits of rare novel compounds).
        let shouldOfferInStrip: [(prefix: String, typed: String, want: String)] = [
            ("there are ", "typingerrors", "typing errors"),
            ("the ", "applekeyboard", "apple keyboard"),
            ("get ", "lunchtomorrow", "lunch tomorrow"),
        ]
        for item in shouldOfferInStrip {
            ac.decoderTaps = item.typed.compactMap { keys.centres[$0] }
            let before = item.prefix + item.typed
            let suggestions = ac.suggestions(beforeInput: before, field: .text, autocorrectionType: .default)
            XCTAssertTrue(
                suggestions.contains(where: { $0.replacement.lowercased() == item.want }),
                "Expected '\(item.typed)' to offer '\(item.want)' in strip (got \(suggestions.map(\.replacement)))"
            )
        }

        let mustStayLiteral = [
            "backpressure", "checksum", "cronjob", "lockfile", "spinlock",
            "subagent", "webhook", "worktree", "lowkey", "onedrive",
            "icloud", "makefile", "lightroom", "robinhood", "todos",
            "afterword", "dockerfile", "staticlib", "tsconfig", "duckdb",
            "oxlint", "vitest", "nextest", "rustup", "xcodegen",
        ]
        for token in mustStayLiteral {
            ac.decoderTaps = token.compactMap { keys.centres[$0] }
            let fix = ac.replacementOnSpace(
                beforeInput: "use " + token,
                field: .text,
                autocorrectionType: .default
            )
            // Proper-noun capitalization (`Dockerfile`, `Lightroom`) is allowed; splitting or
            // rewriting into different letters is strictly forbidden.
            if let rep = fix?.replacement {
                XCTAssertEqual(rep.lowercased(), token, "Compound/brand/dev token '\(token)' must NOT be split or rewritten (got '\(rep)')")
            }
        }
    }

    func testNaturalAdjacentPairSplitRecallAcrossPolicyCorpus() throws {
        struct Item: Decodable { let expected: String }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("TypingPolicySuites", isDirectory: true)
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: 402)))
        let checker = SystemTextChecker()

        var pairs: [(prev: String?, left: String, right: String)] = []
        var seen = Set<String>()
        for suite in ["false-correction-traps-en", "missed-space-en", "contested-context-en"] {
            let text = try String(contentsOf: folder.appendingPathComponent(suite + ".jsonl"), encoding: .utf8)
            for line in text.split(separator: "\n") {
                let item = try JSONDecoder().decode(Item.self, from: Data(line.utf8))
                let words = item.expected.split(separator: " ").map(String.init)
                for i in 0..<(words.count - 1) {
                    let a = words[i].lowercased()
                    let b = words[i + 1].lowercased()
                    guard a.count >= 2, b.count >= 2, (a + b).count >= 6,
                          a.allSatisfy(\.isASCII), b.allSatisfy(\.isASCII),
                          a.allSatisfy(\.isLetter), b.allSatisfy(\.isLetter),
                          model.index(of: a) != nil, model.index(of: b) != nil,
                          model.index(of: a + b) == nil, !checker.isWordValid(a + b),
                          !TypingDecoder.afterwordCompoundAllowlist.contains(a + b) else { continue }
                    let prev = i > 0 ? words[i - 1].lowercased() : nil
                    let key = "\(prev ?? "")|\(a)|\(b)"
                    if seen.insert(key).inserted {
                        pairs.append((prev, a, b))
                    }
                }
            }
        }
        let decoder = TypingDecoder(model: model)
        var autoSplit = 0
        var stripOffered = 0
        for p in pairs {
            let joined = p.left + p.right
            let want = p.left + " " + p.right
            let taps = joined.compactMap { keys.centres[$0] }
            guard taps.count == joined.count,
                  let decision = decoder.decide(taps: taps, typed: joined, previous: p.prev, literalIsValid: false, keys: keys) else {
                continue
            }
            if decision.replacement?.lowercased() == want { autoSplit += 1 }
            if decision.readings.contains(where: { $0.text.lowercased() == want }) { stripOffered += 1 }
        }
        let autoPct = 100.0 * Double(autoSplit) / Double(max(1, pairs.count))
        let stripPct = 100.0 * Double(stripOffered) / Double(max(1, pairs.count))
        print(String(format: "AFTERWORD-NATURAL-PAIRS total=%d auto=%d (%.1f%%) strip=%d (%.1f%%)", pairs.count, autoSplit, autoPct, stripOffered, stripPct))
        // Baseline before Afterword exact 2-word split recovery was ~48% auto / ~58% strip.
        XCTAssertGreaterThan(autoPct, 62.0, "Natural adjacent-pair auto-split recall should improve significantly above 48% baseline")
        XCTAssertGreaterThan(stripPct, 82.0, "Natural adjacent-pair strip recall should exceed 82%")
    }

    // MARK: - Duo Unfolded Metrics (#3764), Split Spacebar Gap Hit Frame, & Lift-Time Slide-to-Space

    func testDuoUnfoldedMetricsMatchHexPR3764() {
        let tall = KeyboardLayout(width: 669, orientation: .portrait, posture: .unfoldedTall)
        XCTAssertEqual(tall.metrics.keyHeight, 49.6, accuracy: 0.01)
        XCTAssertEqual(tall.metrics.rowGap, 14.1, accuracy: 0.01)
        XCTAssertEqual(tall.metrics.gap, 9.0, accuracy: 0.01)
        XCTAssertEqual(tall.metrics.keysBottom, 3.3, accuracy: 0.01)

        let wide = KeyboardLayout(width: 951, orientation: .portrait, posture: .unfoldedWide)
        XCTAssertTrue(wide.isSplit)
        XCTAssertEqual(wide.metrics.keyHeight, 41.7, accuracy: 0.01)
        XCTAssertEqual(wide.metrics.rowGap, 13.4, accuracy: 0.01)
        XCTAssertEqual(wide.metrics.keysBottom, 4.0, accuracy: 0.01)
    }

    func testSplitDuoSpacebarsOwnGapHitFrameOnBothHalves() throws {
        let wide = KeyboardLayout(width: 951, orientation: .portrait, posture: .unfoldedWide)
        XCTAssertTrue(wide.isSplit)
        let spaceKeys = wide.keys.filter { $0.kind == .space }
        XCTAssertEqual(spaceKeys.count, 2, "Split Duo keyboard must have left and right spacebars")
        for space in spaceKeys {
            let gap = try XCTUnwrap(space.gapHitFrame, "Each split spacebar must claim the row gap above it")
            XCTAssertGreaterThan(gap.height, 0)
            let probe = CGPoint(x: gap.midX, y: gap.midY)
            XCTAssertEqual(wide.hitTest(probe)?.kind, .space, "Tap in gap above split spacebar must hit Space")
        }
    }

    func testFastRowTwoSlideToSpaceWithoutIntermediateMoveCommitsSpace() throws {
        let buffer = KeyboardTextBuffer()
        let dictation = KeyboardDictationModel()
        dictation.hasFullAccess = true
        let host = AfterwordKeyboardHost(buffer: buffer, model: dictation)
        host.prepareForField()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: max(host.preferredHeight, 260)))
        host.view.frame = window.bounds
        window.addSubview(host.view)
        window.makeKeyAndVisible()
        host.keyboardDidAppear()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }

        let engine = host.keyboard.engine
        engine.autoCapitalizes = false
        let plane = host.keyboard.plane
        let bFrame = try XCTUnwrap(engine.layout.key(.character("b"))?.frame)
        let spaceFrame = try XCTUnwrap(engine.layout.key(.space)?.frame)

        // Type "hi" first so a space is unmistakable.
        for (idx, ch) in ["h", "i"].enumerated() {
            let f = try XCTUnwrap(engine.layout.key(.character(ch))?.frame)
            let pt = CGPoint(x: f.midX, y: f.midY)
            plane.began(id: idx + 1, sample: KeyTouchSample(point: pt, timestamp: Double(idx) * 0.05))
            plane.ended(id: idx + 1, sample: KeyTouchSample(point: pt, timestamp: Double(idx) * 0.05 + 0.02))
        }
        // Fast thumb gesture: touches down on bottom-row 'b', lifts inside Space with ZERO moved events.
        let down = CGPoint(x: bFrame.midX, y: bFrame.maxY - 2)
        let up = CGPoint(x: bFrame.midX, y: spaceFrame.midY)
        plane.began(id: 99, sample: KeyTouchSample(point: down, timestamp: 0.20))
        plane.ended(id: 99, sample: KeyTouchSample(point: up, timestamp: 0.24))

        XCTAssertEqual(buffer.text, "hi ", "Fast b->Space lift without touchesMoved must commit Space, not 'b'")
    }

    // MARK: - Opt-In Local Diagnostic Capture & Runtime Model Telemetry

    func testDiagnosticCapturePrivacyFirewallExpiryAndWAVRing() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("diag-capture-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "AfterwordDiagTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let capture = KeyboardDiagnosticCapture(rootDirectory: scratch, defaults: defaults)
        // 1. Off by default
        XCTAssertFalse(capture.isActive)
        XCTAssertFalse(capture.savesAudio)

        // 2. Privacy firewall blocks sensitive and literal fields, allows normal text
        let plainTarget = MockDiagnosticTarget(isSecureTextEntry: false, keyboardType: .default, textContentType: nil)
        XCTAssertTrue(KeyboardDiagnosticCapture.allowsTypingCapture(field: .text, target: plainTarget))

        let secureTarget = MockDiagnosticTarget(isSecureTextEntry: true, keyboardType: .default, textContentType: nil)
        XCTAssertFalse(KeyboardDiagnosticCapture.allowsTypingCapture(field: .text, target: secureTarget))

        let passwordTarget = MockDiagnosticTarget(isSecureTextEntry: false, keyboardType: .default, textContentType: .password)
        XCTAssertFalse(KeyboardDiagnosticCapture.allowsTypingCapture(field: .text, target: passwordTarget))

        let otpTarget = MockDiagnosticTarget(isSecureTextEntry: false, keyboardType: .default, textContentType: .oneTimeCode)
        XCTAssertFalse(KeyboardDiagnosticCapture.allowsTypingCapture(field: .text, target: otpTarget))

        let cardTarget = MockDiagnosticTarget(isSecureTextEntry: false, keyboardType: .default, textContentType: .creditCardNumber)
        XCTAssertFalse(KeyboardDiagnosticCapture.allowsTypingCapture(field: .text, target: cardTarget))

        let addressTarget = MockDiagnosticTarget(isSecureTextEntry: false, keyboardType: .default, textContentType: .fullStreetAddress)
        XCTAssertFalse(KeyboardDiagnosticCapture.allowsTypingCapture(field: .text, target: addressTarget))

        let emailTarget = MockDiagnosticTarget(isSecureTextEntry: false, keyboardType: .emailAddress, textContentType: .emailAddress)
        XCTAssertFalse(KeyboardDiagnosticCapture.allowsTypingCapture(field: .email, target: emailTarget))

        let urlTarget = MockDiagnosticTarget(isSecureTextEntry: false, keyboardType: .URL, textContentType: .URL)
        XCTAssertFalse(KeyboardDiagnosticCapture.allowsTypingCapture(field: .url, target: urlTarget))

        // 3. Opt-in writes JSONL & retains WAV (skipping literal/sensitive fields)
        capture.setEnabled(true)
        XCTAssertTrue(capture.isActive)
        capture.appendTypingEvent(["kind": "word_decision", "typed": "bepow", "replacement": "below"], flushNow: true)
        capture.recordDictation(DictationDiagnosticRecord(
            id: "rec-1",
            source: "ios-keyboard",
            selectedEngine: "Cohere Nano",
            actualEngine: "cohere-nano",
            promptMode: "clean",
            style: "polished",
            audioSeconds: 1.5,
            levels: DictationAudioLevels(peakDBFS: -18, rmsDBFS: -28, activeP90DBFS: -22, noiseFloorDBFS: -55),
            rawText: "hello world",
            formattedText: "Hello world.",
            cleanedText: "Hello world.",
            delivery: "typed",
            wavFile: "rec-1.wav"
        ))
        let wav1 = scratch.appendingPathComponent("src-1.wav")
        try Data(repeating: 0x11, count: 128).write(to: wav1)
        let savedName = capture.retainCompletedWAV(from: wav1, id: "rec-1", isLiteralOrSensitiveField: false)
        XCTAssertEqual(savedName, "rec-1.wav")
        XCTAssertFalse(FileManager.default.fileExists(atPath: wav1.path))

        let wavSensitive = scratch.appendingPathComponent("src-2.wav")
        try Data(repeating: 0x22, count: 128).write(to: wavSensitive)
        let blockedName = capture.retainCompletedWAV(from: wavSensitive, id: "rec-2", isLiteralOrSensitiveField: true)
        XCTAssertNil(blockedName)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wavSensitive.path))

        let summary = capture.summary()
        XCTAssertGreaterThan(summary.typingBytes, 0)
        XCTAssertGreaterThan(summary.dictationBytes, 0)
        XCTAssertEqual(summary.audioFileCount, 1)
        let export = try XCTUnwrap(capture.exportZipURL())

        // 4. 7-day auto-expiry turns capture off automatically
        capture.setEnabled(true, now: Date().addingTimeInterval(-(KeyboardDiagnosticCapture.defaultDuration + 60)))
        XCTAssertFalse(capture.isActive)

        // 5. Purge clears everything
        capture.purgeAll()
        let cleared = capture.summary()
        XCTAssertEqual(cleared.totalBytes, 0)
        XCTAssertEqual(cleared.audioFileCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path))
    }

    func testTypingModelRuntimeTelemetryRoundTripAndStatusLine() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("typing-telemetry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        TypingModelRuntimeTelemetry.record(state: "loaded", footprintMB: 31, root: scratch)
        let readBack = try XCTUnwrap(TypingModelRuntimeTelemetry.read(root: scratch))
        XCTAssertEqual(readBack.state, "loaded")
        XCTAssertEqual(readBack.footprintMB, 31)
        XCTAssertEqual(readBack.displayDetail, "Active in keyboard (31 MB)")
        XCTAssertEqual(
            SmartContextAutocorrectSection.line(eligible: true, state: .idle, installed: true, downloadBytes: 70_000_000, runtime: readBack),
            "Ready · Active in keyboard (31 MB)"
        )
        XCTAssertEqual(
            SmartContextAutocorrectSection.line(eligible: true, state: .idle, installed: true, downloadBytes: 70_000_000, runtime: nil),
            "Ready · Open keyboard to load"
        )
        // Why it isn't loaded, as the keyboard writes it.
        let interrupted = TypingModelRuntimeSnapshot(state: KeyboardNeuralLM.Status.unavailable(.loadInterrupted).logName)
        XCTAssertTrue(interrupted.displayDetail.contains("off and on"))
    }

    func testLevelsCoverAWholeLongClip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("levels-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        // 45 s at 48 kHz: 10 s of near silence, then a tone, loudest in the last second.
        let samples: [Float] = (0..<45 * 48_000).map { i in
            let loudness: Float = i < 10 * 48_000 ? 0.001 : (i < 44 * 48_000 ? 0.1 : 0.5)
            return loudness * sin(Float(i % 48_000) * 0.05)
        }
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData?[0].update(from: samples, count: samples.count)
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        }
        let levels = try XCTUnwrap(DictationAudioLevels.measure(audioURL: url))
        let whole = try XCTUnwrap(DictationAudioLevels.measure(samples: samples, sampleRate: 48_000))
        XCTAssertEqual(levels.peakDBFS, -6.02, accuracy: 0.05)
        XCTAssertEqual(levels.rmsDBFS, whole.rmsDBFS, accuracy: 0.05)
        XCTAssertEqual(levels.activeP90DBFS, whole.activeP90DBFS, accuracy: 0.05)
        XCTAssertEqual(levels.noiseFloorDBFS, -63, accuracy: 0.5)
    }

    func testOutOfBoxKeyboardLivePreviewAndStyleDefaults() {
        XCTAssertEqual(KeyboardDictationModel().style, .clean)
    }
}

@MainActor
private final class MockDiagnosticTarget: KeyboardTextTarget {
    var documentContextBeforeInput: String?
    var documentContextAfterInput: String?
    var selectedText: String?
    var hasText: Bool = false
    var documentIdentifier: UUID? = UUID()
    var keyboardType: UIKeyboardType?
    var textContentType: UITextContentType?
    var isSecureTextEntry: Bool?
    var autocorrectionType: UITextAutocorrectionType?
    var autocapitalizationType: UITextAutocapitalizationType?
    var returnKeyType: UIReturnKeyType?

    init(isSecureTextEntry: Bool?, keyboardType: UIKeyboardType?, textContentType: UITextContentType?) {
        self.isSecureTextEntry = isSecureTextEntry
        self.keyboardType = keyboardType
        self.textContentType = textContentType
    }

    func insertText(_ text: String) {}
    func deleteBackward() {}
    func adjustTextPosition(byCharacterOffset offset: Int) {}
}
