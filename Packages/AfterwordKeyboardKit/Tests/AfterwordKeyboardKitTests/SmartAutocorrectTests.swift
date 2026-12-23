import AfterwordCore
import Foundation
import QuartzCore
import UIKit
import XCTest
@testable import AfterwordKeyboardKit

/// Hex's autocorrect upgrades (anomalyco/hex #3488 typing policy and #3499 Smart context
/// autocorrect), ported into Afterword's keyboard.
@MainActor
final class SmartAutocorrectTests: XCTestCase {
    private struct Item: Decodable {
        let id: String
        let category: String
        let typed: String
        let focus_index: Int
        let focus_typed: String
        let focus_expected: String
    }

    /// Hex's independently authored policy suites (CC0-1.0, `tools/typing-lm/eval-suites`),
    /// replayed the way Hex's `TypingPolicyStrataTests` does: the focus word's taps at its keys'
    /// centres, decided on space, then revised once the next word is in. Every literal trap
    /// (code and CLI tokens, URLs, paths, handles, `camelCase`, `snake_case`, chat slang) must
    /// stay exactly as typed.
    /// Settings promises the typing model never reads password, one-time code, card or address
    /// fields; `TypingJournal.allows` (which gates it and learning alike) must block them all.
    func testTypingModelNeverReadsCredentialCardOrAddressFields() {
        let promised: [UITextContentType] = [
            .password, .newPassword, .oneTimeCode,
            .creditCardNumber, .creditCardSecurityCode, .creditCardExpiration, .creditCardExpirationMonth,
            .creditCardExpirationYear, .creditCardName, .creditCardType,
            .fullStreetAddress, .streetAddressLine1, .streetAddressLine2, .addressCity, .addressState,
            .addressCityAndState, .postalCode, .countryName, .sublocality,
        ]
        for type in promised {
            XCTAssertTrue(TypingJournal.blockedContentTypes.contains(type), type.rawValue)
        }
    }

