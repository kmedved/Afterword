import AfterwordCore
import Foundation
import Synchronization
import Testing

@Suite("Automatic dictation and route diagnostics")
struct AutomaticDictationTests {
    @Test("AudioRouteDiagnostics formats Mac, iOS HQ BT, and WebKit routes without audio or text")
    func audioRouteDiagnosticsFormatting() {
        let iosDiag = AudioRouteDiagnostics(
            surface: "iphone-recorder",
            deviceName: "Subtle Voicebuds\nLine2",
            transport: "BluetoothHFP",
            hardwareSampleRate: 48_000,
            tapSampleRate: 48_000,
            tapChannels: 1,
            inputLatencyMs: 12.4,
            ioBufferMs: 5.3,
            btHighQualitySupported: true,
            btHighQualityEnabled: true,
            btHighQualityRequested: true
        )
        let line = iosDiag.logLine
        #expect(!line.contains("\n"))
        #expect(line.contains("route[iphone-recorder]"))
        #expect(line.contains("device=\"Subtle Voicebuds Line2\""))
        #expect(line.contains("transport=BluetoothHFP"))
        #expect(line.contains("hwSR=48000"))
        #expect(line.contains("tapSR=48000"))
        #expect(line.contains("ch=1"))
        #expect(line.contains("latencyMs=12.4"))
        #expect(line.contains("ioBufMs=5.3"))
        #expect(line.contains("btHQSupported=true"))
        #expect(line.contains("btHQEnabled=true"))
        #expect(line.contains("btHighQualityRequested=true"))

        let longName = String(repeating: "A", count: 120)
        #expect(AudioRouteDiagnostics.sanitize(longName)?.count == AudioRouteDiagnostics.maxLabelLength)
        #expect(AudioRouteDiagnostics.sanitize("   \n\t  ") == nil)

        // Unknown hardware sample rate must stay unknown instead of duplicating tapSampleRate.
        let webDiag = AudioRouteDiagnostics(
            surface: "keyboard-webkit",
            deviceName: nil,
            transport: "webkit",
            hardwareSampleRate: nil,
            tapSampleRate: 48_000,
            tapChannels: 1,
            inputLatencyMs: 5.0
        )
        #expect(webDiag.logLine.contains("hwSR=unknown"))
        #expect(webDiag.logLine.contains("tapSR=48000"))
    }

    @Test("Old mode settings are ignored, without overriding cleanup or in-keyboard capture")
    func retiredPreferences() throws {
        let old = Data(#"{"whisperMode":true,"preferBuiltInMicWithBluetooth":false,"tailPaddingMs":190,"captureMode":"automatic"}"#.utf8)
        var mac = try JSONDecoder().decode(MacDictationPreferences.self, from: old)
        #expect(mac.effectiveTailPaddingMs == 190)
        mac.cleanupTier = .localTagger
        #expect(mac.resolvedCleanupTier(forBundleID: "com.apple.MobileSMS") == .localTagger)
        mac.cleanupTier = .anthropicCloud
        #expect(mac.resolvedCleanupTier(forBundleID: "com.apple.MobileSMS", hasConfiguredCloudKey: true) == .anthropicCloud)

        let phone = try JSONDecoder().decode(KeyboardPreferences.self, from: old)
        #expect(KeyboardDictationRoute.resolve(
            hasFullAccess: true, captureMode: phone.captureMode, supportsInKeyboardCapture: true,
            inKeyboardUnavailable: false, isWarmSessionAvailable: false, memory: .allowed
        ) == .inKeyboard)
        for encoded in try [JSONEncoder().encode(mac), JSONEncoder().encode(phone)] {
            #expect(!String(decoding: encoded, as: UTF8.self).contains("whisperMode"))
            #expect(!String(decoding: encoded, as: UTF8.self).contains("preferBuiltInMicWithBluetooth"))
        }

