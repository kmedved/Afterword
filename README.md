# Afterword

Personal self-contained audio recorder, local on-device transcription suite, and system-wide dictation app for Apple Watch, iPhone, and Mac — built with native **Apple Speech (`SpeechTranscriber`)**, native Metal 4 GPU **Cohere Transcribe 2 (2B) & 2.0 Nano**, embedded Apple Neural Engine **NVIDIA Parakeet TDT / Fluid Speech Pro (`FluidAudio`)**, embedded CoreML **Whisper (`WhisperKit`)**, built-in **Background Noise Cleaner (`LocalVQE`)**, built-in **On-Device Speaker Identification (`OfflineDiarizerManager`)**, system-wide **Mac push-to-talk dictation**, and the everyday iPhone **Afterword Keyboard**, with zero external app dependencies.

In personal builds, the iPhone keyboard, iPhone Warm Session, and Automatic Mac dictation can
stream eligible dictations to the paired M5 Max hub while you speak. At Stop, the hub's Cohere 2B
races the on-device recognizer. Macs already using Cohere 2B transcribe locally. When a dictation
qualifies for cloud cleanup, the hub can return the cleaned text in the same response. See
[docs/TRAINING_CAPTURE.md](docs/TRAINING_CAPTURE.md) for routing and deadlines.

## Documentation

- [AGENTS.md](AGENTS.md) — Quick-start handoff for fresh coding sessions (where things are, non-negotiable invariants, how to check a change)
- [SPEC.md](SPEC.md) — Recording and transcription architecture (capture, WatchConnectivity, CloudKit zones, local engines, files on disk) and the hardware checks still open
- [docs/DECISIONS.md](docs/DECISIONS.md) — Architecture decision record, empirical crash-test & benchmark evidence, rejected alternatives, and hardware fallback gates
- [docs/MAC_DICTATION.md](docs/MAC_DICTATION.md) — Mac push-to-talk architecture, invariants, phases, and Mac Studio verification results
- [docs/CALL_RECORDING.md](docs/CALL_RECORDING.md) — Recording calls on a Mac: capture, detection, Me/Others transcription, and what is still to be checked in a live call
- [docs/NOTES.md](docs/NOTES.md) — Notes: Markdown files beside the recordings, their sync, and the `afterword notes` commands
- [docs/PRIVATE.md](docs/PRIVATE.md) — The Private section: sealed recordings and notes, their key, moving, and sync
- [docs/TRAINING_CAPTURE.md](docs/TRAINING_CAPTURE.md) — Training Capture and the hub Mac (personal builds only)
- [docs/ASR_BENCH.md](docs/ASR_BENCH.md), [docs/IMPORT.md](docs/IMPORT.md) — Speech-engine bench, imported recordings
- [docs/RELEASE_PIPELINE.md](docs/RELEASE_PIPELINE.md) — Personal device builds, App Store (iOS + Watch) and notarized Developer ID (Mac) releases, and the CloudKit Production schema

## Layout

