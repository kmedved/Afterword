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
            let spaceDown: [Double]?
            let live: String
            let label: String?
            let labelKind: String
            /// How the phone's log says it was typed: "clean", "repaired" (one to three letters taken
            /// back before space), "rewritten", "afterSpace" or "untraced" (`typing-replay.py`).
            let backspaced: String?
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

    /// A configuration that changes the decoder's parameters (`TypingDecoder.Parameters`).
    static func decoder(_ change: @escaping @MainActor (inout TypingDecoder.Parameters) -> Void) -> @MainActor (FullKeyboardEngine) -> Void {
        { engine in
            if var decoder = engine.autocorrect.decoder {
                change(&decoder.parameters)
                engine.autocorrect.decoder = decoder
            }
        }
    }

    /// The first is the keyboard as shipped: replay fidelity is measured against it, and every
    /// other configuration is compared with it word by word and tap by tap. Add a candidate as
    /// `Config(name:apply:)`, e.g. `decoder { $0.validMargin = 6 }`; tune on the earlier half
    /// (`training`) and judge on the held-out later half.
    static let configs: [Config] = [
        Config(name: "main") { _ in },
        // CBT-57's letter odds as they were, for reference: their gain on the latest taps.
        Config(name: "before CBT-57 (5 pt, 0.8)") { engine in
            engine.letterReach = 5
            engine.letterOddsPerPoint = 0.8
        },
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
        /// The word meant was among the strip's suggestions as the last letter went in.
        var offered = false
        var missClass: String?
        /// For a miss or a wrong fix: where the word meant stood in the decoder's list.
        var reach: Reach?
        var reverted = false
        var micros: Double = 0
    }

    /// Where the word meant stood among everything the decoder can read from a word's taps (CBT-177).
    struct Reach: Equatable, Sendable {
        /// Among the three readings and two near misses the decoder hands on, all the phone's log kept.
        var logged = false
        /// Its place in the whole list, from 1, by the decoder's own cost; nil when it isn't there.
        var rank: Int?
        /// The same on the list the search the keyboard ships with finds, whose first 20 the phone's log
        /// keeps since CBT-177; nil with a `rank` means only a wider search finds it.
        var shippedRank: Int?
        /// The decoder reads words of two letters or more, each with its tap.
        var decoded = true
        /// Every word of it is in the decoder's word list or the owner's own words.
        var known = true
        /// How many letters added, dropped, changed or swapped turn what was typed into it. Three or more is
        /// seldom a slip of the thumbs.
        var edits = 1
        /// The strip showed it all the same (a completion, or the dictionary's guess).
        var offered = false
    }

    /// The beam that stands for "anywhere in the decoder's reach": the keyboard's own is 48.
    static let reachBeam = 1_024

    /// `search` decoded with every reading kept as its `candidates`, best first; `beam` 0 is the search it ships with.
    static func everything(in search: SuggestionSearch, beam: Int) -> TypingDecoder.Decision? {
        var wide = search
        wide.decoder?.candidateDepth = .max
        wide.decoder?.candidateBeam = beam
        return wide.decide(valid: wide.valid)
    }

    /// Where `meant` stood when `search`, the word as space was about to read it, is decoded again: as shipped, and
    /// in `wide`, everything a search of `reachBeam` finds.
    static func reach(of meant: String, in search: SuggestionSearch, wide: [TypingDecoder.Reading], offered: Bool = false) -> Reach {
        func holds(_ readings: [TypingDecoder.Reading]) -> Int? {
            readings.firstIndex { normalized($0.text) == meant }.map { $0 + 1 }
        }
        var out = Reach()
        out.edits = edits(from: normalized(search.token), to: meant)
        out.offered = offered
        out.known = meant.split(separator: " ").allSatisfy { part in
            guard let decoder = search.decoder, let codes = decoder.model.encode(String(part)) else { return false }
            return decoder.model.index(ofCodes: codes) != nil || decoder.userWords.index(of: codes) != nil
        }
        guard let shipped = everything(in: search, beam: 0) else {
            out.decoded = false
            return out
        }
        out.logged = holds(shipped.readings + shipped.nearMisses) != nil
        out.rank = holds(wide)
        out.shippedRank = holds(shipped.candidates)
        return out
    }

    /// Letters added, dropped, changed, or swapped with their neighbour, to turn `typed` into `meant`.
    static func edits(from typed: String, to meant: String) -> Int {
        let t = Array(typed), m = Array(meant)
        var d = (0...t.count).map { i in (0...m.count).map { j in i == 0 ? j : j == 0 ? i : 0 } }
        for i in t.indices {
            for j in m.indices {
                d[i + 1][j + 1] = min(d[i][j + 1] + 1, d[i + 1][j] + 1, d[i][j] + (t[i] == m[j] ? 0 : 1))
                if i > 0, j > 0, t[i] == m[j - 1], t[i - 1] == m[j] { d[i + 1][j + 1] = min(d[i + 1][j + 1], d[i - 1][j - 1] + 1) }
            }
        }
        return d[t.count][m.count]
    }

    /// Counts of `reaches` by where the word meant stood. The four `absent…` after `absent` add up to it;
    /// `pastShippedBeam` and `absentOffered` are parts of the ones above them.
    static func reachCounts(_ reaches: [Reach]) -> [String: Int] {
        func ranked(_ range: ClosedRange<Int>) -> Int { reaches.filter { $0.rank.map(range.contains) ?? false }.count }
        let absent = reaches.filter { $0.rank == nil }
        return [
            "words": reaches.count,
            "notLogged": reaches.filter { !$0.logged }.count,
            "notInDeeperLog": reaches.filter { ($0.shippedRank ?? .max) > TypingDecoder.loggedCandidates }.count,
            "rank1to3": ranked(1...3), "rank4to10": ranked(4...10), "rank11to20": ranked(11...20), "rankPast20": ranked(21...Int.max),
            "absent": absent.count,
            "pastShippedBeam": reaches.filter { $0.rank != nil && $0.shippedRank == nil }.count,
            "absentNotDecoded": absent.filter { !$0.decoded }.count,
            "absentUnknownWord": absent.filter { $0.decoded && !$0.known }.count,
            "absentNear": absent.filter { $0.decoded && $0.known && $0.edits < 3 }.count,
            "absentFar": absent.filter { $0.decoded && $0.known && $0.edits >= 3 }.count,
            "absentOffered": absent.filter(\.offered).count,
        ]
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
        let typingLM = try await typingModel(zip: env["HEX_TYPING_LM_ZIP"])
        defer { typingLM?.unload() }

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

    /// The phone's own misses and wrong fixes, as `scripts/typing-replay.py reach` hands them over.
    struct Misses: Decodable {
        struct Miss: Decodable, Sendable {
            let before: String
            let typed: String
            let taps: [[Double]]
            let meant: String
            let kind: String
            let group: String
            let posture: String
            let layoutWidth: Double
            let layoutHeight: Double
            let keys: [String: [Double]]
            /// The readings and near misses the phone logged: on the list again if this reads the taps as it did.
            let handedOn: [String]
            let offered: Bool
        }
        let misses: [Miss]
    }

    /// CBT-177: where the word meant stood in the decoder's list, for each miss in the phone's log, read
    /// from its logged taps alone. Seconds, where the replay types every word: which words are on the
    /// list depends on the taps and the keys, not on what came before; only their order also takes the
    /// 38M model and the owner's touch offsets, which this leaves out.
    @MainActor
    func testReachOfLoggedMisses() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["AFTERWORD_TYPING_MISSES"], !path.isEmpty else {
            throw XCTSkip("run scripts/typing-replay.py reach on the hub: it reads the vault and sets TEST_RUNNER_AFTERWORD_TYPING_MISSES")
        }
        let misses = try JSONDecoder().decode(Misses.self, from: Data(contentsOf: URL(fileURLWithPath: path))).misses
        Self.forgetLearnedWords()
        let corrector = AutocorrectEngine()
        corrector.decoder = TypingDecoder(model: try XCTUnwrap(TypingDecoderModel.bundled))
        let words: [(miss: Misses.Miss, search: SuggestionSearch)] = misses.compactMap { miss in
            guard let layout = Self.layout(of: miss) else { return nil }
            corrector.decoderKeys = TypingDecoder.Keys(layout: layout)
            corrector.decoderTaps = miss.taps.map { CGPoint(x: $0[0], y: $0[1]) }
            return (miss, corrector.suggestionSearch(token: miss.typed, before: miss.before + miss.typed, predictionModel: nil))
        }
        // Four at a time: a wide search takes a good part of a second in a Debug build.
        let read = await withTaskGroup(of: [(miss: Misses.Miss, reach: Reach, again: Int)].self) { tasks in
            for first in 0..<4 {
                let share = stride(from: first, to: words.count, by: 4).map { words[$0] }
                tasks.addTask {
                    share.map { miss, search in
                        let wide = Self.everything(in: search, beam: Self.reachBeam)?.candidates ?? []
                        let list = Set(wide.map { Self.normalized($0.text) })
                        return (
                            miss, Self.reach(of: Self.normalized(miss.meant), in: search, wide: wide, offered: miss.offered),
                            miss.handedOn.filter { list.contains(Self.normalized($0)) }.count
                        )
                    }
                }
            }
            var read: [(miss: Misses.Miss, reach: Reach, again: Int)] = []
            for await share in tasks { read += share }
            return read
        }
        var reaches: [String: [String: [Reach]]] = [:]
        for (miss, reach, _) in read {
            for group in [miss.group, "all"] { reaches[miss.kind, default: [:]][group, default: []].append(reach) }
        }
        let report: [String: Any] = [
            "schema": "afterword.typing-replay.reach", "v": 1,
            "reach": reaches.mapValues { $0.mapValues(Self.reachCounts) },
            "handedOn": words.map(\.miss.handedOn.count).reduce(0, +), "handedOnAgain": read.map(\.again).reduce(0, +),
            "otherLayout": misses.count - words.count,
        ]
        let out = try XCTUnwrap(env["AFTERWORD_TYPING_REPLAY_OUT"])
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: URL(fileURLWithPath: out))
    }

    /// The Duo's keys as they were for `miss`, or nil when these aren't where the phone logged them.
    @MainActor
    static func layout(of miss: Misses.Miss) -> KeyboardLayout? {
        let postures: [String: KeyboardPosture] = ["cover": .cover, "unfoldedWide": .unfoldedWide, "unfoldedTall": .unfoldedTall]
        guard let posture = postures[miss.posture] else { return nil }
        for (showsEmoji, inset) in [(true, 7.0), (false, 7), (true, 0), (false, 0)] {
            let layout = KeyboardLayout(
                width: miss.layoutWidth, showsGlobe: true, showsEmoji: showsEmoji, posture: posture,
                windowInset: inset, availableHeight: CGFloat(miss.layoutHeight)
            )
            // A split keyboard has two space bars, and the log's key map names both alike.
            if layoutMatches(layout, recorded: layout.isSplit ? miss.keys.filter { $0.key != "space" } : miss.keys) { return layout }
        }
        return nil
    }

    /// The release's typing model, installed in a scratch folder, when the run asks for it.
    @MainActor
    private func typingModel(zip: String?) async throws -> KeyboardNeuralLM? {
        guard let zip, !zip.isEmpty else { return nil }
        let target = try await SmartAutocorrectTests.install(zip: zip, root: try temporaryFolder().appendingPathComponent("models", isDirectory: true))
        let installed = try XCTUnwrap(TypingLMModelStore.installed(in: target, requiresMarker: true))
        let model = KeyboardNeuralLM(execution: .immediate, locate: { installed }, shared: nil, local: try temporaryDefaults(), requiresNeuralEngine: false)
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
        let scratch = try temporaryFolder()

        let first = episodes.stretches.first?.words.first
        let mounted = MountedKeyboard(width: first?.viewWidth ?? 452, height: first?.viewHeight ?? 260) { host in
            // The Duo shows the globe key (the Sandbox host turns it off): space starts where it did.
            host.model.needsGlobeKey = true
            // The cover screen held upright, as recorded; the simulator's own screen is narrower.
            host.keyboard.orientationOverride = .portrait
        }
        defer { mounted.close() }
        let (host, buffer) = (mounted.host, mounted.buffer)
        let keyboard = host.keyboard
        let engine = keyboard.engine
        engine.autoCapitalizes = true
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
            config.apply(engine)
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
                let cases = Array(word.typed)
                for (index, tap) in word.taps.enumerated() {
                    // Shift as you had it: a capital you typed (AAG, a name) goes in as one, and
                    // a capital the keyboard would add but you turned off stays off.
                    if index < cases.count, cases[index].isUppercase != engine.shift.isUppercase,
                       let shift = engine.layout.key(.shift)?.frame {
                        touch += 1
                        clock += 0.12
                        let point = CGPoint(x: shift.midX, y: shift.midY)
                        keyboard.plane.began(id: touch, sample: KeyTouchSample(point: point, timestamp: clock))
                        keyboard.plane.ended(id: touch, sample: KeyTouchSample(point: point, timestamp: clock + 0.05))
                    }
                    touch += 1
                    clock += 0.16
                    let point = CGPoint(x: tap[0], y: tap[1])
                    keyboard.plane.began(id: touch, sample: KeyTouchSample(point: point, timestamp: clock))
                    keyboard.plane.ended(id: touch, sample: KeyTouchSample(point: point, timestamp: clock + 0.05))
                }
                // The strip's worker answers for the finished word before space is read.
                RunLoop.main.run(until: Date().addingTimeInterval(0.04))
                let strip = engine.suggestions.map { Self.normalized($0.replacement) }
                let typed: String? = buffer.text.hasPrefix(word.before)
                    ? String(buffer.text.dropFirst(word.before.count))
                    : Self.lastWords(buffer.text, count: 1)
                // The word as space is about to read it, decoded again below only if it's missed.
                let asTyped = AutocorrectEngine.currentToken(in: buffer.text).map {
                    engine.autocorrect.suggestionSearch(token: $0, before: buffer.text, predictionModel: nil)
                }
                touch += 1
                clock += 0.16
                // The space touch as it went: down where it landed, a slide to where it lifted.
                let space = CGPoint(x: word.space[0], y: word.space[1])
                let down = word.spaceDown.map { CGPoint(x: $0[0], y: $0[1]) } ?? space
                keyboard.plane.began(id: touch, sample: KeyTouchSample(point: down, timestamp: clock))
                if down != space {
                    keyboard.plane.moved(id: touch, sample: KeyTouchSample(point: space, timestamp: clock + 0.03))
                }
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
                    result.offered = strip.contains(want)
                    if result.outcome == .missed || result.outcome == .wrongFix {
                        result.missClass = Self.missClass(
                            typed: letters, label: want, taps: word.taps, layout: engine.layout,
                            typedKnown: engine.autocorrect.knowsAsTyped(letters), labelKnown: engine.autocorrect.knowsAsTyped(want),
                            offered: result.offered)
                        result.reach = asTyped.map {
                            Self.reach(
                                of: want, in: $0, wide: Self.everything(in: $0, beam: Self.reachBeam)?.candidates ?? [],
                                offered: result.offered)
                        }
                    }
                    // You took back a correction of a word you typed right, as on the phone: the
                    // keyboard learns to keep it for the words that follow.
                    if result.outcome == .undone {
                        result.reverted = engine.undoCorrectionFromPull()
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

    static func missClass(typed: String, label: String, taps: [[Double]], layout: KeyboardLayout,
                          typedKnown: Bool, labelKnown: Bool, offered: Bool) -> String {
        var parts = [typedKnown ? "realWord" : "unknown", labelKnown ? "labelKnown" : "labelUnknown", offered ? "offered" : "notOffered"]
        let t = Array(typed), l = Array(label)
        if label.contains(" ") {
            parts.append("multiWord")
        } else if t.count == l.count {
            let diffs = t.indices.filter { t[$0] != l[$0] }
            if diffs.count == 1, let i = diffs.first, i < taps.count,
               let a = layout.key(.character(String(l[i])))?.frame, let b = layout.key(.character(String(t[i])))?.frame {
                let vx = b.midX - a.midX, vy = b.midY - a.midY, len2 = vx * vx + vy * vy
                let proj = len2 > 0 ? ((taps[i][0] - a.midX) * vx + (taps[i][1] - a.midY) * vy) / len2 : 1
                parts.append(proj < 0.65 ? "oneSubBorder" : (len2 < 3600 ? "oneSubDeep" : "oneSubFar"))
            } else {
                parts.append("sameLen\(diffs.count)sub")
            }
        } else {
            parts.append("len\(l.count - t.count > 0 ? "+" : "")\(l.count - t.count)")
        }
        parts.append(l.count >= 6 ? "long" : "short")
        return parts.joined(separator: "|")
    }

    static func lastWords(_ text: String, count: Int) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? nil : words.suffix(max(1, count)).joined(separator: " ")
    }

    @MainActor
    static func forgetLearnedWords() {
        guard let defaults = KeyboardKitStorage.defaults else { return }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(LearnedWordsStore.defaultsKey) {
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
        // The words by how the phone's log says they were typed, with what the replay made of them.
        let typedHow = words.map { $0.backspaced ?? "untraced" }
        func backspaced(_ rows: [WordResult], only: Set<Int>?) -> [String: Any] {
            let picked = scoredIndices.filter { only?.contains($0) ?? true }
            func group(_ indices: [Int]) -> [String: Int] {
                ["words": indices.count, "wrong": indices.filter { rows[$0].outcome?.isWrong == true }.count]
            }
            var out: [String: Any] = group(picked)
            for how in ["clean", "repaired", "rewritten", "afterSpace", "untraced"] { out[how] = group(picked.filter { typedHow[$0] == how }) }
            return out
        }
        func reached(_ rows: [WordResult], only: Set<Int>?) -> [String: Any] {
            func counts(_ outcome: Outcome) -> [String: Int] {
                reachCounts(rows.indices.filter { rows[$0].outcome == outcome && (only?.contains($0) ?? true) }.compactMap { rows[$0].reach })
            }
            return ["missed": counts(.missed), "wrongFix": counts(.wrongFix)]
        }
        let halves: [(String, Set<Int>?)] = [("training", Set(scoredIndices).subtracting(holdout)), ("holdout", holdout), ("all", nil)]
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
            let typedCounts = Dictionary(uniqueKeysWithValues: halves.map { ($0.0, backspaced(rows, only: $0.1)) })
            let reachedCounts = Dictionary(uniqueKeysWithValues: halves.map { ($0.0, reached(rows, only: $0.1)) })
            let offeredMissed = holdout.filter { rows[$0].outcome == .missed && rows[$0].offered }.count
            configs.append([
                "offeredWhenMissedHoldout": offeredMissed,
                "name": config.name,
                "training": card(rows, only: Set(scoredIndices).subtracting(holdout)),
                "holdout": card(rows, only: holdout),
                "all": card(rows, only: nil),
                "p95ms": micros.isEmpty ? 0 : micros[min(micros.count - 1, Int(Double(micros.count) * 0.95))] / 1000,
                "pairedVsBaseline": [
                    "training": paired(scoredIndices.filter { !holdout.contains($0) }),
                    "holdout": paired(holdout.sorted()), "all": paired(scoredIndices),
                ],
                "backspaced": typedCounts,
                "reach": reachedCounts,
                "changedPreviousWord": rows.filter(\.changedBefore).count,
                "revertedUndone": rows.filter(\.reverted).count,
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
            // What the first configuration still gets wrong on the earlier half, by kind (counts only).
            "missClassesTrainingHalf": {
                var counts: [String: Int] = [:]
                let training = Set(scoredIndices.prefix(scoredIndices.count / 2))
                for i in training { if let c = results[0][i].missClass { counts[c, default: 0] += 1 } }
                return counts
            }(),
            "missedHoldout": holdout.filter { results[0][$0].outcome == .missed }.count,
        ]
    }
}
