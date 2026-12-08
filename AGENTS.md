# Afterword — Agent & Fresh-Session Handoff

Use this file to orient a fresh session immediately without re-discovering prior design work.

## Project Goal

**Afterword** is a personal self-contained native Apple recording and local transcription suite across **Apple Watch, iPhone, and Mac** (replacing external transcription apps completely):
- Record audio reliably on any of the three devices (including Watch wrist-down out of phone range with an ultra-simple "just press record" UI, and iPhone locked), or import external audio and video files (`.mp4`/`.mov`/Photos/iOS Share Sheet) on Mac and iPhone.
- Move audio automatically between devices via WatchConnectivity (Watch → iPhone) and private CloudKit (iPhone ↔ Mac).
- Transcribe locally on **both Mac and iPhone** with zero external dependencies using built-in **Apple Speech (`SpeechAnalyzer`/`SpeechTranscriber`)**, built-in Apple Neural Engine **NVIDIA Parakeet TDT (`FluidAudio`)**, and built-in in-process **CoreML Whisper (`WhisperKit` via `argmaxinc/argmax-oss-swift`)** with on-device model downloads and management, opt-in non-destructive **Background Noise Cleaner (`LocalVQE`)**, opt-in **On-Device Speaker Identification (`OfflineDiarizerManager`)** with clickable color+text speaker badges & inline CloudKit-synced renaming, plus **Plain Text / Timestamped / SRT / WebVTT / Markdown / Versioned JSON** copy & export.
- Keep one designated always-on Mac (e.g., Mac Studio) running automatic background transcription (**Auto-transcribe on this Mac** on), while laptops and iPhone keep automatic background queuing off and still record, import, browse, search, play, export, clean noise, identify speakers, and transcribe locally on demand.
- Keep **Apple Watch** as a lightweight thin recording client (no local transcription or heavy ML dependencies on watchOS).
- **v2 dictation:** system-wide **Mac push-to-talk** (hold Right Option, speak, release → text inserted where the cursor is; see [docs/MAC_DICTATION.md](docs/MAC_DICTATION.md)) and the iPhone **Afterword Keyboard**, replacing Aqua Voice, Hex, and Superwhisper.

## Current Repo State

- **Design consensus locked:** See [SPEC.md](SPEC.md) for the architecture, [docs/DECISIONS.md](docs/DECISIONS.md) for empirical evidence and rejected alternatives, and [docs/V2_DICTATION_ROADMAP.md](docs/V2_DICTATION_ROADMAP.md) for the planned **v2** roadmap to replace **Hex, Superwhisper, and Aqua Voice** with system-wide dictation (Mac push-to-talk first, cleanup modes that run on-device by default with opt-in text-only cloud cleanup, CloudKit-synced personal dictionary, and iOS 26+ in-keyboard dictation with a warm-session fallback; no Action Button dependency).
- **Shared core tested:** `Packages/AfterwordCore` (Swift 6, 202 passing Swift Testing unit tests across 26 suites covering models, speaker alignment & renaming, conflict merges, SHA-256 digests, local repository & tombstones, Watch outbox/inbox/ledger, persisted transcription queue with crash-loop guard and graceful shutdown, Apple Speech engine, built-in `ParakeetModelCatalog` (including CC BY 4.0 Fluid Speech Pro) & `WhisperModelCatalog`, Plain Text / Timestamped / SRT / WebVTT / Markdown / versioned JSON export & parsers, read-only `afterword` CLI, plus dictation formatting and the keyboard's App Group bridge, handoff authentication, and warm-session policy, and Mac push-to-talk's state machine, tolerant preferences, per-app profiles, dictation pipeline with cleanup slot, stage timings and latency stats, and text-only history), and `Packages/AfterwordKeyboardKit` (15 tests across 5 suites, run on an iOS Simulator with `xcodebuild test -scheme AfterwordKeyboardKit`).
- **Multi-target app built & hardware-verified on Mac:** `Afterword.xcodeproj` (`Afterword-Mac`, `Afterword-iPhone`, embedded `Afterword-Watch`, and embedded `Afterword-Share` iOS Share Extension) and `App/` (`AudioCaptureService`, `AudioImportService` with `AVAssetReader` video-to-audio extraction & stereo downmix, `SharedInboxService`, `AudioPlaybackService`, `WatchTransferService`, two-zone `AfterwordCloudSync`, `AudioCacheManager`, `AudioDenoiseService` (`LocalVQE` v1.3/v1.2 streaming 85/15 speech-preserving denoiser + peak-safe active-speech normalization), `SpeakerDiarizationService` (disk-backed Pyannote + WeSpeaker VBx), `ParakeetTranscriptionEngine` (with word-level speaker alignment) + `ParakeetModelStore`, `WhisperKitTranscriptionEngine` + `WhisperKitModelStore`, shared `TranscriptionCoordinator` with iOS single-model memory discipline, `LoginItemService`, and native Mac/iPhone/Watch/Share SwiftUI views). Signed Release Mac app is installed at `/Applications/Afterword.app` with live CloudKit (`Library` + `Audio`) sync verified and all local engines + denoiser (`0.586 s` / `RTF 0.048` on 12.1 s noisy audio, 0 ms drift) + word-aligned diarizer (`0.669 s` on 32 s 2-speaker clip, 4/4 turns exact) + `.mov` video extraction verified live on Mac. Signed Release `Afterword-iPhone.app` + embedded `Afterword-Watch.app` + embedded `Afterword-Share.appex` are built and ready to install once a physical iPhone is connected.
- **v2.1 Mac push-to-talk built:** `App/Mac/Dictation/` (controller, start-on-press mic capture with adaptive tail and built-in-mic-on-Bluetooth policy, dedicated warm Parakeet/Apple Speech engine with phrase decoding, active `CGEventTap` hotkey with Hold Space to Mute, verified AX insertion or transient pasteboard paste with full restore, ⌃⌥⌘V Paste Last, single-owner `flock`, HUD pill, Settings → Dictation, menu bar card). Gate G1 latency: `scripts/dictation-fixtures.sh` + `scripts/dictation-bench.sh` (DEBUG `--verify-dictation`). Architecture, invariants, phases, and gates: [docs/MAC_DICTATION.md](docs/MAC_DICTATION.md).
- **Not verified yet:** Physical iPhone & Apple Watch hardware pass with the debugger detached (awaiting USB connection to deploy the signed iPhone+Watch build).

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
# Run core unit tests (with full Xcode selected)
cd Packages/AfterwordCore && swift test

# Build Mac app (unsigned CLI check)
xcodebuild -project Afterword.xcodeproj -scheme Afterword-Mac -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build

# Mac push-to-talk latency gate (G1): fixtures, then the bench against a Debug Mac build
scripts/dictation-fixtures.sh && scripts/dictation-bench.sh <DerivedData>/Build/Products/Debug/Afterword-Mac.app/Contents/MacOS/Afterword-Mac 10 [--contend]

# Build iPhone + embedded Watch apps for Simulator
xcodebuild -project Afterword.xcodeproj -scheme Afterword-iPhone -destination 'generic/platform=iOS Simulator' build
```
