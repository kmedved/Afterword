import XCTest
import UIKit
@testable import AfterwordKeyboardKit

/// Afterword (CBT-57 / DEC-47): the real-tap replay bench. `scripts/typing-replay.py run` labels the
/// owner's own taps from the hub's Training Capture vault and hands them here through
/// `TEST_RUNNER_AFTERWORD_TYPING_REPLAY`; without it the test skips, so no private typing ever
/// becomes a fixture. Each configuration replays every word's real taps and the real space tap
/// through the keyboard (Duo cover screen, the recorded layout), in time order, each word typed
/// with only what the keyboard learned from the words before it. The test writes aggregate counts
/// only (`TEST_RUNNER_AFTERWORD_TYPING_REPLAY_OUT`): no text, no words.
final class TypingReplayBenchTests: XCTestCase {
    struct Episodes: Decodable {
        struct Stretch: Decodable {
            let index: Int
            let capturedAt: Double
            let words: [Word]
        }
        struct Word: Decodable {
            let t: Double
            let before: String
            let typed: String
            let taps: [[Double]]
            let space: [Double]
            let live: String
            let label: String?
            let labelKind: String
            let viewWidth: Double
            let viewHeight: Double
            let keys: [String: [Double]]
        }
        let coverScreen: [Double]
        let stretches: [Stretch]
    }

    /// One way the keyboard could be set up, applied to a fresh keyboard before the replay.
    struct Config {
        let name: String
        let apply: @MainActor (FullKeyboardEngine) -> Void
    }

    /// The first is the keyboard the recorded taps were typed on: replay fidelity is measured
    /// against it, and every other configuration is compared with it word by word and tap by tap.
    static let configs: [Config] = [
        Config(name: "before CBT-57 (5 pt, 0.8)") { engine in
            engine.letterReach = 5
            engine.letterOddsPerPoint = 0.8
        },
        Config(name: "shipped (12 pt, 0.5)") { _ in },
        // Your own centres in the hit test too (Settings › Labs › Shift key targets).
        Config(name: "shipped + Shift key targets") { $0.adaptiveHitTest = true },
    ]

    enum Outcome: String {
        case correct, fixed, missed, wrongFix, undone
        var isWrong: Bool { self == .missed || self == .wrongFix || self == .undone }
    }

    struct WordResult {
        var outcome: Outcome?
        var tapWrong: [Bool]?
        var typedMatches = false
        var committedMatches = false
        /// The keys or autocorrect changed the text before this word (the last word's repair):
        /// the word is still scored, read from the end of the field.
        var changedBefore = false
        var micros: Double = 0
    }

