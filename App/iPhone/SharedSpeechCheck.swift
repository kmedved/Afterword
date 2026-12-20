#if os(iOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import Foundation

/// Owner builds only. Launched with `AFTERWORD_SHARED_SPEECH_CHECK=<run>` (`devicectl device
/// process launch --environment-variables`), the app does what T3 Tabs does with the
/// shared-speech App Group (DEC-72) and writes `check/<run>/result.json` there:
/// - disk: removes the shared Cohere Nano copy, then mirrors it again, reading the volume's free
///   space before and after (an APFS clone costs about nothing; a real copy costs Nano's size);
/// - transcription: using only the shared group and AfterwordCore's public API, loads Cohere Nano
///   from `models/cohere-nano-v1`, transcribes every `check/<run>/clips/*.wav`, and formats each
///   with `formatting.json`, `vocabulary.json` and the shared word lists, the way T3 Tabs will,
///   then deletes the clips (copies of the owner's recordings).
enum SharedSpeechCheck {
    static var run: String? {
        guard let value = ProcessInfo.processInfo.environment["AFTERWORD_SHARED_SPEECH_CHECK"],
              TrainingCapture.isValidID(value) else { return nil }
        return value
    }

    static func start(log: AppLog) {
        guard let run else { return }
        Task.detached(priority: .userInitiated) {
            // Let the launch mirrors finish first.
            try? await Task.sleep(for: .seconds(15))
            await perform(run: run, log: log)
        }
    }

    private struct Report: Encodable {
        struct Disk: Encodable {
            var nanoAllocatedBytes: Int64
            var freeBeforeBytes: [Int64]
            var freeAfterBytes: [Int64]
            var mirrored: Bool
        }

        struct Clip: Encodable {
            var name: String
            var raw: String
            var formatted: String
            var ms: Int
            var error: String?
        }

        var run: String
        var startedAt: Double
        var disk: Disk?
        var loadMs: Int?
        var loadError: String?
        var style: String
        var vocabularyTerms: Int
        var nanoVersion: String?
        var cleanupTier: String?
        var clips: [Clip] = []
        var finishedAt: Double = 0
    }

    private static func perform(run: String, log: AppLog) async {
        guard let container = SharedSpeechExport.containerURL() else {
            log.warning("Shared-speech check \(run): no shared-speech App Group")
            return
        }
        let folder = container.appendingPathComponent("Library/Application Support/check/\(run)", isDirectory: true)
        log.info("Shared-speech check \(run) started")

        // Disk: the shared copy's cost.
        var disk: Report.Disk?
        if let privateNano = CohereNanoModelStore.installed()?.directory {
            await SharedSpeechModels.parakeetMirror.removeCohereNano(log: log)
            try? await Task.sleep(for: .seconds(3))
            let before = await freeSamples(container)
            let mirrored = await SharedSpeechModels.parakeetMirror.mirrorCohereNano(log: log)
            try? await Task.sleep(for: .seconds(3))
            let after = await freeSamples(container)
            disk = Report.Disk(nanoAllocatedBytes: allocatedBytes(privateNano), freeBeforeBytes: before, freeAfterBytes: after, mirrored: mirrored)
        }

        // Transcription: the shared group only, as T3 Tabs sees it.
        let formatting = SharedSpeechExport.readFormatting(from: SharedSpeechExport.formattingFileURL(in: container)) ?? .fallback
        let vocabulary = SharedSpeechExport.readVocabulary(from: SharedSpeechExport.vocabularyFileURL(in: container)) ?? DictationVocabulary()
        let words = SharedSpeechExport.commonEnglishWords(in: container)
        var report = Report(run: run, startedAt: Date().timeIntervalSince1970, disk: disk, style: formatting.style.rawValue, vocabularyTerms: vocabulary.cleanedTerms.count)
        report.nanoVersion = SharedSpeechExport.cohereNanoVersion(in: container)
        report.cleanupTier = formatting.cleanupTier
        var runner: CohereNanoRunner?
        if let installed = SharedSpeechExport.installedCohereNano(in: container) {
            let start = ContinuousClock.now
            do {
                runner = try CohereNanoRunner(installed: installed)
                report.loadMs = milliseconds(since: start)
            } catch {
                report.loadError = error.localizedDescription
            }
        } else {
            report.loadError = "no complete Cohere Nano in the shared-speech group"
        }
        let clipsFolder = folder.appendingPathComponent("clips", isDirectory: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: clipsFolder.path)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
        if let runner {
            for name in names {
                let start = ContinuousClock.now
                do {
                    let raw = try runner.transcribe(audioURL: clipsFolder.appendingPathComponent(name), verbatim: formatting.style == .verbatim)
                    let formatted = DictationFormatter.format(
                        raw,
                        style: formatting.style,
                        vocabulary: vocabulary,
                        options: formatting.options,
                        isCommonWord: { words.isCommonEnglishWord($0) }
                    )
                    report.clips.append(.init(name: name, raw: raw, formatted: formatted, ms: milliseconds(since: start)))
                } catch {
                    report.clips.append(.init(name: name, raw: "", formatted: "", ms: milliseconds(since: start), error: error.localizedDescription))
                }
            }
        }
        report.finishedAt = Date().timeIntervalSince1970
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try encoder.encode(report).write(to: folder.appendingPathComponent("result.json"), options: .atomic)
            log.info("Shared-speech check \(run) finished: \(report.clips.count) clips")
            // The clips are copies of the owner's recordings, in a group another app reads.
            try? FileManager.default.removeItem(at: clipsFolder)
        } catch {
            log.warning("Shared-speech check \(run) couldn't write its result: \(error.localizedDescription)")
        }
    }

    private static func freeSamples(_ url: URL) async -> [Int64] {
        var samples: [Int64] = []
        for _ in 0..<3 {
            if let free = SharedSpeechModels.volumeFreeBytes(at: url) { samples.append(free) }
            try? await Task.sleep(for: .seconds(1))
        }
        return samples
    }

    private static func allocatedBytes(_ folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
#endif
