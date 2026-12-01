# Afterword

Personal self-contained audio recorder and local on-device transcription suite for Apple Watch, iPhone, and Mac — built with native **Apple Speech (`SpeechTranscriber`)**, embedded Apple Neural Engine **NVIDIA Parakeet TDT (`FluidAudio`)**, embedded CoreML **Whisper (`WhisperKit`)**, built-in **Background Noise Cleaner (`LocalVQE`)**, and built-in **On-Device Speaker Identification (`OfflineDiarizerManager`)**, with zero external app dependencies.

## Documentation

- [AGENTS.md](AGENTS.md) — Quick-start handoff for fresh coding sessions (current status, hardware verification checklist, non-negotiable invariants)
- [SPEC.md](SPEC.md) — Consensus product and technical specification (capture, WatchConnectivity, two-zone CloudKit, built-in Apple Speech + Parakeet + WhisperKit + LocalVQE denoiser + Pyannote/WeSpeaker diarizer on Mac & iPhone, thin Apple Watch client)
- [docs/DECISIONS.md](docs/DECISIONS.md) — Architecture decision record, empirical crash-test evidence, rejected alternatives, and hardware fallback gates
- [docs/V2_DICTATION_ROADMAP.md](docs/V2_DICTATION_ROADMAP.md) — Planned v2 roadmap to replace Hex, Superwhisper, and Aqua Voice: Mac push-to-talk dictation, cleanup modes (on-device by default, opt-in text-only cloud), personal dictionary, and iOS 26+ in-keyboard dictation

## Layout

- `Afterword.xcodeproj` — Multi-target Xcode project (`Afterword-Mac`, `Afterword-iPhone`, embedded `Afterword-Watch`, and embedded `Afterword-Share` iOS Share Extension) linked to `Packages/AfterwordCore`, `FluidInference/FluidAudio` (Parakeet, LocalVQE denoiser, offline diarizer), and `argmaxinc/argmax-oss-swift` (WhisperKit) on Mac & iPhone only so Watch and the Share Extension stay lightweight
- `App/` — Platform layer and native SwiftUI apps:
  - `App/Config/` — Signing template (`Signing.xcconfig`; put your local `DEVELOPMENT_TEAM` in gitignored `Signing.local.xcconfig`), Info.plists, and entitlements (including `group.com.kmedved.afterword` App Group for iPhone ↔ Share Extension)
  - `App/Shared/` — Crash-safe audio capture (`ADTS .aac` / CBR `.caf` / `AVAudioEngine`), audio & video-to-audio import (`AudioImportService` with `AVAssetReader` track extraction & stereo downmix), App Group `SharedInboxService`, playback with click-to-seek, hardened `WCSession` Watch↔iPhone bridge, two-zone `CKSyncEngine` (`Library` + `Audio`) with on-demand iPhone audio fetch and LRU cache, built-in `AudioDenoiseService` (`LocalVQE` 85/15 speech-preserving streaming denoiser with peak-safe normalization), built-in `SpeakerDiarizationService` (disk-backed Pyannote + WeSpeaker VBx), built-in `ParakeetTranscriptionEngine` (with word-level speaker turn alignment), built-in `WhisperKitTranscriptionEngine`, shared `TranscriptionCoordinator` (with iOS single-model memory discipline), and `AfterwordStore`
  - `App/ShareExtension/` — Lightweight iOS Share Extension (`Afterword-Share`) accepting audio and video clips from Voice Memos, WhatsApp, Photos, Files, and Screen Recordings into the shared App Group inbox
  - `App/Mac/` — Launch at Login, library window (with Copy/Export Plain Text, Timestamped, SRT, WebVTT, Markdown, and versioned JSON; Import Audio or Video; clickable speaker badges with inline renaming; one-tap *Clean Noise & Transcribe* and *Identify Speakers*), menu bar extra, and Settings (with Parakeet, Whisper, Noise Cleaner, and Speaker Identification model managers)
  - `App/iPhone/` & `App/Watch/` — Native iOS library/player/local transcription/Files & Photos video import/Share Sheet export (`.txt`, `.srt`, `.vtt`, `.md`, `.json`)/speaker pills/Settings and ultra-simple "just press record" watchOS recorder/outbox UI
- `Packages/AfterwordCore` — Shared Swift 6 package (models, speaker names & deterministic alignment, SHA-256 digests, local recording repository & tombstones, Watch outbox/inbox/ledger sync, persisted transcription queue with crash-loop guard, Apple Speech engine, built-in Parakeet & Whisper model catalogs, and Plain Text / Timestamped / SRT / WebVTT / Markdown / versioned JSON export & parsers)

## Building & Testing

```bash
# Run core unit tests (37 tests across 6 suites)
cd Packages/AfterwordCore
swift test

# Build Mac app (unsigned CLI check)
xcodebuild -project Afterword.xcodeproj -scheme Afterword-Mac -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build

# Build iPhone + embedded Watch + embedded Share Extension for Simulator
xcodebuild -project Afterword.xcodeproj -scheme Afterword-iPhone -destination 'generic/platform=iOS Simulator' build
```

For signed builds with CloudKit + Push on your Apple Developer team, create a gitignored `App/Config/Signing.local.xcconfig`:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
```
