# Afterword: recording and transcription architecture

First written as the v1 specification on November 30, 2026; trimmed to what still holds. Why it looks this way is in
[docs/DECISIONS.md](docs/DECISIONS.md), push-to-talk in [docs/MAC_DICTATION.md](docs/MAC_DICTATION.md).

Afterword assumes one person, one Apple Account, a paid Apple Developer Program team for signing and CloudKit/Push
entitlements, and one designated Mac running the automatic background transcription queue (**Auto-transcribe on this
Mac**, off on laptops). Laptops and iPhone still record, import, browse, search, play, export, and transcribe locally on
demand. **Apple Watch** stays a thin "just press record" client with no local transcription and no ML dependencies. A
**private CloudKit database** carries metadata, audio, and transcripts between devices.

## Xcode project and shared package

Use one Xcode project with native SwiftUI app targets for iOS, macOS, and watchOS, linked to a local Swift 6 package at `Packages/AfterwordCore` and `argmaxinc/argmax-oss-swift` (`WhisperKit`, linked to `Afterword-Mac` and `Afterword-iPhone` only so `Afterword-Watch` stays tiny).

- **`Packages/AfterwordCore`** owns the portable domain models (`RecordingManifest`, `Transcript`, `TranscriptSegment`), audio presets and SHA-256 digest helpers, local recording store + tombstone rules, Watch outbox/inbox/ingest-ledger state machines, persisted transcription queue planner, `TranscriptionEngine` protocol and registry, Apple Speech engine, `WhisperModelCatalog`, and SRT/WebVTT export & parsers.
- **Platform targets** own `AVAudioRecorder`/`AVAudioEngine`, `AudioImportService`, `AVAudioSession`, `WCSessionDelegate`, `CKSyncEngine` integration, `WhisperKitTranscriptionEngine` + `WhisperKitModelStore`, `TranscriptionCoordinator`, `SMAppService`, and SwiftUI views.
- **Signing & entitlements (paid Apple Developer team):**
  - **All recording targets:** `NSMicrophoneUsageDescription`.
  - **iPhone & Watch:** Background audio (`UIBackgroundModes: audio`).
  - **iPhone & Mac:** Shared CloudKit container (`com.apple.developer.icloud-services: [CloudKit]`, `com.apple.developer.icloud-container-identifiers`) and Push Notifications (`aps-environment`). Pin `com.apple.developer.icloud-container-environment` identically across targets during development so Xcode / TestFlight / Developer ID builds never split across Development and Production databases.
  - **Mac app:** Ships with **Hardened Runtime**, Development or Developer ID signing, provisioning profile containing CloudKit + Push entitlements, and `com.apple.security.device.audio-input`. Because Whisper runs completely in-process via CoreML (`WhisperKit`) with no external CLI dependency, the Mac app can also adopt App Sandbox cleanly later if App Store distribution is ever desired.
- **OS deployment targets:** Mac app targets **macOS 26+** for `SpeechAnalyzer`/`SpeechTranscriber`. iPhone targets **iOS 18+** (built-in WhisperKit works on iOS 18+, while Apple Speech `SpeechTranscriber` enables automatically on iOS 26+). Watch targets **watchOS 11+**. Keep `Packages/AfterwordCore` at Swift tools 6.0 with `.macOS(.v15), .iOS(.v18), .watchOS(.v11)`.

## Architecture and data flow

```mermaid
flowchart LR
    W[Apple Watch<br/>Thin Recorder + WCSession Outbox] -->|transferFile + SHA-256| P[iPhone<br/>Durable Inbox + On-Device WhisperKit / Apple Speech]
    P -->|transferUserInfo receipt| W
    P -->|Library + Audio zones| CK[(Private CloudKit<br/>CKSyncEngine)]
    CK -->|Library zone only<br/>Audio on demand| P
    CK -->|Library + Audio zones| M[Mac<br/>Serial Hub Queue: Apple Speech / Built-in WhisperKit]
    M -->|Per-engine Transcript records| CK
    P -->|Per-engine Transcript records| CK
```

In personal builds, eligible dictations race the on-device recognizer against the paired M5 Max hub.

```mermaid
flowchart LR
    D["Mac push-to-talk / iPhone keyboard and Warm Session"] -->|Full audio| L["On-device recognizer"]
    D -->|Eligible dictations stream while speaking| H["M5 Max hub · Cohere 2B"]
    H -->|Optional pipelined cloud cleanup| R["Stop · race the results with a deadline for the hub"]
    L -->|Local transcript| R
    R -->|Format and clean up if needed| I["Insert into the target field"]
```

### 1. Capture (crash-safe by format)

