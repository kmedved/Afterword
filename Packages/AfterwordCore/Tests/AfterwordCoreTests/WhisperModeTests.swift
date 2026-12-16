import AfterwordCore
import Foundation
import Synchronization
import Testing

@Suite("Whisper Mode & Route Diagnostics (DEC-42 Tier 1)")
struct WhisperModeTests {

    // MARK: - Stage 0: Privacy-Safe Route Diagnostics

    @Test("AudioRouteDiagnostics formats Mac, iOS HQ BT, and WebKit routes without audio or text")
    func audioRouteDiagnosticsFormatting() {
        let iosDiag = AudioRouteDiagnostics(
            surface: "iphone-warm",
            deviceName: "Subtle Voicebuds\nLine2",
            transport: "BluetoothHFP",
            hardwareSampleRate: 48_000,
            tapSampleRate: 48_000,
            tapChannels: 1,
            inputLatencyMs: 12.4,
            ioBufferMs: 5.3,
            btHighQualitySupported: true,
            btHighQualityEnabled: true,
            whisperMode: true
        )
        let line = iosDiag.logLine
        #expect(!line.contains("\n"))
        #expect(line.contains("route[iphone-warm]"))
        #expect(line.contains("device=\"Subtle Voicebuds Line2\""))
        #expect(line.contains("transport=BluetoothHFP"))
        #expect(line.contains("hwSR=48000"))
        #expect(line.contains("tapSR=48000"))
        #expect(line.contains("ch=1"))
        #expect(line.contains("latencyMs=12.4"))
        #expect(line.contains("ioBufMs=5.3"))
        #expect(line.contains("btHQSupported=true"))
        #expect(line.contains("btHQEnabled=true"))
        #expect(line.contains("whisperMode=true"))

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

    // MARK: - Stage 1 Mac PTT: Preferences, BT Mic Override, Cleanup & Tail

    @Test("MacDictationPreferences defaults whisperMode OFF and preserves tolerant decoding")
    func macPreferencesDefaultsAndDecoding() throws {
        let defaults = MacDictationPreferences()
        #expect(defaults.whisperMode == false)
        #expect(defaults.preferBuiltInMicWithBluetooth == true)
        #expect(defaults.effectivePreferBuiltInMicWithBluetooth == true)

        // Legacy JSON missing whisperMode decodes cleanly with whisperMode == false.
        let legacyJSON = Data(#"{"isEnabled":true,"preferBuiltInMicWithBluetooth":true,"tailPaddingMs":250}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(MacDictationPreferences.self, from: legacyJSON)
        #expect(decodedLegacy.whisperMode == false)
        #expect(decodedLegacy.effectivePreferBuiltInMicWithBluetooth == true)

        // Enabling whisperMode overrides Bluetooth built-in-mic preference and round-trips cleanly.
        var whisper = MacDictationPreferences()
        whisper.whisperMode = true
        whisper.preferBuiltInMicWithBluetooth = true
        #expect(whisper.effectivePreferBuiltInMicWithBluetooth == false)

        let encoded = try JSONEncoder().encode(whisper)
        let roundTripped = try JSONDecoder().decode(MacDictationPreferences.self, from: encoded)
        #expect(roundTripped.whisperMode == true)
        #expect(roundTripped.effectivePreferBuiltInMicWithBluetooth == false)
    }

    @Test("MacDictationPreferences keeps cleanup conservative in Whisper Mode while unchanged when off")
    func macWhisperCleanupConservative() {
        var prefs = MacDictationPreferences()
        prefs.cleanupTier = .localTagger
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.MobileSMS") == .localTagger)

        prefs.cleanupTier = .anthropicCloud
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.MobileSMS", hasConfiguredCloudKey: true) == .anthropicCloud)

        prefs.whisperMode = true
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.MobileSMS", hasConfiguredCloudKey: true) == .rulesOnly)

        prefs.cleanupTier = .localTagger
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.MobileSMS") == .rulesOnly)

        prefs.cleanupTier = .foundationModels
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.mail") == .rulesOnly)
    }

    @Test("MacWhisperTailPolicy records full bounded release tail in Whisper Mode and adaptive when off")
    func macReleaseTailPolicy() {
        let normal = MacWhisperTailPolicy.plan(tailPaddingMs: 250, whisperMode: false)
        #expect(normal.tailCapMs == 250)
        #expect(normal.bypassAdaptiveSpeechCutoff == false)

        let whisper = MacWhisperTailPolicy.plan(tailPaddingMs: 250, whisperMode: true)
        #expect(whisper.tailCapMs == 250)
        #expect(whisper.bypassAdaptiveSpeechCutoff == true)

        #expect(MacWhisperTailPolicy.plan(tailPaddingMs: 900, whisperMode: true).tailCapMs == 500)
        #expect(MacWhisperTailPolicy.plan(tailPaddingMs: -25, whisperMode: true).tailCapMs == 0)
    }

    // MARK: - Stage 1 Mac PTT: Bypassed Energy Gates, Whole-Utterance Decode & -60 dBFS Guard

    @Test("WhisperUtteranceDecoder decodes -55 dBFS quiet speech that normal -44.4 dBFS VAD drops")
    func quietWhisperBypassesEnergyGateWhileNormalUnchanged() async throws {
        // Sine wave with peak 0.0020 (~-54 dBFS peak, RMS ~0.00141 ~-57 dBFS):
        // - Above -60 dBFS CohereLoopGuard digital silence floor (1e-3)
        // - Below -52 dBFS MacDictationSpeechDetector threshold AND below -44.4 dBFS LiveTranscriptionSession speechFloorRMS (0.006)
        let sampleCount = 16_000 * 2
        let whisperSamples: [Float] = (0..<sampleCount).map { i in
            0.0020 * sinf(2 * .pi * 440 * Float(i) / 16_000)
        }
        #expect(!CohereLoopGuard.isSilent(whisperSamples[...]))

        // Non-regression when whisperMode == false: LiveTranscriptionSession drops -55 dBFS audio.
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

        // Whisper Mode: WhisperUtteranceDecoder decodes the entire -55 dBFS utterance in ONE pass
        // with exact un-normalized PCM (no gain scaling).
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

    // MARK: - Stage 1 iPhone: KeyboardPreferences, Warm Session Routing, silencePeak & Fallback Guard

    @Test("KeyboardPreferences defaults whisperMode OFF and preserves tolerant decoding")
    func keyboardPreferencesWhisperMode() throws {
        #expect(KeyboardPreferences.default.whisperMode == false)

        let legacyJSON = Data(#"{"captureMode":"automatic","warmEngine":"cohereNano"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(KeyboardPreferences.self, from: legacyJSON)
        #expect(decodedLegacy.whisperMode == false)

        var whisper = KeyboardPreferences.default
        whisper.whisperMode = true
        let roundTripped = try JSONDecoder().decode(KeyboardPreferences.self, from: try JSONEncoder().encode(whisper))
        #expect(roundTripped.whisperMode == true)
    }

    @Test("KeyboardDictationRoute routes iPhone Whisper Mode through Warm Session while keeping normal unchanged")
    func iOSWarmSessionRouting() {
        // Non-regression when whisperMode == false: automatic mode uses in-keyboard capture.
        #expect(
            KeyboardDictationRoute.resolve(
                hasFullAccess: true,
                captureMode: .automatic,
                supportsInKeyboardCapture: true,
                inKeyboardUnavailable: false,
                isWarmSessionAvailable: false,
                memory: .allowed,
                whisperMode: false
            ) == .inKeyboard
        )

        // Whisper Mode on + no warm session yet -> opens Afterword for Warm Session (never WebKit in-keyboard).
        #expect(
            KeyboardDictationRoute.resolve(
                hasFullAccess: true,
                captureMode: .automatic,
                supportsInKeyboardCapture: true,
                inKeyboardUnavailable: false,
                isWarmSessionAvailable: false,
                memory: .allowed,
                whisperMode: true
            ) == .openAppForWarmSession
        )

        // Whisper Mode on + warm session live -> uses warmSession directly.
        #expect(
            KeyboardDictationRoute.resolve(
                hasFullAccess: true,
                captureMode: .automatic,
                supportsInKeyboardCapture: true,
                inKeyboardUnavailable: false,
                isWarmSessionAvailable: true,
                memory: .allowed,
                whisperMode: true
            ) == .warmSession
        )

        // Full Access off still asks for Full Access even in Whisper Mode.
        #expect(
            KeyboardDictationRoute.resolve(
                hasFullAccess: false,
                captureMode: .automatic,
                supportsInKeyboardCapture: true,
                inKeyboardUnavailable: false,
                isWarmSessionAvailable: true,
                memory: .allowed,
                whisperMode: true
            ) == .needsFullAccess
        )
    }

