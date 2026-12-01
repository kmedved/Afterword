# Afterword — Agent & Fresh-Session Handoff

Use this file to orient a fresh session immediately without re-discovering prior design work.

## Project Goal

**Afterword** is a personal combined native Apple app across **Apple Watch, iPhone, and Mac**:
- Record audio reliably on any of the three devices (including Watch wrist-down out of phone range, and iPhone locked).
- Move audio automatically between devices via WatchConnectivity (Watch → iPhone) and private CloudKit (iPhone ↔ Mac).
- Transcribe locally—defaulting to a designated always-on Mac (e.g., Mac Studio) as the automatic transcription hub while other Macs (laptops) keep **Auto-transcribe on this Mac** off and still record, browse, search, play, and manually re-transcribe.
- Support both **native Apple transcription (`SpeechAnalyzer`/`SpeechTranscriber`)** and **third-party engines** (starting with **MacWhisper's `mw` CLI**).

## Current Repo State

- **Design consensus locked:** See [SPEC.md](SPEC.md) for the architecture and [docs/DECISIONS.md](docs/DECISIONS.md) for empirical evidence and rejected alternatives.
- **Shared core tested:** `Packages/AfterwordCore` (Swift 6, 32 passing Swift Testing unit tests covering models, conflict merges, SHA-256 digests, local repository & tombstones, Watch outbox/inbox/ledger, persisted Mac queue with crash-loop guard and graceful shutdown, Apple Speech engine, MacWhisper `mw` CLI adapter with concurrent pipe draining, SRT fallback, model discovery, and subtitle parsers).
- **Multi-target app built & simulator-verified:** `Afterword.xcodeproj` (`Afterword-Mac`, `Afterword-iPhone`, embedded `Afterword-Watch`) and `App/` (`AudioCaptureService`, `AudioPlaybackService`, `WatchTransferService`, two-zone `AfterwordCloudSync`, `AudioCacheManager`, `TranscriptionCoordinator`, `LoginItemService`, and native Mac/iPhone/Watch SwiftUI views). All three targets compile cleanly with zero Swift warnings and have been verified on macOS and paired iOS/watchOS simulators (`--seed-demo`).
- **Not verified yet:** Physical iPhone & Apple Watch hardware pass with the debugger detached, live signed CloudKit round trip on `iCloud.com.kmedved.afterword`, and live MacWhisper `mw` invocation on a Mac with MacWhisper installed.

## Immediate Next Step: Physical Hardware Verification (Spike 0 Checklist)

Before treating v1 as daily-driver ready, verify the hardware-only behaviors on physical devices with the **debugger detached** (attached debuggers prevent watchOS/iOS suspension).

Follow the 9-step verification checklist in [SPEC.md](SPEC.md#spike-0-first-day-once-full-xcode-is-installed) and the decision-tree fallback rules in [docs/DECISIONS.md](docs/DECISIONS.md#spike-0-decision-gates--fallbacks):
1. Record physical iPhone and Apple Watch OS versions and create a minimal multi-target Xcode project linked to `Packages/AfterwordCore` (paid Apple Developer team, shared CloudKit container with pinned environment).
2. Prove crash-safe capture + kill test on Watch, iPhone, and Mac (ADTS `.aac` first; CBR `.caf` or `AVAudioEngine` + `AVAudioFile` fallback).
3. Prove 15-min wrist-down Watch capture + interruption handling.
4. Prove 45-min playback seek, `SpeechAnalyzer`, and MacWhisper `mw` on the captured format.
5. Prove Watch → locked iPhone `WCSession.transferFile` handoff, SHA-256 check, ingest ledger, and Watch audio reclaim.
6. Prove **unsandboxed** Mac app (Hardened Runtime + CloudKit + Push) launched **outside Xcode** (from Finder / Login Item).
7. Prove two-zone CloudKit (`Library` + `Audio`) round trip with a 150 MB `CKAsset` and iPhone `Library`-only fetch scope.
8. Prove soft delete + immediate purge tombstone fencing against stale transcripts and late Watch retries.
9. Prove `mw transcribe` via `Process` from the signed Mac app (check JSON license/schema vs SRT fallback and verify offline execution with local models).

## Five Non-Negotiable Invariants

Do **not** regress any of these without explicit new evidence:
1. **Never capture only into a close-written-index format** (`.m4a` and AAC-in-`.caf` both lose 100% of audio on `SIGKILL`).
2. **Watch deletes local audio only AFTER persisting a receipt to disk**, and the iPhone sends that receipt only AFTER synchronously taking file ownership in `didReceive`, verifying SHA-256, and durably committing audio + ingest ledger.
3. **Syncing metadata to the iPhone must never download audio as a side effect** (enforced via separate CloudKit `Library` and `Audio` zones).
4. **Deleted recordings cannot resurrect**—enforced server-side by soft delete (`trashedAt`) → permanent stripped tombstone (`deletedAt`) + conditional/create-only saves (`.ifServerRecordUnchanged`), plus the iPhone permanent ingest ledger.
5. **No silent engine fallback** when an explicit engine ID is requested; the Mac queue persists its in-flight attempt with `attemptId` fencing and a 2-crash loop guard.

## Useful Commands

```bash
# Run core unit tests (with full Xcode selected)
cd Packages/AfterwordCore && swift test

# Run core unit tests with Command Line Tools only (before Xcode is selected)
cd Packages/AfterwordCore && swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing

# Check MacWhisper CLI & installed local models on this Mac
/Applications/MacWhisper.app/Contents/MacOS/mw --help
/Applications/MacWhisper.app/Contents/MacOS/mw models list
```