        var record = TrainingDictationRecord(capturedAt: 1, source: .iosWarmSession, rawText: "Quiet")
        record.promptMode = "whisper"
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(TrainingDictationRecord.self, from: data) == record)
    }

    @Test("WhisperUtteranceDecoder decodes -55 dBFS quiet speech that normal -44.4 dBFS VAD drops")
    func quietFinalWithEmptyPreview() async throws {
        // Sine wave with peak 0.0020 (~-54 dBFS peak, RMS ~0.00141 ~-57 dBFS):
        // - Above -60 dBFS CohereLoopGuard digital silence floor (1e-3)
        // - Below the live preview speechFloorRMS (0.006).
        let sampleCount = 16_000 * 2
        let whisperSamples: [Float] = (0..<sampleCount).map { i in
            0.0020 * sinf(2 * .pi * 440 * Float(i) / 16_000)
        }
        #expect(!CohereLoopGuard.isSilent(whisperSamples[...]))

        // The HUD may miss the utterance.
        let liveCalls = Mutex(0)
        let live = LiveTranscriptionSession(
            configuration: .cohere2BDictation,
            decoder: { _, _ in
                liveCalls.withLock { $0 += 1 }
                return LiveTranscriptionDecodeResult(text: "should not decode")
            },
            onEvent: { _ in }
        )
        try await live.append(samples: whisperSamples)
        let liveSummary = try await live.finish()
        #expect(liveCalls.withLock { $0 } == 0)
        #expect(liveSummary.fullText.isEmpty)

        // Normal speech (-20 dBFS, peak 0.1) still decodes normally in LiveTranscriptionSession.
        let normalSamples: [Float] = (0..<sampleCount).map { i in
            0.1 * sinf(2 * .pi * 440 * Float(i) / 16_000)
        }
        let normalCalls = Mutex(0)
        let liveNormal = LiveTranscriptionSession(
            configuration: .cohere2BDictation,
            decoder: { _, _ in
                normalCalls.withLock { $0 += 1 }
                return LiveTranscriptionDecodeResult(text: "normal voice")
            },
            onEvent: { _ in }
        )
        try await liveNormal.append(samples: normalSamples)
        let normalSummary = try await liveNormal.finish()
        #expect(normalCalls.withLock { $0 } >= 1)
        #expect(normalSummary.fullText == "normal voice")

        // The final decoder must still receive the entire utterance at its original gain.
        let receivedChunks = Mutex<[[Float]]>([])
        let whisperText = try await WhisperUtteranceDecoder.decode(
            samples: whisperSamples,
            configuration: .cohere
        ) { pcm in
            receivedChunks.withLock { $0.append(pcm) }
            return "quiet whisper phrase"
        }
        let chunks = receivedChunks.withLock { $0 }
        #expect(whisperText == "quiet whisper phrase")
        #expect(chunks.count == 1)
        #expect(chunks[0] == whisperSamples)
    }

    @Test("WhisperUtteranceDecoder rejects digital silence below -60 dBFS without invoking decoder")
    func silenceRejectionBelowMinus60DBFS() async throws {
        // Peak 0.0005 (~-66 dBFS) < CohereLoopGuard.silencePeakThreshold (1e-3, -60 dBFS).
        let belowFloor: [Float] = (0..<16_000).map { i in
            0.0005 * sinf(2 * .pi * 300 * Float(i) / 16_000)
        }
        let pureZeros = [Float](repeating: 0, count: 16_000)
        let calls = Mutex(0)

        let out1 = try await WhisperUtteranceDecoder.decode(samples: belowFloor, configuration: .cohere) { _ in
            calls.withLock { $0 += 1 }
            return "hallucination"
        }
        let out2 = try await WhisperUtteranceDecoder.decode(samples: pureZeros, configuration: .parakeet) { _ in
            calls.withLock { $0 += 1 }
            return "hallucination"
        }
        #expect(out1.isEmpty)
        #expect(out2.isEmpty)
        #expect(calls.withLock { $0 } == 0)
    }

    @Test("WhisperUtteranceDecoder uses fixed-overlap chunking only above engine cap and stitches seam words")
    func fixedOverlapChunkingAndStitching() async throws {
        let config = WhisperUtteranceDecoder.Configuration(
            maxWindowSamples: 4 * 16_000,   // 4 s cap for fast test
            overlapSamples: 1 * 16_000,     // 1 s overlap -> 3 s stride
            minimumClipSamples: 0
        )
        // 7 s -> ranges: [0..<4s], [3s..<7s] (2 overlapping windows).
        let total = 7 * 16_000
        let ranges = WhisperUtteranceDecoder.windowRanges(totalSamples: total, configuration: config)
        #expect(ranges == [0..<(4 * 16_000), (3 * 16_000)..<(7 * 16_000)])

        let audio = [Float](repeating: 0.0025, count: total)
        let callIndex = Mutex(0)
        let stitched = try await WhisperUtteranceDecoder.decode(samples: audio, configuration: config) { _ in
            let idx = callIndex.withLock { i -> Int in
                let current = i
                i += 1
                return current
            }
            return idx == 0
                ? "I whispered this long sentence right across"
                : "right across the chunk boundary cleanly"
        }
        #expect(callIndex.withLock { $0 } == 2)
        #expect(stitched == "I whispered this long sentence right across the chunk boundary cleanly")

        // Short repeated words ("go" / "go") across a chunk seam must NOT collapse into one.
        #expect(WhisperUtteranceDecoder.stitchOverlappingChunks(["ready set go", "go now"]) == "ready set go go now")
        // CJK no-whitespace chunks deduplicate >= 3 overlapping boundary characters cleanly.
        #expect(WhisperUtteranceDecoder.stitchOverlappingChunks(["今天天气真的很好", "真的很好我们出去走走"]) == "今天天气真的很好我们出去走走")
    }

    @Test("A fast nine-word overlap and a phrase cut by the window each appear once")
    func overlapEdges() {
        let fast = "and we can do that when we get back"
        #expect(WhisperUtteranceDecoder.stitchOverlappingChunks(["Ready " + fast + ".", fast + " tomorrow."])
                == "Ready " + fast + " tomorrow.")
        #expect(WhisperUtteranceDecoder.stitchOverlappingChunks([
            "Finally, write up the numbers, and the", "Finally, write up the numbers so the team can check."
        ]) == "Finally, write up the numbers so the team can check.")
        #expect(WhisperUtteranceDecoder.stitchOverlappingChunks([
            "Turn it off", "Turn it on again"
        ]) == "Turn it off Turn it on again")
        #expect(WhisperUtteranceDecoder.stitchOverlappingChunks([
            "Please set the total to 5", "Please set the total to 6 instead."
        ]) == "Please set the total to 5 Please set the total to 6 instead.")
    }

    /// Window joins measured on 30 s windows cut every 1.7 s through a two-minute script: a word cut by the
    /// window edge was misheard on one side or both.
    @Test("A phrase beside a misheard cut word is joined once", arguments: [
        // Cohere 2.0 Nano
        ("without reading the documentation. I would rather have fewer choice.",
         "I would rather have fewer choices with better defaults",
         "without reading the documentation. I would rather have fewer choices with better defaults"),
        ("before you start rewriting half of the project. I also",
         "Writing half of the project. I also want to compare",
         "before you start rewriting half of the project. I also want to compare"),
        ("new speech model with the previous one on noisy recording.",
         "Model with the previous one on noisy recordings from the kitchen",
         "new speech model with the previous one on noisy recordings from the kitchen"),
        ("understand what the third option means without reading the document.",
         "Adoption means without reading the documentation. I would rather",
         "understand what the third option means without reading the documentation. I would rather"),
        ("means without reading the documentation. I would rather have few.",
         "Documentation. I would rather have fewer choices with better",
         "means without reading the documentation. I would rather have fewer choices with better"),
        ("their phone battery will be empty long before the trans.",
         "Battery will be empty long before the transfer completes. After that,",
         "their phone battery will be empty long before the transfer completes. After that,"),
        ("completes. After that, write a short summary of the change.",
         "That, write a short summary of the changes, including which tests",
         "completes. After that, write a short summary of the changes, including which tests"),
        ("write a short summary of the changes, including which test.",
         "The changes, including which tests you ran, how long",
         "write a short summary of the changes, including which tests you ran, how long"),
        // Cohere 2.0 (2B), where it differs
        ("before you start rewriting half of the project. I also.",
         "Writing half of the project. I also want to compare",
         "before you start rewriting half of the project. I also want to compare"),
        ("understand what the third option means without reading the document.",
         "Option means without reading the documentation. I would rather",
         "understand what the third option means without reading the documentation. I would rather"),
        ("needs my approval should reach me before Friday afternoon. Otherwise.",
         "For Friday afternoon, otherwise, it will have to wait",
         "needs my approval should reach me before Friday afternoon, otherwise, it will have to wait"),
        // The right window can end with the shared phrase.
        ("needs my approval should reach me before next Friday afternoon",
         "For next Friday afternoon.",
         "needs my approval should reach me before next Friday afternoon."),
    ])
    func clippedWordJoins(left: String, right: String, joined: String) {
        #expect(WhisperUtteranceDecoder.stitchOverlappingChunks([left, right]) == joined)
    }

    @Test("Words said twice across a window join both stay", arguments: [
        ("It was very", "very very good", "It was very very very good"),
        ("No no", "no thanks", "No no no thanks"),
        ("I know what I want.", "And what I want is a nap", "I know what I want. And what I want is a nap"),
        ("Check the front door.", "Then check the back door", "Check the front door. Then check the back door"),
        ("Please turn the light off", "Please turn the light on again", "Please turn the light off Please turn the light on again"),
        ("Please set the total to 5", "Please set the total to 6", "Please set the total to 5 Please set the total to 6"),
        ("We should call Maya", "We should call Max first", "We should call Maya We should call Max first"),
        // Two shared words are too few to set a differing one aside.
        ("Then we can", "We can't go", "Then we can We can't go"),
        ("should reach me before Friday afternoon.", "For Friday afternoon.", "should reach me before Friday afternoon. For Friday afternoon."),
        // This misheard cut isn't told apart from a repeated phrase, so nothing is dropped.
        ("a weak signal could be waiting for hours, and therefore.",
         "Signal could be waiting for hours, and their phone battery",
         "a weak signal could be waiting for hours, and therefore. Signal could be waiting for hours, and their phone battery"),
    ])
    func repeatedWordsAcrossAJoin(left: String, right: String, joined: String) {
        #expect(WhisperUtteranceDecoder.stitchOverlappingChunks([left, right]) == joined)
    }

    @Test("Push-to-talk emits full windows before release and only new audio triggers a tail")
    func incrementalWindows() {
        for config in [WhisperUtteranceDecoder.Configuration.cohere, .parakeet] {
            let size = config.maxWindowSamples
            let stride = size - config.overlapSamples
            let samples = (0..<(size + stride + 1)).map(Float.init)
            for count in [size - 1, size, size + 1, size + stride, samples.count] {
                var buffer = WhisperUtteranceDecoder.WindowBuffer(configuration: config)
                let first = buffer.append(samples[..<(size - 1)])
                #expect(first.isEmpty)
                var windows = buffer.append(samples[(size - 1)..<count])
                #expect(windows.count == (count >= size + stride ? 2 : count >= size ? 1 : 0))
                if let tail = buffer.takeTail() { windows.append(tail) }
                let expected = WhisperUtteranceDecoder.windowRanges(totalSamples: count, configuration: config)
                #expect(windows.count == expected.count)
                for (window, range) in zip(windows, expected) {
                    #expect(window.elementsEqual(samples[range]))
                }
                #expect(buffer.totalSamples == count)
            }
        }
    }
}
