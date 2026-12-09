# Afterword — Agent & Fresh-Session Handoff

Use this file to orient a fresh session immediately without re-discovering prior design work.

## Project Goal

**Afterword** is a personal self-contained native Apple recording and local transcription suite across **Apple Watch, iPhone, and Mac** (replacing external transcription apps completely):
- Record audio reliably on any of the three devices (including Watch wrist-down out of phone range with an ultra-simple "just press record" UI, and iPhone locked), or import external audio and video files (`.mp4`/`.mov`/Photos/iOS Share Sheet) on Mac and iPhone.
- Move audio automatically between devices via WatchConnectivity (Watch → iPhone) and private CloudKit (iPhone ↔ Mac).
- Transcribe locally on **both Mac and iPhone** with zero external dependencies using built-in **Apple Speech (`SpeechAnalyzer`/`SpeechTranscriber`)**, built-in Apple Neural Engine **NVIDIA Parakeet TDT (`FluidAudio`)**, built-in **Cohere Transcribe 2 (2B) & 2.0 Nano** on Mac (`Apache 2.0` — native **Metal 4 GPU** backend on macOS 26+ with pure-Swift safetensors conversion and GPU 10 ms alignment heads, adapted from MIT `cohere-metal`, with automatic 8-bit Core ML fallback quantized by FluidVoice), and built-in in-process **CoreML Whisper (`WhisperKit` via `argmaxinc/argmax-oss-swift`)** with on-device model downloads and management, opt-in non-destructive **Background Noise Cleaner (`LocalVQE`)**, opt-in **On-Device Speaker Identification (`OfflineDiarizerManager`)** with clickable color+text speaker badges & inline CloudKit-synced renaming, inline **multi-engine transcript diff view**, opt-in **live Mac recording transcription**, plus **Plain Text / Timestamped / SRT / WebVTT / Markdown / Versioned JSON** copy & export.
- Keep one designated always-on Mac (e.g., Mac Studio) running automatic background transcription (**Auto-transcribe on this Mac** on), while laptops and iPhone keep automatic background queuing off and still record, import, browse, search, play, export, clean noise, identify speakers, and transcribe locally on demand.
- Keep **Apple Watch** as a lightweight thin recording client (no local transcription or heavy ML dependencies on watchOS).
- **v2 dictation:** system-wide **Mac push-to-talk** (hold Right Option, speak, release → text inserted where the cursor is; see [docs/MAC_DICTATION.md](docs/MAC_DICTATION.md)) and the iPhone **Afterword Keyboard**, replacing Aqua Voice, Hex, and Superwhisper.

## Current Repo State