    static func normalized(_ word: String) -> String {
        let marks = CharacterSet(charactersIn: ".,!?;:)\"'”’…(“‘")
        return word.replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: marks).lowercased()
    }

    @MainActor
    func testReplayBench() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["AFTERWORD_TYPING_REPLAY"], !path.isEmpty else {
            throw XCTSkip("run scripts/typing-replay.py on the hub: it reads the vault and sets TEST_RUNNER_AFTERWORD_TYPING_REPLAY")
        }
        let episodes = try JSONDecoder().decode(Episodes.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let modelScratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("typing-replay-\(UUID().uuidString)", isDirectory: true)
        let typingLM = try await Self.typingModel(zip: env["HEX_TYPING_LM_ZIP"], scratch: modelScratch)
        defer {
            typingLM?.unload()
            try? FileManager.default.removeItem(at: modelScratch)
        }

        var results: [[WordResult]] = []
        var layoutChecks = (matched: 0, total: 0)
        for (index, config) in Self.configs.enumerated() {
            var checks = (matched: 0, total: 0)
            results.append(try replay(episodes, config: config, typingLM: typingLM, layoutChecks: &checks))
            if index == 0 { layoutChecks = checks }
        }
        let report = Self.report(episodes: episodes, results: results, layoutChecks: layoutChecks)
        if let out = env["AFTERWORD_TYPING_REPLAY_OUT"], !out.isEmpty {
            try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: URL(fileURLWithPath: out))
        }
    }

    /// The release's typing model, installed in a scratch folder, when the run asks for it.
    @MainActor
    static func typingModel(zip: String?, scratch: URL) async throws -> KeyboardNeuralLM? {
        guard let zip, !zip.isEmpty else { return nil }
        let root = scratch.appendingPathComponent("models", isDirectory: true)
        let copy: @Sendable (URL) async throws -> Void = { try FileManager.default.copyItem(at: URL(fileURLWithPath: zip), to: $0) }
        let target = try await TypingLMInstaller.install(root: root, fetch: copy)
        let installed = try XCTUnwrap(TypingLMModelStore.installed(in: target, requiresMarker: true))
        let suite = "TypingReplay-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let model = KeyboardNeuralLM(execution: .immediate, locate: { installed }, shared: nil, local: defaults, requiresNeuralEngine: false)
        model.warmUp()
        XCTAssertEqual(model.status, .ready)
        return model
    }

    @MainActor
    func replay(
        _ episodes: Episodes, config: Config, typingLM: KeyboardNeuralLM?,
        layoutChecks: inout (matched: Int, total: Int)
    ) throws -> [WordResult] {
        FullKeyboardView.simulatedFoldableScreen = CGSize(width: episodes.coverScreen[0], height: episodes.coverScreen[1])
        defer { FullKeyboardView.simulatedFoldableScreen = nil }
        // Nothing learned by an earlier configuration (or run) may carry over: your own words start empty.
        Self.forgetLearnedWords()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let first = episodes.stretches.first?.words.first
        let buffer = KeyboardTextBuffer()
        let dictation = KeyboardDictationModel()
        dictation.hasFullAccess = true
        let host = AfterwordKeyboardHost(buffer: buffer, model: dictation)
        // The Duo shows the globe key (the Sandbox host turns it off): space starts where it did.
        dictation.needsGlobeKey = true
        // The cover screen held upright, as recorded; the simulator's own screen is narrower.
        host.keyboard.orientationOverride = .portrait
        host.prepareForField()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: first?.viewWidth ?? 452, height: first?.viewHeight ?? 260))
        host.view.frame = window.bounds
        window.addSubview(host.view)
        window.makeKeyAndVisible()
        host.keyboardDidAppear()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }
        let keyboard = host.keyboard
        let engine = keyboard.engine
        // Learn how I type and Adaptive touch as on the phone, starting from nothing and kept in
        // memory (a scratch journal): each configuration learns only from the replay itself.
        engine.journal = TypingJournal(directory: scratch, saveInterval: 3600)
        engine.adaptiveTouch = AdaptiveTouch(storage: .memory)
        engine.autocorrect.typingLM = typingLM
        engine.configureForField()
        config.apply(engine)

        var touch = 0
        var clock = 1000.0
        // The engine's own timers (Adaptive touch's word window, the last word's repair window) run
        // on the replay's clock, so a pause between stretches is a pause there too.
        engine.clock = { clock }
        var out: [WordResult] = []
        for stretch in episodes.stretches {
            // A keyboard appearance: a new session, and the decoder reads what the journal learned.
            engine.adaptiveTouch?.beginSession()
            LearnedWordsStore.beginSession()
            keyboard.syncSpatialAutocorrect()
            clock += 60
            for word in stretch.words {
                if buffer.text != word.before {
                    buffer.replace(with: word.before)
                    if buffer.onExternalChange == nil { host.textDidChange() }
                }
                layoutChecks.total += 1
                if Self.layoutMatches(engine.layout, recorded: word.keys) { layoutChecks.matched += 1 }
                var result = WordResult()
                let started = CFAbsoluteTimeGetCurrent()
                for tap in word.taps {
                    touch += 1
                    clock += 0.16
                    let point = CGPoint(x: tap[0], y: tap[1])
                    keyboard.plane.began(id: touch, sample: KeyTouchSample(point: point, timestamp: clock))
                    keyboard.plane.ended(id: touch, sample: KeyTouchSample(point: point, timestamp: clock + 0.05))
                }
                let typed: String? = buffer.text.hasPrefix(word.before)
                    ? String(buffer.text.dropFirst(word.before.count))
                    : Self.lastWords(buffer.text, count: 1)
                touch += 1
                clock += 0.16
                let space = CGPoint(x: word.space[0], y: word.space[1])
                keyboard.plane.began(id: touch, sample: KeyTouchSample(point: space, timestamp: clock))
                keyboard.plane.ended(id: touch, sample: KeyTouchSample(point: space, timestamp: clock + 0.05))
                result.micros = (CFAbsoluteTimeGetCurrent() - started) * 1_000_000
                RunLoop.main.run(until: Date().addingTimeInterval(typingLM == nil ? 0.002 : 0.02))
                result.changedBefore = !buffer.text.hasPrefix(word.before)
                let committed: String? = result.changedBefore
                    ? Self.lastWords(buffer.text, count: (word.label ?? word.live).split(separator: " ").count)
                    : String(buffer.text.dropFirst(word.before.count)).trimmingCharacters(in: .whitespaces)
                result.typedMatches = typed.map { $0.lowercased() == word.typed.lowercased() } ?? false
                result.committedMatches = committed.map { Self.normalized($0) == Self.normalized(word.live) } ?? false
                if let label = word.label, ["kept", "fixed", "missed", "wrongFix", "undone"].contains(word.labelKind),
                   let typed, let committed {
                    let want = Self.normalized(label), got = Self.normalized(committed), letters = Self.normalized(typed)
                    if got == want {
                        result.outcome = letters == want ? .correct : .fixed
                    } else if got == letters {
                        result.outcome = .missed
                    } else {
                        result.outcome = letters == want ? .undone : .wrongFix
                    }
                    let typedLetters = Array(typed.lowercased()), wanted = Array(label.lowercased())
                    if typedLetters.count == wanted.count, typedLetters.count == word.taps.count {
                        result.tapWrong = zip(typedLetters, wanted).map { $0 != $1 }
                    }
                }
                out.append(result)
            }
        }
        return out
    }

    static func lastWords(_ text: String, count: Int) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? nil : words.suffix(max(1, count)).joined(separator: " ")
    }

    @MainActor
    static func forgetLearnedWords() {
        guard let defaults = KeyboardKitStorage.defaults else { return }
        for key in defaults.dictionaryRepresentation().keys where key == LearnedWordsStore.defaultsKey || LearnedWordsStore.isScopedKey(key) {
            defaults.removeObject(forKey: key)
        }
    }

    @MainActor
    static func layoutMatches(_ layout: KeyboardLayout, recorded: [String: [Double]]) -> Bool {
        for (id, frame) in recorded {
            let kind: KeyKind = id == "space" ? .space : .character(id)
            guard let key = layout.key(kind)?.frame else { return false }
            let r = CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
            if abs(key.minX - r.minX) > 0.6 || abs(key.minY - r.minY) > 0.6 || abs(key.width - r.width) > 0.6 || abs(key.height - r.height) > 0.6 {
                return false
            }
        }
        return true
    }

    static func report(episodes: Episodes, results: [[WordResult]], layoutChecks: (matched: Int, total: Int)) -> [String: Any] {
        let words = episodes.stretches.flatMap(\.words)
        let scoredIndices = results[0].indices.filter { results[0][$0].outcome != nil }
        let holdout = Set(scoredIndices.dropFirst(scoredIndices.count / 2))
        func card(_ rows: [WordResult], only: Set<Int>?) -> [String: Any] {
            let picked = rows.enumerated().filter { only == nil || only!.contains($0.offset) }.map(\.element).filter { $0.outcome != nil }
            let n = Double(max(picked.count, 1))
            func per100(_ o: Outcome) -> Double { 100 * Double(picked.filter { $0.outcome == o }.count) / n }
            let taps = picked.compactMap(\.tapWrong).flatMap { $0 }
            return [
                "words": picked.count,
                "taps": taps.count,
                "tapError": taps.isEmpty ? 0 : Double(taps.filter { $0 }.count) / Double(taps.count),
                "missed": per100(.missed), "wrongFix": per100(.wrongFix), "undone": per100(.undone),
                "fixed": per100(.fixed),
                "wrong": per100(.missed) + per100(.wrongFix) + per100(.undone),
            ]
        }
        var configs: [[String: Any]] = []
        for (index, config) in Self.configs.enumerated() {
            let rows = results[index]
            let micros = rows.map(\.micros).sorted()
            func paired(_ indices: [Int]) -> [String: Int] {
                var counts = ["better": 0, "worse": 0, "tapsFixed": 0, "tapsBroken": 0]
                for i in indices {
                    guard let base = results[0][i].outcome, let mine = rows[i].outcome else { continue }
                    if base.isWrong && !mine.isWrong { counts["better", default: 0] += 1 }
                    if !base.isWrong && mine.isWrong { counts["worse", default: 0] += 1 }
                    if let a = results[0][i].tapWrong, let b = rows[i].tapWrong, a.count == b.count {
                        counts["tapsFixed", default: 0] += zip(a, b).filter { $0 && !$1 }.count
                        counts["tapsBroken", default: 0] += zip(a, b).filter { !$0 && $1 }.count
                    }
                }
                return counts
            }
            configs.append([
                "name": config.name,
                "holdout": card(rows, only: holdout),
                "all": card(rows, only: nil),
                "p95ms": micros.isEmpty ? 0 : micros[min(micros.count - 1, Int(Double(micros.count) * 0.95))] / 1000,
                "pairedVsBaseline": ["holdout": paired(holdout.sorted()), "all": paired(scoredIndices)],
                "changedPreviousWord": rows.filter(\.changedBefore).count,
            ])
        }
        let main = results[0]
        return [
            "schema": "afterword.typing-replay.results",
            "v": 1,
            "replayedWords": words.count,
            "fidelity": [
                "typed": Double(main.filter(\.typedMatches).count) / Double(max(main.count, 1)),
                "committed": Double(main.filter(\.committedMatches).count) / Double(max(main.count, 1)),
                "layout": Double(layoutChecks.matched) / Double(max(layoutChecks.total, 1)),
            ],
            "configs": configs,
        ]
    }
}