- `Afterword.xcodeproj` — Multi-target Xcode project (`Afterword-Mac`, `Afterword-iPhone`, embedded `Afterword-Watch`, embedded `Afterword-Share` iOS Share Extension, embedded `Afterword-Keyboard` iOS Keyboard Extension, and embedded `Afterword-iPhoneWidgets` record control, Lock Screen widget and recording Live Activity) linked to `Packages/AfterwordCore`, `Packages/AfterwordKeyboardKit`, `FluidInference/FluidAudio` (Parakeet, LocalVQE denoiser, offline diarizer), and `argmaxinc/argmax-oss-swift` (WhisperKit) on Mac & iPhone only so Watch and the Share Extension stay lightweight
- `App/` — Platform layer and native SwiftUI apps:
  - `App/Config/` — Signing template (`Signing.xcconfig`; put your local `DEVELOPMENT_TEAM` in gitignored `Signing.local.xcconfig`), `Distribution.xcconfig`, `CloudKitSchema.ckdb`, Info.plists, `PrivacyInfo.xcprivacy`, and entitlements (including `group.com.kmedved.afterword` App Group for iPhone ↔ Share & Keyboard Extensions)
  - `App/Shared/` — Crash-safe audio capture (`ADTS .aac` / CBR `.caf` / `AVAudioEngine`), audio & video-to-audio import (`AudioImportService`), playback with click-to-seek, hardened `WCSession` Watch↔iPhone bridge, two-zone `CKSyncEngine` (`Library` + `Audio`) with on-demand iPhone audio fetch and LRU cache, built-in `AudioDenoiseService` (`LocalVQE`), built-in `SpeakerDiarizationService`, built-in `CohereTranscriptionEngine` (native Metal 4 GPU, Q8/Q4), `ParakeetTranscriptionEngine`, `WhisperKitTranscriptionEngine`, shared `TranscriptionCoordinator`, and `AfterwordStore`
  - `App/ShareExtension/` — Lightweight iOS Share Extension (`Afterword-Share`) that takes audio, video, text, links and files from other apps into the App Group's inbox (`ShareInbox`), as recordings or notes, sealed when they are for Private
  - `App/Keyboard/` — Everyday iOS QWERTY + in-keyboard dictation extension (`Afterword-Keyboard`) backed by `Packages/AfterwordKeyboardKit` (Cohere Nano / Parakeet V2 / Apple Speech in-keyboard dictation + permanent warm-session fallback, `HexTypingLM-38M` Smart autocorrect, Fast Local / Foundation Models / BYOK cloud cleanup)
  - `App/iPhoneWidgets/` — The iPhone's recording intents (Siri, Shortcuts, Action Button), Control Center and Lock Screen record buttons, and recording Live Activity, without an App Group
  - `App/Mac/` — Launch at Login, system-wide push-to-talk dictation (`App/Mac/Dictation/`), call recording (`App/Mac/Calls/`), library window (Copy/Export Plain Text, Timestamped, SRT, WebVTT, Markdown, and versioned JSON; inline multi-engine transcript diff; Import Audio or Video; clickable speaker badges with inline renaming; live recording transcription), menu bar extra, and Settings
  - `App/iPhone/` & `App/Watch/` — Native iOS library/player/local transcription/Files & Photos video import/Share Sheet export/speaker pills/Dictation & Keyboard Settings and ultra-simple "just press record" watchOS recorder/outbox UI
- `Packages/AfterwordCore` — Shared Swift 6 package (models, word-level diff, speaker names & alignment, SHA-256 digests, local recording repository & tombstones, Watch outbox/inbox/ledger sync, persisted transcription queue, Apple Speech / Cohere / Parakeet / Whisper catalogs & Metal safetensors converter, streaming live-transcription state machine, dictation pipeline/formatter/cleanup/dictionary/sync, export/parsers, notes, and the `afterword` CLI, which only writes notes)
- `Packages/AfterwordKeyboardKit` — iOS everyday QWERTY typing engine, `HexTypingLM-38M` Smart context autocorrect, literal-field policy, and in-keyboard dictation capture/delivery bridge

## Building & Testing

```bash
# Full local verification gate (privacy manifest, CloudKit schema parity, script tests,
# Core + KeyboardKit tests, and Mac / iPhone / Watch builds)
./scripts/verify-all.sh

# Run core unit tests
cd Packages/AfterwordCore && swift test

# Build Mac app (unsigned CLI check)
xcodebuild -project Afterword.xcodeproj -scheme Afterword-Mac -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build

# Build iPhone + embedded Watch + Share + Keyboard Extensions for Simulator
xcodebuild -project Afterword.xcodeproj -scheme Afterword-iPhone -destination 'generic/platform=iOS Simulator' build
```

For signed builds with CloudKit + Push on your Apple Developer team, create a gitignored `App/Config/Signing.local.xcconfig`:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
```
