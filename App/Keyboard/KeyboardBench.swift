#if AFTERWORD_BENCH
import AfterwordCore
import Foundation

/// Bench builds only (`AFTERWORD_BENCH`): runs the engines named in the App Group's
/// `bench/command.json` (`apple-speech`, Parakeet variant IDs, `cohere-nano`) over its fixture
/// WAVs inside the keyboard's own process, the way a dictation would, and appends one JSON line
/// per fixture to `bench/results-<run>.jsonl` with the raw and formatted text, timings, and
/// memory (`scripts/keyboard-bench` writes the command and fixtures and scores the results).
/// Before each fixture it notes it in `bench/progress-<run>.json`, so a keyboard iOS ended
/// mid-fixture is recorded as killed and the next keyboard resumes after it. Fixtures are test
/// audio with known transcripts, never dictation.
@MainActor
enum KeyboardBench {
    struct Command: Decodable {
        let run: String
        let engines: [String]
        let fixtures: [Fixture]
        /// Passes over the fixtures per engine (the first pass in a process pays first-run costs).
        let passes: Int?
    }

    struct Fixture: Decodable {
        let id: String
        let file: String
        let seconds: Double
    }

    private struct Progress: Codable {
        let engine: String
        let fixture: String
        let pass: Int
    }

    private static var isRunning = false
    /// A bench run owns the keyboard's models while it runs.
    static var isActive: Bool { isRunning }

    static var root: URL? {
        KeyboardBridge.appGroupIdentifier()
            .flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
            .map { $0.appendingPathComponent("Library/Application Support/bench", isDirectory: true) }
    }

    /// Starts the bench when a command is waiting and this run isn't done. `insert` types the
    /// completion marker into the host field.
    static func runIfRequested(insert: @escaping @MainActor (String) -> Void) {
        guard !isRunning, let root,
              let data = try? Data(contentsOf: root.appendingPathComponent("command.json")),
              let command = try? JSONDecoder().decode(Command.self, from: data) else { return }
        let done = root.appendingPathComponent("done-\(command.run)")
        guard !FileManager.default.fileExists(atPath: done.path) else { return }
        isRunning = true
        Task {
            await run(command, root: root)
            FileManager.default.createFile(atPath: done.path, contents: Data())
            isRunning = false
            insert("AFTERWORD-BENCH-DONE \(command.run)")
        }
    }