    /// A download cancelled as it starts still finishes. (The writer also keeps a completion
    /// that lands before it starts waiting, which Hex's waited on forever; that ordering is
    /// timing-dependent, so this guards cancellation in general rather than reproducing it.)
    func testTypingModelDownloadCancelledAsItStartsFinishes() async throws {
        let model = TypingLMModelStore.pinned
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubArchiveProtocol.self]
        let session = URLSession(configuration: configuration)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for attempt in 0..<60 {
            let partial = folder.appendingPathComponent("\(attempt).partial")
            let fetch = Task.detached {
                try await PinnedModelInstaller.download(model, to: partial, session: session)
            }
            fetch.cancel()
            let finished = expectation(description: "cancelled fetch \(attempt) finished")
            Task.detached {
                _ = await fetch.result
                finished.fulfill()
            }
            await fulfillment(of: [finished], timeout: 5)
        }
    }

    func testPolicySuitesLeaveLiteralTokensAlone() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("TypingPolicySuites", isDirectory: true)
        let model = try XCTUnwrap(TypingDecoderModel.bundled("en"))
        let keys = try XCTUnwrap(TypingDecoder.Keys(layout: KeyboardLayout(width: 402)))
        var literalTraps = 0
        for suite in ["false-correction-traps-en", "missed-space-en", "contested-context-en"] {
            let data = try String(contentsOf: folder.appendingPathComponent(suite + ".jsonl"), encoding: .utf8)
            var correct = 0, total = 0
            for line in data.split(separator: "\n") {
                let item = try JSONDecoder().decode(Item.self, from: Data(line.utf8))
                let ac = AutocorrectEngine(checker: SystemTextChecker(), learnedWords: LearnedWordsStore(defaults: nil))
                ac.decoder = TypingDecoder(model: model)
                ac.decoderKeys = keys
                ac.decoderTaps = item.focus_typed.lowercased().compactMap { keys.centres[$0] }
                let words = item.typed.split(separator: " ").map(String.init)
                let before = words.prefix(item.focus_index + 1).joined(separator: " ")
                let fix = ac.replacementOnSpace(beforeInput: before, field: .text, autocorrectionType: .default)
                var actual = fix?.replacement ?? item.focus_typed
                let revisedBefore = fix.map { String(before.dropLast($0.original.count)) + $0.replacement } ?? before
                if !actual.contains(" "), !item.focus_typed.contains("'"), item.focus_index + 1 < words.count,
                   let revision = ac.revision(of: actual, before: revisedBefore, next: words[item.focus_index + 1],
                                              field: .text, autocorrectionType: .default) {
                    actual = revision
                }
                total += 1
                if actual.lowercased() == item.focus_expected.lowercased() { correct += 1 }
                if item.focus_expected == item.focus_typed {
                    literalTraps += 1
                    XCTAssertEqual(actual.lowercased(), item.focus_typed.lowercased(), "literal trap \(item.id) (\(item.category))")
                } else if suite == "missed-space-en" {
                    XCTAssertEqual(actual.lowercased(), item.focus_expected.lowercased(), "missed space \(item.id) (\(item.category))")
                }
            }
            print("AFTERWORD-TYPING-POLICY \(suite): \(correct)/\(total)")
            if suite == "false-correction-traps-en" {
                XCTAssertEqual(correct, total, "All false-correction literal traps must stay untouched")
            } else if suite == "missed-space-en" {
                XCTAssertEqual(correct, total, "All missed-space positive joins must split and all compound negatives must stay untouched")
            }
        }
        XCTAssertGreaterThan(literalTraps, 200)
    }

    /// Installs the release from a zip on disk, as a download that has every byte already.
    static func install(zip path: String, root: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: TypingLMModelStore.pinned.partialURL(in: root))
        return try await PinnedModelInstaller.install(TypingLMModelStore.pinned, root: root)
    }

    /// The pinned release itself, through everything Afterword's download does after its last
    /// byte: the zip must be the pinned file (size and digest), unpack with nothing left over,
    /// compile, and load in the keyboard's runtime, which then answers a word boundary and a
    /// clause. Opt-in (it needs the 70 MB zip): run with
    /// `TEST_RUNNER_HEX_TYPING_LM_ZIP=/path/to/HexTypingLM-38M-v1-fp16.zip`.
    func testTypingModelReleaseInstallsFromItsZipAndAnswers() async throws {
        guard let path = ProcessInfo.processInfo.environment["HEX_TYPING_LM_ZIP"], !path.isEmpty else {
            throw XCTSkip("set TEST_RUNNER_HEX_TYPING_LM_ZIP to the release's zip")
        }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("typing-release-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let release = TypingLMModelStore.release
        let root = scratch.appendingPathComponent("models", isDirectory: true)
        let started = CACurrentMediaTime()
        let target = try await Self.install(zip: path, root: root)
        let installSeconds = CACurrentMediaTime() - started
        let installed = try XCTUnwrap(TypingLMModelStore.installed(in: target, release: release, requiresMarker: true))
        XCTAssertEqual(installed.model.lastPathComponent, release.compiledName)
        // 16-bit weights, so the keyboard's first load fits a 131 MB keyboard limit.
        XCTAssertEqual(installed.quantization, "fp16")
        let mb = TypingLMBudget.megabyte
        XCTAssertTrue(TypingLMBudget.allowsLoad(footprint: 33 * mb, available: 98 * mb, firstLoad: true, quantization: installed.quantization))
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: target.path)),
            [release.compiledName, "tokenizer.json", "tokenizer.hxtk", "metadata.json", "LICENSES.md", ".complete"]
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [TypingLMModelStore.folderName], "the zip and the staging folder are gone")
        let tokenizer = try XCTUnwrap(TypingLMTokenizer(url: installed.tokenizer))
        XCTAssertEqual(tokenizer.vocabSize, 48_128)

        let suite = "SmartAutocorrectTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = KeyboardNeuralLM(execution: .immediate, locate: { installed }, shared: defaults, local: defaults, requiresNeuralEngine: false)
        let loadStarted = CACurrentMediaTime()
        model.warmUp()
        XCTAssertEqual(model.status, .ready)
        let loadSeconds = CACurrentMediaTime() - loadStarted

        // Going forward: after "how can we fix", "this" far ahead of "thus".
        model.prefetchBoundary(leftContext: "how can we fix ")
        let odds = try XCTUnwrap(model.snapshot(leftContext: "how can we fix "))
        let this = try XCTUnwrap(odds.logProb(of: "this")), thus = try XCTUnwrap(odds.logProb(of: "thus"))
        XCTAssertGreaterThan(this - thus, 6)
        // Looking back: the apostrophe the letters leave out, once the next word says so.
        let answered = expectation(description: "clause")
        final class Answer: @unchecked Sendable { var gain = 0.0 }
        let answer = Answer()
        model.scoreClause(left: "it was my ", candidates: ["moms", "mom's"], right: "birthday") { scores in
            answer.gain = (scores?["mom's"] ?? -.infinity) - (scores?["moms"] ?? 0)
            answered.fulfill()
        }
        await fulfillment(of: [answered], timeout: 10)
        XCTAssertGreaterThan(answer.gain, 3)
        print(String(
            format: "AFTERWORD-TYPING-LM-RELEASE bytes=%lld quantization=%@ install=%.2fs load=%.2fs this-thus=%.1f moms=%.1f on-disk=%lld",
            release.bytes, installed.quantization ?? "?", installSeconds, loadSeconds, this - thus, answer.gain,
            PinnedModelInstaller.bytesOnDisk(target)
        ))
        model.unload()
        XCTAssertGreaterThan(PinnedModelInstaller.remove(TypingLMModelStore.pinned, root: root), 60_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    /// The model through the keys themselves: real-word typos typed into Afterword's mounted
    /// keyboard with an off-centre tap (as a thumb drifts), then the rest of the sentence. With
    /// the model answering, the word goes right ("thus" → "this" once "before" is in; "moms" →
    /// "mom's"); sentences right as typed stay as typed. Opt-in: needs the release's zip
    /// (`TEST_RUNNER_HEX_TYPING_LM_ZIP`), installed here through Afterword's own installer.
    func testKeysCorrectRealWordTyposWithTheTypingModel() async throws {
        guard let path = ProcessInfo.processInfo.environment["HEX_TYPING_LM_ZIP"], !path.isEmpty else {
            throw XCTSkip("set TEST_RUNNER_HEX_TYPING_LM_ZIP to the release's zip")
        }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("typing-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let root = scratch.appendingPathComponent("models", isDirectory: true)
        let target = try await Self.install(zip: path, root: root)
        let installed = try XCTUnwrap(TypingLMModelStore.installed(in: target, requiresMarker: true))
        let suite = "SmartAutocorrectKeys-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = KeyboardNeuralLM(execution: .immediate, locate: { installed }, shared: nil, local: defaults, requiresNeuralEngine: false)
        model.warmUp()
        XCTAssertEqual(model.status, .ready)
        defer { model.unload() }

        struct Case {
            var prefix: String
            var typed: String
            var rest: String
            var want: String
            /// The tap at `index` lands `alpha` of the way toward `toward`'s key.
            var drift: (index: Int, toward: Character, alpha: CGFloat)? = nil
        }
        let cases: [Case] = [
            .init(prefix: "how can we fix ", typed: "thus", rest: "before the release ", want: "how can we fix this before the release ", drift: (2, "i", 0.36)),
            .init(prefix: "my ", typed: "moms", rest: "birthday is tomorrow ", want: "my mom's birthday is tomorrow "),
            .init(prefix: "it was cold and ", typed: "thus", rest: "we stayed inside ", want: "it was cold and thus we stayed inside ", drift: (2, "i", 0.36)),
            .init(prefix: "both ", typed: "moms", rest: "were there ", want: "both moms were there "),
        ]

        @MainActor func run(with typingModel: KeyboardNeuralLM?) throws -> [String] {
            var results: [String] = []
            for item in cases {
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
                let engine = host.keyboard.engine
                engine.autocorrect.typingLM = typingModel
                engine.autoCapitalizes = false
                var touch = 0
                @MainActor func tap(_ character: Character, toward: Character? = nil, alpha: CGFloat = 0) throws {
                    let key: KeyKind = character == " " ? .space : .character(String(character))
                    let frame = try XCTUnwrap(engine.layout.key(key)?.frame, "missing key \(character)")
                    var point = CGPoint(x: frame.midX, y: frame.midY)
                    if let toward, let other = engine.layout.key(.character(String(toward)))?.frame {
                        point.x += (other.midX - point.x) * alpha
                        point.y += (other.midY - point.y) * alpha
                    }
                    touch += 1
                    engine.touchBegan(id: touch, at: point)
                    engine.touchEnded(id: touch, at: point)
                }
                for character in item.prefix { try tap(character) }
                for (index, character) in item.typed.enumerated() {
                    if let drift = item.drift, drift.index == index {
                        try tap(character, toward: drift.toward, alpha: drift.alpha)
                    } else {
                        try tap(character)
                    }
                }
                try tap(" ")
                for character in item.rest { try tap(character) }
                // The look-back answer lands on the main queue a moment later.
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                window.isHidden = true
                // Smart punctuation curls the apostrophe ("mom’s"); compare the plain text.
                results.append(SmartPunctuation.plain(buffer.text))
            }
            return results
        }
        let with = try run(with: model)
        let without = try run(with: nil)
        let right = { (got: [String]) in zip(cases, got).filter { $0.0.want == $0.1 }.count }
        print("AFTERWORD-TYPING-LM-KEYS with=\(right(with))/\(cases.count) without=\(right(without))/\(cases.count) got=\(with)")
        XCTAssertEqual(with, cases.map(\.want))
        XCTAssertGreaterThan(right(with), right(without), "the model reads what the word pairs can't")
    }
}

/// Serves a 4 KB stand-in for the typing model's zip, without the network.
private final class StubArchiveProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(count: 4096))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