- **Never rely on close-written index formats (`.m4a` or AAC-in-`.caf`) as the sole in-progress capture file.** Empirical kill testing on macOS confirmed that both `.m4a` and AAC-in-`.caf` lose all audio (`0 packets`) if the process is terminated before `close()`.
- **Preset:** Mono **24 kHz, 48 kbps AAC** (~21.6 MB/hour—fast over Watch Bluetooth while well suited for speech models).
- **Capture API & format priority** (the app falls back in this order):
  1. `AVAudioRecorder` writing **ADTS `.aac`** (`audio.aac`), if supported and kill-safe on the device.
  2. `AVAudioRecorder` writing **constant-bitrate `.caf`** (e.g., IMA4 at 16 kHz or LPCM), if ADTS isn't accepted by `AVAudioRecorder` and constant-bitrate `.caf` survives kill.
  3. `AVAudioEngine` input tap writing ADTS `.aac` through `AVAudioFile`, where options 1 and 2 fail.
- **Calls (Mac):** stereo 24 kHz, 96 kbps ADTS `.aac`, left = Me, right = Others, from a system-audio tap and the microphone in one aggregate device ([CALL_RECORDING.md](docs/CALL_RECORDING.md)).
- **Archive format:** Keep the captured format directly in v1 (no automatic remuxing step on Watch, since watchOS lacks `AVAssetExportSession`/`AVAssetWriter`). Add off-Watch passthrough remuxing to `.m4a` only if long-file `AVAudioPlayer` seeking, `SpeechAnalyzer`, or `WhisperKit` turns out to mishandle ADTS.
- **Finalization & integrity:** Compute duration from `AVAudioFile.length` (never container header estimates) and compute a **SHA-256** digest of the finalized audio file. On launch, any leftover capture file is finalized, hashed, and flagged with `endReason: recovered`.
- **Lifecycle & interruptions:** Hold the recorder and `AVAudioSession` in an app-scoped controller (never transient SwiftUI view state). On `AVAudioSession.interruptionNotification` (`.began`), call `stop()`, finalize any playable audio with `endReason: interrupted`, and present a foreground control to start a new follow-up clip linked via `continuationOf: <previousUUID>`. (watchOS does not permit resuming recording from the background after an interruption.)

### 2. Watch to iPhone (`WCSession.transferFile`)

- **Transport:** `WCSession.transferFile` is the sole v1 Watch transport (the system continues delivery after Watch suspension and requires no internet). Activate `WCSession.default` immediately at app launch (`AppDelegate.application(_:didFinishLaunchingWithOptions:)`) on iOS.
- **Transfer envelope:** Send versioned manifest JSON `Data` (`{ "v": 1, "manifest": <JSON Data> }`) containing the recording UUID and `audioSHA256`.
- **Watch outbox state machine:** `savedOnWatch → transferQueued → delivered → confirmedByPhone → reclaimed`.
  - When `session(_:didFinish:error:)` completes with `error == nil`, transition to `delivered` (do **not** delete local audio yet, and do **not** immediately re-send on relaunch, preventing re-send storms; re-send only on transfer error (at once, then after 1, 5 and every 30 minutes while it keeps failing) or if `delivered` stays unconfirmed past a multi-hour backoff window).
  - When a matching receipt arrives, **persist `confirmedByPhone` to disk first**, then delete the Watch audio file and transition to `reclaimed`. Finish any pending audio reclaims on launch.
- **iPhone durable intake & receipts:**
  - Rely on iOS's default file protection (`completeUntilFirstUserAuthentication`) so writes succeed while the phone is locked after first unlock. Do **not** use `.completeUnlessOpen`.
  - Inside `session(_:didReceive:)`, **synchronously** move the temporary file into durable local intake storage before returning from the delegate callback.
  - Validate the file's **SHA-256** against `manifest.audioSHA256`. Corrupt or mismatched files must **never** receive a success receipt.
  - Commit audio + manifest + an entry in a **permanent append-only ingest ledger** (keyed by `recordingId` + `audioSHA256`), and only then send a per-record `transferUserInfo` receipt (`WatchTransferAck`).
  - Re-issue a receipt on matching duplicate deliveries or deliveries for trashed/tombstoned recordings so the Watch can reclaim storage; refuse conflicting hashes for an already-ingested UUID.

### 3. Cross-device sync (Private CloudKit with `CKSyncEngine`)

Use a single private CloudKit database via `CKSyncEngine` behind a small `CloudSync` interface, persisting `CKSyncEngine.State.Serialization` and pending local mutations on disk.