    private static func run(_ command: Command, root: URL) async {
        let results = root.appendingPathComponent("results-\(command.run).jsonl")
        let progressURL = root.appendingPathComponent("progress-\(command.run).json")
        var finished = Set<String>()
        if let text = try? String(contentsOf: results, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let engine = object["engine"] as? String, let fixture = object["fixture"] as? String,
                      let pass = object["pass"] as? Int else { continue }
                finished.insert("\(engine)|\(fixture)|\(pass)")
            }
        }
        // The keyboard that wrote this progress note ended before finishing its fixture.
        if let data = try? Data(contentsOf: progressURL),
           let killed = try? JSONDecoder().decode(Progress.self, from: data),
           !finished.contains("\(killed.engine)|\(killed.fixture)|\(killed.pass)") {
            append(results, [
                "engine": killed.engine, "fixture": killed.fixture, "pass": killed.pass,
                "error": "keyboard process ended during this fixture",
            ])
            finished.insert("\(killed.engine)|\(killed.fixture)|\(killed.pass)")
        }
        let fixtures = root.appendingPathComponent("fixtures", isDirectory: true)
        let start = KeyboardParakeet.memory()
        append(results, ["event": "keyboard", "limitMB": KeyboardParakeet.mb(start.limit), "footprintMB": KeyboardParakeet.mb(start.footprint)])
        for engine in command.engines {
            let pending = (1...max(1, command.passes ?? 1)).flatMap { pass in
                command.fixtures.map { (pass, $0) }
            }.filter { !finished.contains("\(engine)|\($0.1.id)|\($0.0)") }
            guard !pending.isEmpty else { continue }
            if engine != "apple-speech" {
                guard await load(engine, results: results) else { continue }
            }
            for (pass, fixture) in pending {
                if let note = try? JSONEncoder().encode(Progress(engine: engine, fixture: fixture.id, pass: pass)) {
                    try? note.write(to: progressURL, options: .atomic)
                }
                let row = await measure(engine, fixture: fixture, pass: pass, url: fixtures.appendingPathComponent(fixture.file))
                append(results, row)
            }
            if engine != "apple-speech" {
                // A second load comes from Core ML's compiled copy, as in every later keyboard process.
                await unload(engine)
                if await load(engine, results: results, event: "reload") {
                    await unload(engine)
                }
            }
        }
        try? FileManager.default.removeItem(at: progressURL)
    }

    /// Loads a Parakeet variant or Cohere Nano (`cohere-nano`), waiting for it (a first load
    /// compiles for the Neural Engine). Loading one unloads the other.
    private static func load(_ engine: String, results: URL, event: String = "load") async -> Bool {
        let before = KeyboardParakeet.memory()
        let started = ContinuousClock.now
        let loaded: Bool
        let state: String
        if engine == KeyboardCohereNano.engineID {
            KeyboardCohereNano.shared.warmUp()
            while KeyboardCohereNano.shared.state == .loading, started.duration(to: .now) < .seconds(240) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            loaded = KeyboardCohereNano.shared.isLoaded
            state = "\(KeyboardCohereNano.shared.state)"
        } else {
            KeyboardParakeet.shared.warmUp(variant: engine)
            while case .loading = KeyboardParakeet.shared.state, started.duration(to: .now) < .seconds(240) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            loaded = KeyboardParakeet.shared.loadedVariant == engine
            state = "\(KeyboardParakeet.shared.state)"
        }
        let after = KeyboardParakeet.memory()
        var row: [String: Any] = [
            "event": event, "engine": engine, "seconds": seconds(started.duration(to: .now)),
            "footprintBeforeMB": KeyboardParakeet.mb(before.footprint), "footprintAfterMB": KeyboardParakeet.mb(after.footprint),
            "availableAfterMB": KeyboardParakeet.mb(after.available), "neuralRiseMB": KeyboardParakeet.mb(after.neural - before.neural),
            "limitMB": KeyboardParakeet.mb(after.limit),
        ]
        if !loaded { row["error"] = state }
        append(results, row)
        return loaded
    }

    private static func unload(_ engine: String) async {
        if engine == KeyboardCohereNano.engineID {
            await KeyboardCohereNano.shared.unload()
        } else {
            await KeyboardParakeet.shared.unload()
        }
    }

    private static func measure(_ engine: String, fixture: Fixture, pass: Int, url: URL) async -> [String: Any] {
        let sampler = FootprintSampler()
        sampler.start()
        let before = KeyboardParakeet.memory()
        let started = ContinuousClock.now
        var row: [String: Any] = ["engine": engine, "fixture": fixture.id, "pass": pass, "audioSeconds": fixture.seconds]
        do {
            let raw: String
            if engine == "apple-speech" {
                guard #available(iOS 26.0, *) else { throw BenchError.unavailable("needs iOS 26") }
                do {
                    raw = try await KeyboardSpeechEngine.transcribe(url, hints: [])
                } catch KeyboardSpeechEngine.Failure.empty {
                    raw = ""
                }
            } else if engine == KeyboardCohereNano.engineID {
                switch await KeyboardCohereNano.shared.transcribe(url, audioSeconds: fixture.seconds) {
                case .success(let transcript): raw = transcript.text
                case .failure(let unavailable): throw BenchError.unavailable(unavailable.reason)
                }
            } else {
                switch await KeyboardParakeet.shared.transcribe(url, audioSeconds: fixture.seconds, variant: engine) {
                case .success(let transcript): raw = transcript.text
                case .failure(let unavailable): throw BenchError.unavailable(unavailable.reason)
                }
            }
            row["recognitionMs"] = milliseconds(started.duration(to: .now))
            let formatted = DictationFormatter.format(raw, style: .polished)
            row["totalMs"] = milliseconds(started.duration(to: .now))
            row["raw"] = raw
            row["formatted"] = formatted
        } catch {
            row["error"] = "\(error)"
            row["recognitionMs"] = milliseconds(started.duration(to: .now))
        }
        let peak = sampler.stop()
        let after = KeyboardParakeet.memory()
        row["footprintBeforeMB"] = KeyboardParakeet.mb(before.footprint)
        row["footprintPeakMB"] = KeyboardParakeet.mb(peak.footprint)
        row["availableMinMB"] = KeyboardParakeet.mb(peak.available)
        row["footprintAfterMB"] = KeyboardParakeet.mb(after.footprint)
        row["limitMB"] = KeyboardParakeet.mb(after.limit)
        return row
    }

    private enum BenchError: Error, CustomStringConvertible {
        case unavailable(String)
        var description: String {
            switch self {
            case .unavailable(let reason): "unavailable: \(reason)"
            }
        }
    }

    private static func append(_ url: URL, _ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func seconds(_ duration: Duration) -> Double { milliseconds(duration) / 1_000 }
}

/// The highest footprint and lowest headroom while a fixture runs, sampled every 10 ms.
private final class FootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var footprint = 0
    private var available = Int.max
    private var timer: DispatchSourceTimer?

    func start() {
        record()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.record() }
        timer.resume()
        self.timer = timer
    }

    private func record() {
        let memory = KeyboardParakeet.memory()
        lock.withLock {
            footprint = max(footprint, memory.footprint)
            if memory.available > 0 { available = min(available, memory.available) }
        }
    }

    func stop() -> (footprint: Int, available: Int) {
        timer?.cancel()
        timer = nil
        record()
        return lock.withLock { (footprint, available == Int.max ? 0 : available) }
    }
}
#endif
