# Afterword

Personal self-contained audio recorder and local on-device transcription suite for Apple Watch, iPhone, and Mac — built with native **Apple Speech (`SpeechTranscriber`)**, embedded Apple Neural Engine **NVIDIA Parakeet TDT (`FluidAudio`)**, and embedded CoreML **Whisper (`WhisperKit`)**, with zero external app dependencies.

## Documentation

- [AGENTS.md](AGENTS.md) — Quick-start handoff for fresh coding sessions (current status, hardware verification checklist, non-negotiable invariants)
- [SPEC.md](SPEC.md) — Consensus product and technical specification (capture, WatchConnectivity, two-zone CloudKit, built-in Apple Speech + Parakeet + WhisperKit on Mac & iPhone, thin Apple Watch client)
- [docs/DECISIONS.md](docs/DECISIONS.md) — Architecture decision record, empirical crash-test evidence, rejected alternatives, and hardware fallback gates

## Layout

- `Afterword.xcodeproj` — Multi-target Xcode project (`Afterword-Mac`, `Afterword-iPhone`, and embedded `Afterword-Watch`) linked to `Packages/AfterwordCore`, `FluidInference/FluidAudio` (Parakeet), and `argmaxinc/argmax-oss-swift` (WhisperKit) on Mac & iPhone only so Watch stays lightweight
- `App/` — Platform layer and native SwiftUI apps:
  - `App/Config/` — Signing template (`Signing.xcconfig`; put your local `DEVELOPMENT_TEAM` in gitignored `Signing.local.xcconfig`), Info.plists, and entitlements
  - `App/Shared/` — Crash-safe audio capture (`ADTS .aac` / CBR `.caf` / `AVAudioEngine`), external audio file import (`AudioImportService`), playback with click-to-seek, hardened `WCSession` Watch↔iPhone bridge, two-zone `CKSyncEngine` (`Library` + `Audio`) with on-demand iPhone audio fetch and LRU cache, built-in `ParakeetTranscriptionEngine` (`FluidAudio`), built-in `WhisperKitTranscriptionEngine`, shared `TranscriptionCoordinator`, and `AfterwordStore`
  - `App/Mac/` — Launch at Login, library window (with Copy/Export `.txt`/`.srt`/`.vtt` and Import Audio), menu bar extra, and Settings (with built-in Parakeet & Whisper Model Managers)
  - `App/iPhone/` & `App/Watch/` — Native iOS library/player/local transcription/import/export/Settings (with built-in Parakeet & Whisper Model Managers) and ultra-simple "just press record" watchOS recorder/outbox UI
- `Packages/AfterwordCore` — Shared Swift 6 package (models, SHA-256 digests, local recording repository & tombstones, Watch outbox/inbox/ledger sync, persisted transcription queue with crash-loop guard, Apple Speech engine, built-in Parakeet & Whisper model catalogs, and SRT/WebVTT export & parsers)

## Building & Testing

```bash
# Run core unit tests (26 tests across 5 suites)
cd Packages/AfterwordCore
swift test

# Build Mac app (unsigned CLI check)
xcodebuild -project Afterword.xcodeproj -scheme Afterword-Mac -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build

# Build iPhone + embedded Watch apps for Simulator
xcodebuild -project Afterword.xcodeproj -scheme Afterword-iPhone -destination 'generic/platform=iOS Simulator' build
```

For signed builds with CloudKit + Push on your Apple Developer team, create a gitignored `App/Config/Signing.local.xcconfig`:

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
```
