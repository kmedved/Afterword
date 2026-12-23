# Afterword

Consensus product and implementation specification · November 30, 2026

## Product

Afterword is a personal, self-contained audio recorder and local transcription suite for **Apple Watch, iPhone, and Mac** designed to replace external transcription apps end-to-end. Start a microphone recording on whichever device is handy (or import external audio files on Mac and iPhone), keep the original audio, move recordings automatically between devices, and produce searchable, timestamped transcripts locally on **both Mac and iPhone** using built-in **Apple Speech (`SpeechAnalyzer`/`SpeechTranscriber`)** and embedded in-process **CoreML Whisper (`WhisperKit`)**—with no external app dependency or cloud transcription API.

The first version assumes one person, one Apple Account, a paid Apple Developer Program team for signing and CloudKit/Push entitlements, and one designated Mac running the automatic background transcription queue (with a per-Mac **Auto-transcribe on this Mac** toggle—enabled on an always-on Mac such as a Mac Studio, and off on laptops). Laptops and iPhone can still record, import audio files, browse, search, play, export, and transcribe locally on demand whenever wanted. **Apple Watch** stays a thin, ultra-simple "just press record" client with no local transcription. A **private CloudKit database** carries metadata, audio, and transcripts between devices.

## First release

| Surface | Behavior |
| --- | --- |
| Apple Watch | Ultra-simple "just press record" capture client. Start and stop recordings from the app. Show elapsed time, recording/interruption state, and delivery state to the paired iPhone. Record with the wrist down and while the iPhone is out of range. No local Watch transcription. |
| iPhone | Record from the app (including continuing when the phone locks) or import external audio files. Receive and durably commit Watch files even while the phone is locked (after first unlock). Transcribe locally on-device with built-in **WhisperKit CoreML** (with integrated model download/manager) or **Apple Speech** (iOS 26+), browse, search, copy/share Plain Text, Timestamped, SRT, and WebVTT transcripts, play audio (downloading on demand from CloudKit), and soft-delete/restore recordings. |
| Mac | Record from the microphone or import external audio files, run the automatic local transcription queue (on the designated hub Mac) or manual transcription/re-transcription with built-in **Apple Speech** or **WhisperKit CoreML** (with integrated model download/manager), show progress/errors, and choose engines/languages per recording. Run with both a library window and a menu bar extra + optional Launch at Login so transcription keeps working with the window closed. Browse, search, click a timestamp to seek playback, copy/export `.txt`/`.srt`/`.vtt` transcripts, and soft-delete/restore/purge recordings. |

**Explicitly deferred until after the core Watch → iPhone → CloudKit → Mac pipeline is verified on physical hardware:** Watch complications, Action Button / `AudioRecordingIntent` shortcuts, speaker diarization, and HTTP transcription endpoints.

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

### 1. Capture (crash-safe by format)

- **Never rely on close-written index formats (`.m4a` or AAC-in-`.caf`) as the sole in-progress capture file.** Empirical kill testing on macOS confirmed that both `.m4a` and AAC-in-`.caf` lose all audio (`0 packets`) if the process is terminated before `close()`.
- **Preset:** Mono **24 kHz, 48 kbps AAC** (~21.6 MB/hour—fast over Watch Bluetooth while well suited for speech models).
- **Capture API & format priority (confirmed per device in Spike 0):**
  1. `AVAudioRecorder` writing **ADTS `.aac`** (`audio.aac`), if supported and kill-safe on the device.
  2. `AVAudioRecorder` writing **constant-bitrate `.caf`** (e.g., IMA4 at 16 kHz or LPCM), if ADTS isn't accepted by `AVAudioRecorder` and constant-bitrate `.caf` survives kill.
  3. `AVAudioEngine` input tap writing ADTS `.aac` through `AVAudioFile`, where options 1 and 2 fail.