- **Two private custom zones** (required because `CKSyncEngine` has no per-field `desiredKeys` filter, and metadata sync must never download audio on iPhone):
  - **`Library` zone:**
    - `Recording` (`rec-<uuid>`): immutable capture metadata (`createdAt`, `sourceDevice`, `audioFilename`, `durationMs`, `audioByteCount`, `audioSHA256`, `localeIdentifier`, `endReason`, `continuationOf`) plus mutable user fields (`title`, `trashedAt`, `deletedAt`).
    - `Transcript` (`tx-<uuid>-<engineKey>`): same-zone parent reference to `rec-<uuid>` (`.deleteSelf`), `engine`, `model`, `localeIdentifier`, `completedAt`, and gzipped canonical transcript JSON stored as a `CKAsset`. One record per `(recording, engine)` eliminates multi-writer conflicts and lets re-transcriptions or future iPhone fast passes coexist with Mac results.
  - **`Audio` zone:**
    - `AudioFile` (`audio-<uuid>`): immutable original audio file stored as a `CKAsset` alongside `audioSHA256`.
  - The Private section has two zones of its own, `Private` and `PrivateAssets` ([PRIVATE.md](docs/PRIVATE.md#sync)).
- **Fetch & cache policy:**
  - **iPhone** scopes `nextFetchChangesOptions` to `Library` only, fetching individual `AudioFile` records on demand when playing into a local LRU cache.
  - **Mac** syncs both `Library` and `Audio` zones and maintains the complete local archive.
  - The recording's origin device retains its local audio copy until CloudKit confirms the `AudioFile` save.
  - If long iPhone background uploads stall under `beginBackgroundTask`, offload `AudioFile` uploads to a long-lived `CKModifyRecordsOperation`.
- **Deletion (30-day Trash → Permanent Tombstone):**
  - Deleting a recording sets `trashedAt` on `rec-<uuid>` (soft delete), hiding it immediately across devices and cancelling any active transcription job. Users can restore within 30 days or trigger **Delete Now**.
  - After 30 days (or on **Delete Now**), the Mac runs an idempotent, retryable purge: deletes `Transcript` records, clears/deletes the audio asset while preserving a stripped tombstone for `rec-<uuid>` (`deletedAt` set) and preventing stale `audio-<uuid>` creates from reviving it.
  - New records and transcript publishes use conditional/create-only saves (`.ifServerRecordUnchanged`) checking that the parent recording is live; seeing a tombstone self-cleans any stray `audio-` or `tx-` records.

### 4. Built-in local transcription (Mac & iPhone)

All engines implement `TranscriptionEngine` in `AfterwordCore` and register in `TranscriptionEngineRegistry` (explicit engine requests **never** silently fall back to another engine if unavailable).

- **v1 built-in engines (zero external apps required):**
  1. **Apple Speech (`SpeechAnalyzer` + `SpeechTranscriber`, macOS 26+ & iOS 26+):** Explicit locale resolution via `SpeechTranscriber.supportedLocale(equivalentTo:)`, model check/install via `AssetInventory`, `attributeOptions: [.audioTimeRange]`, grouped into readable utterance segments via `TranscriptSegmentBuilder`. Runs offline once installed.
  2. **NVIDIA Parakeet TDT (Built-in CoreML via `FluidAudio`, macOS 26+ & iOS 18+):** Runs Parakeet TDT CoreML models directly on the Apple Neural Engine via `ParakeetTranscriptionEngine` and `ParakeetModelStore` (storing models cleanly under `Application Support/Afterword/Models/Parakeet`). Supports curated presets (`Parakeet TDT v3` default on Mac, `Parakeet Redux` `~220 MB` default on iPhone, plus `Parakeet Ultra` and `Parakeet TDT v2 English`), live download progress, offline reload, automatic disk-backed streaming for files >30 s, and word-level timings grouped via `TranscriptSegmentBuilder`.
  3. **Whisper (Built-in CoreML via `WhisperKit` / `argmaxinc/argmax-oss-swift`, macOS 26+ & iOS 18+):** Runs Whisper CoreML models directly in-process on Apple Silicon GPU/ANE via `WhisperKitTranscriptionEngine` and `WhisperKitModelStore` (isolated in its own actor, storing models and tokenizers cleanly under `Application Support/Afterword/Models/WhisperKit`). Supports curated presets (`Large v3 Turbo` default on Mac, `Large v3 Turbo Compact` default on iPhone, plus `Small`, `Base`, `Tiny`), live download progress, offline execution once downloaded, `.incremental` VAD-chunked streaming for long audio, and cooperative task cancellation.
  4. **Cohere Transcribe 2 (2B) & 2.0 Nano (Mac, `cohere`):** Afterword's own Metal 4 engine ([DECISIONS.md](docs/DECISIONS.md) sections 9, 14 and 28). 2B is the hub's engine and push-to-talk's default.
- **Live transcription** (push-to-talk preview and Mac recordings) and the multi-engine transcript diff run on the same engines; [MAC_DICTATION.md](docs/MAC_DICTATION.md) has their parameters.
- **Serial persisted queue:**
  - Keyed by `(recordingId, engineId)` with a per-attempt `attemptId: UUID` and persisted `inFlight` marker on disk.
  - Automatic background queue runs only on the designated hub Mac (`Auto-transcribe on this Mac` on); laptops and iPhone run user-initiated **Transcribe** / **Re-transcribe** jobs locally through the same coordinator (auto-downloading audio from iCloud on demand first if absent).
  - **Crash-loop guard:** If the app crashes or is killed twice on the same `(recordingId, engineId)`, mark it permanently failed until an explicit manual retry.
  - **Attempt fencing:** Stale completions whose `attemptId` no longer matches the active job (e.g., after delete or a newer retry) are discarded and never write to disk or CloudKit.
  - Deleting or cancelling a recording immediately cancels the active Swift `Task` (stopping WhisperKit decoding via callback) and releases the slot.
  - Wrap active jobs in `ProcessInfo.processInfo.beginActivity(options: .userInitiated, ...)` on macOS (and `UIBackgroundTask` on iOS) so App Nap / short idle-sleep timers don't interrupt active transcription.
  - Graceful Mac quit (`applicationShouldTerminate` → `.terminateLater`) cancels the active job and releases the persisted attempt without tripping the crash-loop guard.

### Local files and canonical schemas

Each device treats its own local store as the UI source of truth (`Recordings/<UUID>/manifest.json`, `Recordings/<UUID>/<audioFilename>`, `Recordings/<UUID>/transcripts/<engineKey>.json`). No `NSFileCoordinator` is used. Notes are files too, in `Notes/<UUID>/` ([NOTES.md](docs/NOTES.md)).

| File | Contents |
| --- | --- |
| `manifest.json` | `schemaVersion`, `id` (UUID), `createdAt` (UTC ISO-8601), `sourceDevice`, `audioFilename`, `durationMs`, `audioByteCount`, `audioSHA256`, optional `localeIdentifier`, `endReason` (`userStopped` \| `interrupted` \| `recovered`), optional `continuationOf`, optional `title`, optional `trashedAt`, optional `deletedAt`; for a call `audioLayout` (`stereo-me-others-v1`) and optional `callApp`. |
| `audio.aac` / `audio.caf` / `audio.m4a` | Immutable original audio matching `audioSHA256`. |
| `transcripts/<engineKey>.json` | `schemaVersion`, `recordingId`, `engine`, optional `model`, `localeIdentifier`, `completedAt`, and ordered `segments` (`index`, `startMs`, `endMs`, `text`, optional `speaker`); `audioLayout` when a call's channels were transcribed on their own. |

## Hardware checks

What only real devices show, always with the **debugger detached** (an attached debugger prevents watchOS and iOS
suspension). What to do if one fails is in
[DECISIONS.md](docs/DECISIONS.md#spike-0-decision-gates--fallbacks). Everything not marked done has no recorded pass.

| Check | State |
| --- | --- |
| **Watch, wrist down:** 15 minutes with the iPhone out of range (clock against file duration, battery), then Siri and a phone call interrupting (`endReason: interrupted`). | **Open** |
| **Watch to a locked iPhone:** a 20 MB clip with the app not running; corrupt bytes get no receipt; duplicate delivery, reboot before first unlock, and a Watch force-quit in every outbox state. | **Open** |
| **Production CloudKit:** deploy `App/Config/CloudKitSchema.ckdb`, `DictationProjectSymbols`, `DictationCloudSettings` and the three note types included, before the first Production build ([RELEASE_PIPELINE.md](docs/RELEASE_PIPELINE.md)). | **Open** |
| **Kill test:** force-kill a recording and recover it on relaunch. | Mac done (`scripts/verify-mac-aac-crash.sh`); open on iPhone and Watch |
| **Long files:** seek and transcribe a 45-minute ADTS capture. | Open for ADTS; the hub has transcribed the hour-long imports |
| **Two-zone sync:** a 150 MB `AudioFile` round trip; the iPhone never fetches audio by itself; hashes match. | `Library` sync done on both iPhones; the 150 MB round trip is open |
| **Notes:** one changed on two devices offline; one deleted on the Mac and edited on the iPhone; an attachment from the Mac opened on the iPhone. | Merging is unit-tested; open on devices |
| **Deletion:** trash on the Mac, Delete Now during a transcription, a late Watch re-send of a deleted clip. | Unit-tested; open on devices |
| **Calls on a Mac:** a live call each in Zoom, Teams, Meet, FaceTime and from the iPhone, with a change of headset in the middle ([CALL_RECORDING.md](docs/CALL_RECORDING.md#to-check-in-a-live-call)). | **Open** |
| **Signed Mac app outside Xcode:** CloudKit, and push wake with the window closed. | Installed and in use; push wake is open |
| **Models offline:** Whisper downloaded, then reloaded with Wi-Fi off, on the Mac and an iPhone. | Open |