    @Test("WarmDictationPolicy lowers silencePeak to 1e-3 in Whisper Mode and preserves 0.01 when off")
    func warmDictationSilencePeak() {
        #expect(WarmDictationPolicy.silencePeak == 0.01)
        #expect(WarmDictationPolicy.whisperSilencePeak == 1e-3)
        #expect(WarmDictationPolicy.silencePeakThreshold(whisperMode: false) == 0.01)
        #expect(WarmDictationPolicy.silencePeakThreshold(whisperMode: true) == 1e-3)

        let cap = WarmDictationPolicy.maxRecordingDuration
        // Quiet whisper peak 0.003 (-50 dBFS):
        // - Normal mode (0.01): discarded as silent (non-regression).
        // - Whisper Mode (1e-3): kept and finished!
        #expect(WarmDictationPolicy.capAction(elapsed: cap, loudestPeak: 0.003, whisperMode: false) == .cancelSilent)
        #expect(WarmDictationPolicy.capAction(elapsed: cap, loudestPeak: 0.003, whisperMode: true) == .finish)
        #expect(WarmDictationPolicy.isSilent(loudestPeak: 0.003, whisperMode: false) == true)
        #expect(WarmDictationPolicy.isSilent(loudestPeak: 0.003, whisperMode: true) == false)

        // Digital silence 0.0005 (-66 dBFS) < 1e-3: rejected even in Whisper Mode.
        #expect(WarmDictationPolicy.capAction(elapsed: cap, loudestPeak: 0.0005, whisperMode: true) == .cancelSilent)
        #expect(WarmDictationPolicy.isSilent(loudestPeak: 0.0005, whisperMode: true) == true)
    }

