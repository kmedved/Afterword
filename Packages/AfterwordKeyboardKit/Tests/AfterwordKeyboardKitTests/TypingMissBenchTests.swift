import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// The thumb-noise miss bench (CBT-15 / DEC-21 Option 1): natural sentences from the policy
/// suites, typed through the real keyboard with seeded thumb noise on every tap and one injected
/// slip, scored on what lands in the field. Unlike the policy suites, which only guard against
/// false corrections at exact key centres, this counts misses: a slip the keyboard should have
/// fixed and didn't, or fixed into the wrong words.
///
/// Every run is the same (a fixed seed). `AFTERWORD-MISS-BENCH` lines report each class:
/// sentences exactly right, and word errors left (a word-level edit distance from what was
/// meant, summed over the class).
@MainActor
final class TypingMissBenchTests: XCTestCase {
    enum Slip: String, CaseIterable {
        /// No slip: anything changed is a false correction (or noise the keyboard didn't fix).
        case clean
        /// No slip, in the false-correction traps' sentences (CLI and code tokens, brands, chat
        /// slang): with thumb noise, where the policy suites tap exact centres.
        case cleanTechnical
        /// The space between two words landed on the bottom-row letter above the bar
        /// ("thenkeyboard").
        case bottomRowSpace
        /// … and the second word also lost a letter ("thenkeybord").
        case bottomRowSpaceOmission
        /// … or had two letters swapped ("thenkeybaord").
        case bottomRowSpaceSwap
        /// No space at all, and the second word lost a letter ("thekeybord").
        case missedSpaceOmission
        /// A space tapped inside a word ("beau tiful").
        case straySpace
    }

    struct Result {
        var cases = 0
        var exact = 0
        var wordErrors = 0
        var samples: [String] = []
    }