- **Archive format:** Keep the captured format directly in v1 (no automatic remuxing step on Watch, since watchOS lacks `AVAssetExportSession`/`AVAssetWriter`). Add off-Watch passthrough remuxing to `.m4a` only if Spike 0 finds that long-file `AVAudioPlayer` seeking, `SpeechAnalyzer`, or `WhisperKit` mishandles ADTS.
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
- **Fetch & cache policy:**
  - **iPhone** scopes `nextFetchChangesOptions` to `Library` only, fetching individual `AudioFile` records on demand when playing into a local LRU cache.
  - **Mac** syncs both `Library` and `Audio` zones and maintains the complete local archive.
  - The recording's origin device retains its local audio copy until CloudKit confirms the `AudioFile` save.
  - If Spike 0 shows long iPhone background uploads stalling under `beginBackgroundTask`, offload `AudioFile` uploads to a long-lived `CKModifyRecordsOperation`.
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
- **Planned v2 Mac engine & library additions (locked in `docs/DECISIONS.md` §8, sequenced after Mac dictation Gate G1 & Phase 2):**
  4. **Cohere Transcribe 2 & 2.0 Nano (Direct Core ML, Mac-first):** Runs Apache 2.0 `FluidVoice-Labs` 8-bit Core ML exports (`CohereEncoder`, `CohereCrossKV`, `CohereDecoderStep`, `CohereTimingHeads`, stored under `Application Support/Afterword/Models/Cohere` with `SHA256SUMS` verification and zero FluidAudio bump) as engine ID `cohere` (`tx-<uuid>-cohere`). Batch transcription uses an Afterword-owned Silero VAD pause-chunker capped at `<= 20 s` with a **`2 s` word-boundary holdback** on forced commits (aligning the 20 s window via `CohereTimingHeads`, committing words ending before `18.0 s`, and carrying the trailing ~2 s into the next window so nonstop speech never splits a word), cooperative cancellation, and `autoreleasepool` per decode step. `Cohere Transcribe 2 (2B)` (2.1 GB, GPU, 29–33× RT) serves as the top-accuracy opt-in hub engine on the M5 Max.
  - **Live Mac transcription & dictation preview (engine-agnostic `AfterwordCore` state machine, see `docs/DECISIONS.md` §8):** Drives either `Fluid Speech Pro` (`35–57 ms`) or `Cohere 2.0 Nano` (508 MB, ANE, `60–139 ms` on `<= 15 s` windows) over an in-process 16 kHz PCM tap using 30 ms adaptive-RMS VAD (with cold-start floor guard), 500 ms pre-roll, `0.3 s` non-timestamped rolling partials, `1.0 s` pause commits retaining trailing silence, forced word-boundary commits with `2 s` holdback (`15 s` cap for live Nano to stay inside its `5/15 s` ANE shapes; `20 s` otherwise), and `continuing`-sentence decapitalization — powering both live Mac dictation HUD preview and opt-in live transcription while recording on Mac without disturbing v1's crash-safe `.aac` archive.
  - **Multi-engine transcript diff view:** Inline word-level diff toggle in the Mac library transcript viewer whenever a recording has transcripts from two or more engines (`tx-<uuid>-<engine>`).
- **Serial persisted queue:**
  - Keyed by `(recordingId, engineId)` with a per-attempt `attemptId: UUID` and persisted `inFlight` marker on disk.
  - Automatic background queue runs only on the designated hub Mac (`Auto-transcribe on this Mac` on); laptops and iPhone run user-initiated **Transcribe** / **Re-transcribe** jobs locally through the same coordinator (auto-downloading audio from iCloud on demand first if absent).
  - **Crash-loop guard:** If the app crashes or is killed twice on the same `(recordingId, engineId)`, mark it permanently failed until an explicit manual retry.
  - **Attempt fencing:** Stale completions whose `attemptId` no longer matches the active job (e.g., after delete or a newer retry) are discarded and never write to disk or CloudKit.
  - Deleting or cancelling a recording immediately cancels the active Swift `Task` (stopping WhisperKit decoding via callback) and releases the slot.
  - Wrap active jobs in `ProcessInfo.processInfo.beginActivity(options: .userInitiated, ...)` on macOS (and `UIBackgroundTask` on iOS) so App Nap / short idle-sleep timers don't interrupt active transcription.
  - Graceful Mac quit (`applicationShouldTerminate` → `.terminateLater`) cancels the active job and releases the persisted attempt without tripping the crash-loop guard.

### Local files and canonical schemas

Each device treats its own local store as the UI source of truth (`Recordings/<UUID>/manifest.json`, `Recordings/<UUID>/<audioFilename>`, `Recordings/<UUID>/transcripts/<engineKey>.json`). No `NSFileCoordinator` is used.