    @Test("KeyboardWhisperFallbackPolicy prevents silent Apple Speech fallback when Cohere Nano or Parakeet is installed")
    func keyboardWhisperFallbackPolicy() {
        // Normal mode (whisperMode == false): unchanged behavior.
        #expect(KeyboardWhisperFallbackPolicy.shouldWaitForModelLoad(
            selectedEngine: .cohereNano, appleSpeechInstalled: true, whisperMode: false
        ) == false)
        #expect(KeyboardWhisperFallbackPolicy.shouldWaitForModelLoad(
            selectedEngine: .cohereNano, appleSpeechInstalled: false, whisperMode: false
        ) == true)
        #expect(KeyboardWhisperFallbackPolicy.allowsAppleSpeechFallback(
            selectedEngine: .cohereNano, chosenModelInstalled: true, whisperMode: false
        ) == true)

        // Whisper Mode (whisperMode == true): always wait up to loadPatience and never silently fall back
        // to Apple Speech when Cohere Nano or Parakeet is installed.
        #expect(KeyboardWhisperFallbackPolicy.shouldWaitForModelLoad(
            selectedEngine: .cohereNano, appleSpeechInstalled: true, whisperMode: true
        ) == true)
        #expect(KeyboardWhisperFallbackPolicy.shouldWaitForModelLoad(
            selectedEngine: .parakeet, appleSpeechInstalled: true, whisperMode: true
        ) == true)
        #expect(KeyboardWhisperFallbackPolicy.allowsAppleSpeechFallback(
            selectedEngine: .cohereNano, chosenModelInstalled: true, whisperMode: true
        ) == false)
        #expect(KeyboardWhisperFallbackPolicy.allowsAppleSpeechFallback(
            selectedEngine: .parakeet, chosenModelInstalled: true, whisperMode: true
        ) == false)
        // If chosen model is NOT downloaded/eligible, fallback remains permitted.
        #expect(KeyboardWhisperFallbackPolicy.allowsAppleSpeechFallback(
            selectedEngine: .cohereNano, chosenModelInstalled: false, whisperMode: true
        ) == true)
    }
}