    /// The bench's sentences: natural, lowercase, letters only, five words or more.
    static func sentences(limit: Int, suites: [String] = ["missed-space-en", "contested-context-en"]) throws -> [[String]] {
        struct Item: Decodable { let expected: String }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("TypingPolicySuites", isDirectory: true)
        var out: [[String]] = []
        for suite in suites {
            let text = try String(contentsOf: folder.appendingPathComponent(suite + ".jsonl"), encoding: .utf8)
            for line in text.split(separator: "\n") {
                let item = try JSONDecoder().decode(Item.self, from: Data(line.utf8))
                let words = item.expected.split(separator: " ").map(String.init)
                guard words.count >= 5, words.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isLowercase } }) else { continue }
                out.append(words)
            }
        }
        // Spread over both suites, the same every run.
        var rng = SplitMix64(seed: 0xAF7E_2D01)
        out.sort { $0.joined(separator: " ") < $1.joined(separator: " ") }
        for i in stride(from: out.count - 1, to: 0, by: -1) {
            out.swapAt(i, Int(rng.next() % UInt64(i + 1)))
        }
        return Array(out.prefix(limit))
    }

    /// What gets typed for `words` with `slip`: each element a key tap, with an optional aim
    /// point (the bottom-row letter a thumb hits instead of the bar), and the words meant.
    enum Tap {
        case letter(Character)
        case space
        /// The bottom-row letter just above the space bar, low on its key.
        case bottomRowAboveBar
    }

    /// Whether a slipped spelling is still a word: then nothing could tell it was a slip.
    static func isWord(_ letters: [Character]) -> Bool {
        let text = String(letters)
        return wordList?.index(of: text) != nil || SystemTextChecker().isWordValid(text)
    }

    static let wordList = TypingDecoderModel.bundled("en")

    static func plan(_ words: [String], slip: Slip, rng: inout SplitMix64) -> [Tap]? {
        var taps: [[Tap]] = words.map { $0.map(Tap.letter) }
        var spaces: [Tap?] = Array(repeating: .space, count: words.count)
        func pick(_ candidates: [Int]) -> Int? {
            candidates.isEmpty ? nil : candidates[Int(rng.next() % UInt64(candidates.count))]
        }
        // A slip that leaves a word ("chairs" -> "chair") isn't one anything could fix.
        func omit(in index: Int) -> Bool {
            let word = Array(words[index])
            let j = 1 + Int(rng.next() % UInt64(word.count - 1))
            var letters = word
            letters.remove(at: j)
            guard !isWord(letters) else { return false }
            taps[index] = letters.map(Tap.letter)
            return true
        }
        func swap(in index: Int) -> Bool {
            var letters = Array(words[index])
            let options = (1..<(letters.count - 1)).filter { letters[$0] != letters[$0 + 1] }
            guard let j = pick(options) else { return false }
            letters.swapAt(j, j + 1)
            guard !isWord(letters) else { return false }
            taps[index] = letters.map(Tap.letter)
            return true
        }
        let boundaries = Array(0..<(words.count - 1))
        switch slip {
        case .clean, .cleanTechnical:
            break
        case .bottomRowSpace:
            guard let i = pick(boundaries.filter { words[$0].count >= 2 && words[$0 + 1].count >= 3 }) else { return nil }
            spaces[i] = .bottomRowAboveBar
        case .bottomRowSpaceOmission:
            guard let i = pick(boundaries.filter { words[$0].count >= 2 && words[$0 + 1].count >= 5 }) else { return nil }
            spaces[i] = .bottomRowAboveBar
            guard omit(in: i + 1) else { return nil }
        case .bottomRowSpaceSwap:
            guard let i = pick(boundaries.filter { words[$0].count >= 2 && words[$0 + 1].count >= 5 }) else { return nil }
            spaces[i] = .bottomRowAboveBar
            guard swap(in: i + 1) else { return nil }
        case .missedSpaceOmission:
            guard let i = pick(boundaries.filter { words[$0].count >= 2 && words[$0 + 1].count >= 5 }) else { return nil }
            spaces[i] = nil
            guard omit(in: i + 1) else { return nil }
        case .straySpace:
            guard let i = pick(Array(words.indices).filter { words[$0].count >= 6 }) else { return nil }
            let letters = Array(words[i])
            let at = 2 + Int(rng.next() % UInt64(letters.count - 3))
            taps[i] = letters[..<at].map(Tap.letter) + [.space] + letters[at...].map(Tap.letter)
        }
        var out: [Tap] = []
        for (i, word) in taps.enumerated() {
            out += word
            if let space = spaces[i] { out.append(space) }
        }
        return out
    }

    /// Thumb noise: a fixed share of the key pitch, Gaussian, on every tap.
    static let noise = 0.13

    /// Where along the space bar a thumb taps it: around its middle, never off its ends.
    static func spread(_ rng: inout SplitMix64) -> CGFloat {
        CGFloat(min(0.3, max(-0.3, rng.gaussian() * 0.1)))
    }

    /// One keyboard, set up like the probe's: 402 pt wide, typing model off, no auto-capitals.
    @MainActor
    final class Keyboard {
        let buffer = KeyboardTextBuffer()
        let host: AfterwordKeyboardHost
        let window: UIWindow

        init() {
            let dictation = KeyboardDictationModel()
            dictation.hasFullAccess = true
            host = AfterwordKeyboardHost(buffer: buffer, model: dictation)
            host.prepareForField()
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: max(host.preferredHeight, 260)))
            host.view.frame = window.bounds
            window.addSubview(host.view)
            window.makeKeyAndVisible()
            host.keyboardDidAppear()
            host.view.layoutIfNeeded()
            host.keyboard.engine.autocorrect.typingLM = nil
            host.keyboard.engine.autoCapitalizes = false
        }

        /// An empty field, as if just focused.
        func reset() {
            buffer.replace(with: "")
            host.prepareForField()
            host.keyboard.engine.autocorrect.typingLM = nil
            host.keyboard.engine.autoCapitalizes = false
        }
    }

    func type(_ plan: [Tap], on keyboard: Keyboard, rng: inout SplitMix64) throws -> String {
        keyboard.reset()
        let host = keyboard.host
        let buffer = keyboard.buffer
        let engine = host.keyboard.engine
        let layout = engine.layout
        let bar = try XCTUnwrap(layout.key(.space)?.frame)
        var touch = 0
        var clock = 0.0
        for tap in plan {
            var point: CGPoint
            var frame: CGRect
            switch tap {
            case .letter(let c):
                frame = try XCTUnwrap(layout.key(.character(String(c)))?.frame, "missing key \(c)")
                point = CGPoint(x: frame.midX, y: frame.midY)
            case .space:
                frame = bar
                point = CGPoint(x: frame.midX + Self.spread(&rng) * frame.width, y: frame.midY)
            case .bottomRowAboveBar:
                // Aimed at the bar, landed on the letter above it, low on the key.
                let aim = bar.midX + Self.spread(&rng) * bar.width
                let row = layout.keys.filter { $0.row == 2 && $0.character?.first?.isLetter == true }
                let key = try XCTUnwrap(row.min { abs($0.frame.midX - aim) < abs($1.frame.midX - aim) })
                frame = key.frame
                point = CGPoint(x: key.frame.midX, y: key.frame.midY + key.frame.height * 0.3)
            }
            point.x += CGFloat(rng.gaussian() * Self.noise) * frame.width
            point.y += CGFloat(rng.gaussian() * Self.noise) * frame.height
            if case .bottomRowAboveBar = tap {
                // Still on the letter: low on it, not past its bottom edge.
                point.y = min(point.y, frame.maxY - 2)
            }
            touch += 1
            clock += 0.16
            host.keyboard.plane.began(id: touch, sample: KeyTouchSample(point: point, timestamp: clock))
            host.keyboard.plane.ended(id: touch, sample: KeyTouchSample(point: point, timestamp: clock + 0.05))
            if case .letter = tap { continue }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        return buffer.text.trimmingCharacters(in: .whitespaces)
    }

    /// Word-level edit distance.
    static func wordErrors(_ got: [String], _ want: [String]) -> Int {
        var row = Array(0...want.count)
        for (i, g) in got.enumerated() {
            var next = [i + 1] + Array(repeating: 0, count: want.count)
            for (j, w) in want.enumerated() {
                next[j + 1] = min(row[j + 1] + 1, next[j] + 1, row[j] + (g == w ? 0 : 1))
            }
            row = next
        }
        return row[want.count]
    }

    func run(limit: Int) throws -> [Slip: Result] {
        let sentences = try Self.sentences(limit: limit)
        let technical = try Self.sentences(limit: limit, suites: ["false-correction-traps-en"])
        var results: [Slip: Result] = [:]
        let keyboard = Keyboard()
        defer { keyboard.window.isHidden = true }
        for slip in Slip.allCases {
            var rng = SplitMix64(seed: 0xB0_0000 &+ UInt64(Slip.allCases.firstIndex(of: slip)!))
            var result = Result()
            for words in slip == .cleanTechnical ? technical : sentences {
                guard let plan = Self.plan(words, slip: slip, rng: &rng) else { continue }
                let got = try type(plan, on: keyboard, rng: &rng)
                let errors = Self.wordErrors(got.split(separator: " ").map { $0.lowercased() }, words)
                result.cases += 1
                if errors == 0 { result.exact += 1 }
                result.wordErrors += errors
                if errors > 0, result.samples.count < 12 {
                    result.samples.append("\(words.joined(separator: " ")) => \(got)")
                }
            }
            results[slip] = result
            print("AFTERWORD-MISS-BENCH \(slip.rawValue): exact \(result.exact)/\(result.cases), word errors \(result.wordErrors)")
            for sample in result.samples { print("AFTERWORD-MISS-BENCH   \(slip.rawValue) | \(sample)") }
        }
        return results
    }

    /// Gates (CBT-36): before DEC-21's Options 2 and 3 the classes read clean 79/80 (1 word
    /// error), clean technical 75/79 (6), bottom-row space 41/80, with a dropped letter 0/70,
    /// with a swap 0/78, missed space with a dropped letter 23/74, stray space 0/78. After:
    /// 79/80 (1), 75/79 (6), 78/80, 50/70, 69/78, 47/74, 50/78. A change may move these a
    /// little, never add a false correction.
    func testMissBench() throws {
        let results = try run(limit: 80)
        func exact(_ slip: Slip) -> Int { results[slip]?.exact ?? 0 }
        func errors(_ slip: Slip) -> Int { results[slip]?.wordErrors ?? .max }
        XCTAssertLessThanOrEqual(errors(.clean), 1, "false corrections in plain sentences")
        XCTAssertLessThanOrEqual(errors(.cleanTechnical), 6, "false corrections in code, brand and slang sentences")
        XCTAssertGreaterThanOrEqual(exact(.bottomRowSpace), 74)
        XCTAssertGreaterThanOrEqual(exact(.bottomRowSpaceOmission), 45)
        XCTAssertGreaterThanOrEqual(exact(.bottomRowSpaceSwap), 64)
        XCTAssertGreaterThanOrEqual(exact(.missedSpaceOmission), 42)
        XCTAssertGreaterThanOrEqual(exact(.straySpace), 45)
    }
}

/// A small seeded generator (SplitMix64) with Gaussian draws, so the bench is the same every run.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }

    mutating func gaussian() -> Double {
        let u = max(unit(), 1e-12), v = unit()
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
}