- **Design consensus locked:** See [SPEC.md](SPEC.md) for the architecture, [docs/DECISIONS.md](docs/DECISIONS.md) for empirical evidence and rejected alternatives, and [docs/V2_DICTATION_ROADMAP.md](docs/V2_DICTATION_ROADMAP.md) for the planned **v2** roadmap to replace **Hex, Superwhisper, and Aqua Voice** with system-wide dictation (Mac push-to-talk first, cleanup modes that run on-device by default with opt-in text-only cloud cleanup, CloudKit-synced personal dictionary, and iOS 26+ in-keyboard dictation with a warm-session fallback; no Action Button dependency).
- **Shared core tested:** `Packages/AfterwordCore` (Swift 6, 272 passing Swift Testing unit tests across 41 suites covering models, word-level Myers `TranscriptDiff`, speaker alignment & renaming, conflict merges, SHA-256 digests, local repository & tombstones, Watch outbox/inbox/ledger, persisted transcription queue with crash-loop guard and graceful shutdown, Apple Speech engine, built-in `ParakeetModelCatalog` (including CC BY 4.0 Fluid Speech Pro), `CohereModelCatalog` (Metal 4 GPU & 8-bit Core ML fallback + `SHA256SUMS` parser), pure-Swift `SafetensorsFile` & `CohereMetalModelConverter` + `CohereMelFilterbank`, & `WhisperModelCatalog`, engine-agnostic `LiveTranscriptionSession` streaming state machine, Plain Text / Timestamped / SRT / WebVTT / Markdown / versioned JSON export & parsers, read-only `afterword` CLI including `--engine cohere` and `afterword dictation last`, plus dictation formatting, `SoundAlikeSpelling` phonetic dictionary matching with literal-token/length/lexicon guards & 64-case reference quality scorer + 210k-word `/usr/share/dict/words` sweep, coding symbols (`SpokenCodeSymbols`), `.gitignore`-aware `ProjectVocabularyScanner`, per-entry `DictationSyncLedger`, the keyboard's App Group bridge with `flock`-serialized pending-recording persistence & `KeyboardLastDictationStatus`, handoff authentication, and warm-session policy, and Mac push-to-talk's state machine, tolerant preferences including `.automatic` (smart best-installed autorouting default), `.cohere2B`, `.cohereNano`, and opt-in `editModeEnabled = false`, per-app profiles, dictation pipeline with cleanup engines / custom modes / Terminal-blocked Select-to-Rewrite Edit Mode / post-LLM dictionary restoration / Anthropic prompt-cached client + fail-closed privacy deny-list + `.verbatim` cleanup bypass, stage timings and latency stats, and text-only history), and `Packages/AfterwordKeyboardKit` (Hex's everyday keyboard synced to Hex `dev` `0bc0d8db` with typing policy H1, on-device **Smart context autocorrect** via the downloaded HexTypingLM-38M model, `KeyboardDictationDelivery`, `KeyboardPendingRecordingStore`, `KeyboardCaptureChunkLedger`, `KeyboardWAVRepair`, `KeyboardLastDictationTelemetry`, `KeyboardCommonWordChecker`, and opt-in `KeyboardLivePreview`; see [UPSTREAM.md](Packages/AfterwordKeyboardKit/UPSTREAM.md) and `scripts/sync-hex-keyboard.py`; 42 Swift Testing tests across 13 suites plus 5 XCTest `SmartAutocorrectTests`, 2 of them opt-in with the model's release zip, run on an iOS Simulator with `xcodebuild test -scheme AfterwordKeyboardKit`, or all 6 repo checks at once via `./scripts/verify-all.sh`).
- **Multi-target app built & hardware-verified on Mac:** `Afterword.xcodeproj` (`Afterword-Mac`, `Afterword-iPhone`, embedded `Afterword-Watch`, embedded `Afterword-Share`, and embedded `Afterword-Keyboard`) and `App/` (`AudioCaptureService` with parallel 16 kHz live tap on Mac leaving v1 `.aac` untouched, `MacLiveRecordingTranscriber`, `AudioImportService`, `SharedInboxService`, `AudioPlaybackService`, `WatchTransferService`, two-zone `AfterwordCloudSync` including `Library`-zone dictation dictionary & profile sync, `AudioCacheManager`, `AudioDenoiseService`, `SpeakerDiarizationService`, `ParakeetTranscriptionEngine`, `CohereTranscriptionEngine` + `CohereMetalRunner` (Metal 4 GPU Nano & 2B + GPU 10 ms alignment heads) + `CohereCoreMLRunner` fallback + `CohereModelStore`, `WhisperKitTranscriptionEngine`, shared `TranscriptionCoordinator`, `LoginItemService`, and native Mac/iPhone/Watch/Share/Keyboard SwiftUI views including Mac inline multi-engine transcript diff view). Signed Release Mac app is installed at `/Applications/Afterword.app`.
- **v2 Mac push-to-talk built & hardware-verified on Mac Studio (`Mac17,14`) & M5 Hub (`Mac17,7`) (Phases 1, 2, 4, & 5):** `App/Mac/Dictation/` (controller with `MacEnglishWordChecker` mid-sentence casing & `Library`-zone CloudKit `DictationProjectSymbols` sync from M5 Hub's 5 pinned repos → 200 multi-part symbols live on Mac Studio, start-on-press mic capture with adaptive tail and built-in-mic-on-Bluetooth policy, dedicated warm Parakeet / live Metal 4 GPU Cohere 2.0 (2B) & 2.0 Nano with key-down GPU clock wake / Apple Speech engines, optional CTC 110M `MacVocabularyBooster`, active `CGEventTap` hotkey with Hold Space to Mute, verified AX insertion or transient pasteboard paste with rich-clipboard restore + remote-viewer `520 ms` sync profile for `Darko Viewer` / Screen Sharing / Chrome Remote Desktop including Paste Last browser window-title reads, ⌃⌥⌘V Paste Last, single-owner `flock`, on-device Apple Foundation Models + loopback Local LLM + opt-in text-only Keychain BYOK Claude Opus 5.5 cleanup + opt-in Select-to-Rewrite Edit Mode off by default & Terminal-blocked, HUD pill, Settings → Dictation, menu bar card). Hardware-verified on Mac Studio (default engine **Cohere 2.0 2B Metal 4 GPU**; reproducible 40-prompt G2 bench: WER `17.57% → 8.11%`, exact tokens `36.2% → 62.1%`, `0/8` prose false rewrites, `44 ms` p95; G1 idle latency `85–111 ms` p95; 9-app cross-app matrix including `T3 Code`, `Claude Desktop`, `Terminal`, `Terminal SSH → M5`, and live two-Mac `Darko Viewer → M5`; `--verify-cleanup` warm passes; signed `.aac` `SIGKILL` + mid-frame truncation + 6/6 tombstone anti-resurrection check via `scripts/verify-mac-aac-crash.sh`; live CPU-load + literal selection-replacement verification; `autoTranscribeOnThisMac = false` on Studio, `true` on M5 hub). Architecture, invariants, phases, and gates: [docs/MAC_DICTATION.md](docs/MAC_DICTATION.md).
- **iPhone in-keyboard dictation engines (measured on a physical iPhone Duo & smoke-tested on iPhone 17 Pro Max):** the keyboard transcribes in its own process with Cohere Nano (8 GB+ iPhones) or Parakeet V2, from models in the App Group, with Apple Speech while they load; **overnight 11.5-hour eviction without reinstall proved Cohere Nano reloads from OS Core ML cache in `0.3 s` (`24–36 MB / 177 MB`) with `typing model` in `0.09–0.14 s` so the first dictation routes directly to Nano**; hardened with sticky warm-session Paste offers, durable retry-save-before-WAV-delete + `KeyboardWAVRepair`, `protectedTerms` mid-sentence casing, 1,024-chunk WebCapture drain, immediate `keyboardWillHide` flush, non-blocking local-engine readiness, "Last dictation" engine/latency row, persistent Retry/Paste strip actions, opt-in live word preview (off by default, 96/64 MB memory guard), and opt-in host-app warm-session AI cleanup (`FoundationModels` + BYOK Claude, off by default, zero weights in keyboard extension). Signed Release builds (with `PrivacyInfo.xcprivacy` in all 5 targets and complete `THIRD_PARTY_NOTICES.md` + in-app Acknowledgements) are installed on Mac Studio, M5 Hub, iPhone Duo, and iPhone 17 Pro Max (`WCSession` + CloudKit `Library` sync verified on both iPhones). Results and method: [docs/DECISIONS.md §10–11](docs/DECISIONS.md).
- **Not verified yet:** Physical Apple Watch Ultra 3 wrist-down Spike 0 hardware pass with the debugger detached (plus physical Duo live-preview memory/UI pass once unlocked again, live Chrome Remote Desktop row, and Production CloudKit schema deploy including `DictationProjectSymbols`).

## Immediate Next Step: Physical Hardware Verification (Spike 0 Checklist)

Before treating v1 as daily-driver ready, verify the hardware-only behaviors on physical devices with the **debugger detached** (attached debuggers prevent watchOS/iOS suspension).

Follow the 9-step verification checklist in [SPEC.md](SPEC.md#spike-0-first-day-once-full-xcode-is-installed) and the decision-tree fallback rules in [docs/DECISIONS.md](docs/DECISIONS.md#spike-0-decision-gates--fallbacks):
1. Record physical iPhone and Apple Watch OS versions and verify signing on the paid Apple Developer team with shared CloudKit container and pinned environment.
2. Prove crash-safe capture + kill test on Watch, iPhone, and Mac (ADTS `.aac` first; CBR `.caf` or `AVAudioEngine` + `AVAudioFile` fallback).
3. Prove 15-min wrist-down Watch capture + interruption handling.
4. Prove 45-min playback seek, `SpeechAnalyzer`, and built-in `WhisperKit` on the captured ADTS `.aac` format.
5. Prove Watch → locked iPhone `WCSession.transferFile` handoff, SHA-256 check, ingest ledger, and Watch audio reclaim.
6. Prove signed Mac app (Hardened Runtime + CloudKit + Push) launched **outside Xcode** (from Finder / Login Item).
7. Prove two-zone CloudKit (`Library` + `Audio`) round trip with a 150 MB `CKAsset` and iPhone `Library`-only fetch scope.
8. Prove soft delete + immediate purge tombstone fencing against stale transcripts and late Watch retries.
9. Prove built-in `WhisperKit` CoreML model download, offline reload, and 30-min transcription speed/memory on both Mac (`Large v3 Turbo`) and physical iPhone (`Large v3 Turbo Compact`).

## Five Non-Negotiable Invariants

Do **not** regress any of these without explicit new evidence:
1. **Never capture only into a close-written-index format** (`.m4a` and AAC-in-`.caf` both lose 100% of audio on `SIGKILL`).
2. **Watch deletes local audio only AFTER persisting a receipt to disk**, and the iPhone sends that receipt only AFTER synchronously taking file ownership in `didReceive`, verifying SHA-256, and durably committing audio + ingest ledger.
3. **Syncing metadata to the iPhone must never download audio as a side effect** (enforced via separate CloudKit `Library` and `Audio` zones).
4. **Deleted recordings cannot resurrect**—enforced server-side by soft delete (`trashedAt`) → permanent stripped tombstone (`deletedAt`) + conditional/create-only saves (`.ifServerRecordUnchanged`), plus the iPhone permanent ingest ledger.
5. **No silent engine fallback** when an explicit engine ID is requested; the local transcription queue persists its in-flight attempt with `attemptId` fencing and a 2-crash loop guard.

## Useful Commands

```bash
# One-command full local verification gate (notices parity, PrivacyInfo.xcprivacy, CloudKitSchema.ckdb parity, Core + KeyboardKit tests, Mac/iPhone/Watch/Bench builds)
./scripts/verify-all.sh

# App Store (iOS+Watch) & notarized Developer ID (Mac) preflight and unsigned archive dry-runs (see docs/RELEASE_PIPELINE.md)
./scripts/release-preflight.sh
./scripts/release-archive.sh ios --dry-run && ./scripts/release-archive.sh mac --dry-run

# Run core unit tests (with full Xcode selected)
cd Packages/AfterwordCore && swift test

# Mac crash-safe .aac SIGKILL recovery & tombstone fencing check
scripts/verify-mac-aac-crash.sh <signed-Debug-Afterword-Mac-binary>

# Mac push-to-talk latency gate (G1), 40-prompt coding-accuracy gate (G2), & 150-pair cleanup comparison
scripts/dictation-fixtures.sh && scripts/dictation-bench.sh <DerivedData>/Build/Products/Debug/Afterword-Mac.app/Contents/MacOS/Afterword-Mac 10 [--contend]
scripts/dictation-g2-bench.sh <DerivedData>/Build/Products/Debug/Afterword-Mac.app/Contents/MacOS/Afterword-Mac --dictation-engine cohere2B
./scripts/dictation-cleanup-bench.sh

# iPhone keyboard tests, including the real Smart context autocorrect model (opt-in zip)
cd Packages/AfterwordKeyboardKit && TEST_RUNNER_HEX_TYPING_LM_ZIP=/path/to/HexTypingLM-38M-v1-fp16.zip xcodebuild test -scheme AfterwordKeyboardKit -destination 'platform=iOS Simulator,name=iPhone 17'

# Build iPhone + embedded Watch apps for Simulator
xcodebuild -project Afterword.xcodeproj -scheme Afterword-iPhone -destination 'generic/platform=iOS Simulator' build
```