| File | Contents |
| --- | --- |
| `manifest.json` | `schemaVersion`, `id` (UUID), `createdAt` (UTC ISO-8601), `sourceDevice`, `audioFilename`, `durationMs`, `audioByteCount`, `audioSHA256`, optional `localeIdentifier`, `endReason` (`userStopped` \| `interrupted` \| `recovered`), optional `continuationOf`, optional `title`, optional `trashedAt`, optional `deletedAt`. |
| `audio.aac` / `audio.caf` / `audio.m4a` | Immutable original audio matching `audioSHA256`. |
| `transcripts/<engineKey>.json` | `schemaVersion`, `recordingId`, `engine`, optional `model`, `localeIdentifier`, `completedAt`, and ordered `segments` (`index`, `startMs`, `endMs`, `text`, optional `speaker`). |

## Build order and Spike 0

Do not build full app UI or expand `AfterwordCore` beyond core contracts until **Hardware Spike 0** runs on physical devices with the **debugger detached** (attached debuggers prevent watchOS/iOS suspension) and file logging enabled.

### Spike 0 (first day once full Xcode is installed)
1. **Capture format & kill test (Watch, iPhone, Mac):** Test `AVAudioRecorder` writing ADTS `.aac`, then force-kill at ~3 minutes and verify `AVAudioFile` reads ~3 minutes on relaunch. If option 1 fails on a device, verify options 2 (constant-bitrate `.caf`) and 3 (`AVAudioEngine` + `AVAudioFile`).
2. **Watch wrist-down & interruptions:** Record 15 minutes wrist-down with iPhone out of range; check clock duration vs. file duration and battery drain. Interrupt with Siri and a phone call; verify finalized/recoverable audio and `endReason: interrupted`.
3. **Long-file readers:** Check a 45-minute capture in `AVAudioPlayer` (seek accuracy), `SpeechAnalyzer`, and built-in `WhisperKit`. Only add off-Watch `.m4a` remuxing if a reader mishandles ADTS.
4. **Locked-iPhone Watch handoff & recovery:** `transferFile` (including a ~20 MB clip) to a locked iPhone (unlocked once since boot, app not running). Verify synchronous move inside `didReceive`, SHA-256 check, ingest-ledger commit, and receipt causing Watch reclaim. Repeat with corrupt bytes (must not ack), duplicate delivery, reboot before first unlock, and Watch force-quit across outbox states.
5. **Signed Mac CloudKit & Push:** Launch the Development-signed Mac app **from Finder / Login Item (outside Xcode)** and confirm CloudKit setup, `AudioFile` download, and push wake with the window closed.
6. **CloudKit two-zone round trip & large asset:** Round-trip `Recording`, `Transcript`, and a 150 MB `AudioFile` between iPhone and Mac with pinned CloudKit environment. Verify iPhone `Library`-only fetch never pulls audio automatically, on-demand audio playback works, and SHA-256 matches across Watch, iPhone, and Mac. Test iPhone background `sendChanges` timing (switching audio uploads to long-lived `CKModifyRecordsOperation` if long clips stall).
7. **Deletion & stale-writer fencing:** Trash on Mac → disappears on iPhone; "Delete Now" during Mac transcription → cancels and cleans up; late Watch re-send of a deleted clip → receives ack and recreates nothing.
8. **Built-in WhisperKit verification (Mac & iPhone):** Download `Large v3 Turbo` on Mac and `Large v3 Turbo (Compact)` on physical iPhone, verify offline reload with Wi-Fi disabled, and benchmark 30-minute transcription timing and memory vs. `SpeechTranscriber`.
9. **Device OS versions:** Record exact OS versions on physical iPhone and Watch to lock final deployment targets.

### Milestones
1. **M1 — End-to-end longest path:** Watch record → locked iPhone → CloudKit (`Library` + `Audio`) → Mac (`SpeechTranscriber` / `WhisperKit`) → transcript visible on iPhone.
2. **M2 — Full self-contained suite:** Direct iPhone and Mac capture, external audio file import, built-in WhisperKit model manager & local transcription on both Mac & iPhone, on-demand audio playback with click-to-seek, search, `.txt`/`.srt`/`.vtt` export, soft delete/restore/purge, Mac menu bar + Launch at Login.
3. **M3 — Recovery & polish:** Full recovery drills (mid-recording kill, reboot mid-transfer, crash mid-transcription, iCloud full, account sign-out), then optional add-ons (Watch complication, Action Button).
4. **v2 — System-wide on-device dictation (Hex / Superwhisper / Aqua Voice class):** Mac global push-to-talk hotkey, cleanup modes (on-device by default, opt-in text-only cloud) & personal dictionary, and iOS 26+ in-keyboard dictation with a warm-session fallback — see [docs/V2_DICTATION_ROADMAP.md](docs/V2_DICTATION_ROADMAP.md).
