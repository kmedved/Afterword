# Afterword

Personal audio recorder and local transcript library for Apple Watch, iPhone, and Mac.

## Documentation

- [AGENTS.md](AGENTS.md) — Quick-start handoff for fresh coding sessions (current status, Spike 0 entry point, non-negotiable invariants)
- [SPEC.md](SPEC.md) — Consensus product and technical specification (capture, WatchConnectivity, two-zone CloudKit, unsandboxed Mac app with Apple Speech + MacWhisper `mw`, Spike 0 & milestones)
- [docs/DECISIONS.md](docs/DECISIONS.md) — Architecture decision record, empirical crash-test evidence, rejected alternatives, and Spike 0 fallback gates

## Layout

- `Afterword.xcodeproj` — Multi-target Xcode project (`Afterword-Mac`, `Afterword-iPhone`, and embedded `Afterword-Watch`) linked to `Packages/AfterwordCore`
- `App/` — Platform layer and native SwiftUI apps:
  - `App/Config/` — Signing template (`Signing.xcconfig`; put your local `DEVELOPMENT_TEAM` in gitignored `Signing.local.xcconfig`), Info.plists, and entitlements
  - `App/Shared/` — Crash-safe audio capture (`ADTS .aac` / CBR `.caf` / `AVAudioEngine`), playback with click-to-seek, hardened `WCSession` Watch↔iPhone bridge, two-zone `CKSyncEngine` (`Library` + `Audio`) with on-demand iPhone audio fetch and LRU cache, and `AfterwordStore`
  - `App/Mac/` — Unsandboxed Mac transcription coordinator (`Apple Speech` + `MacWhisper` `mw` CLI), Launch at Login, library window, menu bar extra, and Settings
  - `App/iPhone/` & `App/Watch/` — Native iOS library/player/Trash/Settings and watchOS recorder/outbox UIs
- `Packages/AfterwordCore` — Shared Swift 6 package (models, SHA-256 digests, local recording repository & tombstones, Watch outbox/inbox/ledger sync, persisted Mac transcription queue with crash-loop guard, Apple Speech engine, MacWhisper `mw` CLI adapter & model discovery, and JSON/SRT/VTT parsers)

## Building & Testing

```bash
# Run core unit tests (32 tests across 5 suites)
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
