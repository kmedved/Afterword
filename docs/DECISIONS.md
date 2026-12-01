# Architecture Decision Record & Rejected Alternatives

This document records *why* the architecture in [SPEC.md](../SPEC.md) looks the way it does, including empirical findings and alternatives explicitly rejected during design review so future sessions do not re-introduce known traps.

---

## 1. Capture Format: Crash-Safe Streaming Format over `.m4a` and AAC-in-`.caf`

**Decision:** Capture 24 kHz / 48 kbps mono AAC (~21.6 MB/hr) into a crash-safe streaming format—testing in order during Spike 0:
1. `AVAudioRecorder` writing ADTS `.aac`
2. `AVAudioRecorder` writing constant-bitrate `.caf` (IMA4 at 16 kHz or LPCM)
3. `AVAudioEngine` input tap writing ADTS `.aac` through `AVAudioFile`

Keep the captured format directly in v1; only add off-Watch passthrough remuxing to `.m4a` if Spike 0 finds a downstream reader (`AVAudioPlayer` seek, `SpeechAnalyzer`, or `WhisperKit`) mishandling ADTS. Always compute duration from `AVAudioFile.length`, never container header estimates.

**Empirical evidence (macOS `SIGKILL` test, 60 s of 24 kHz / 48 kbps mono AAC via `AVAudioFile`):**

| Format | Survived `SIGKILL` before `close()` | Notes |
| --- | --- | --- |
| AAC in `.caf` | **0 packets / 0.0 s** (unreadable by `afinfo`, `AVAudioFile`, `AVURLAsset`) | Packet table (`pakt`) is written only on close. |
| `.m4a` | **Unreadable** ("Cannot Open") | `moov` atom is written only on close. |
| **ADTS `.aac`** | **59.99 s decoded** (remuxed to exact 59.90 s `.m4a`) | Note: ADTS duration estimates are wrong (82–167 s for 60 s) and `.m4a` priming shifts timeline ~88 ms, so measure duration via `AVAudioFile.length` and always transcribe the archived file used for playback. |
| PCM `.caf` | Fully readable | ~6× larger (~115 MB/hr); kept as last-resort fallback. |

**Rejected alternatives:**
- **AAC inside `.caf`:** Empirically not crash-safe.
- **On-Watch remuxing to `.m4a`:** Impossible on watchOS (`AVAssetExportSession` and `AVAssetWriter` do not exist on watchOS).
- **Short fixed-length rotated segments:** Rotating `AVAudioRecorder` causes gaps or requires `AVAudioEngine`, and joining segments requires `AVAssetExportSession`/`AVAssetWriter` (absent on watchOS).

---

## 2. Cross-Device Sync: Private CloudKit (`CKSyncEngine`, Two Zones) over iCloud Documents

**Decision:** Use a single private CloudKit database via `CKSyncEngine` behind a small `CloudSync` interface, with **two private custom zones**:
- `Library` zone: `Recording` (`rec-<uuid>`) + per-engine `Transcript` (`tx-<uuid>-<engineKey>`, parent ref `.deleteSelf`).
- `Audio` zone: immutable `AudioFile` (`audio-<uuid>`) carrying the `CKAsset`.

iPhone scopes `nextFetchChangesOptions` to `Library` only and fetches individual `AudioFile` records on demand into an LRU cache. Mac fetches both zones as the full local archive.

**Why two zones are required:** `CKSyncEngine` has **no `desiredKeys` filter** on record fetches (confirmed by Apple engineering). Without a separate `Audio` zone, syncing library metadata to the iPhone would automatically download every audio `CKAsset`.

**Rejected alternatives:**
- **Private iCloud Documents (`NSMetadataQuery` / `NSFileCoordinator` / `NSFileVersion`):** Files arrive out of order (requiring readiness checks), error reporting is opaque, eviction/conflict plumbing is brittle, and late transcript writes can silently recreate deleted folders.
- **Core Data / SwiftData with CloudKit mirroring:** Downloads all audio blobs to every device, runs on an opaque schedule, and lacks unique constraints.
- **Single mutable `transcript.json` per recording:** Forces conflict merging whenever multiple engines or devices write transcripts. One record per `(recording, engine)` gives single-writer semantics and preserves multi-engine comparisons for free.
- **Hand-rolled direct CloudKit zone operations (for v1):** Reimplements change-token expiry resets, push subscriptions, account switches, retry-after backoff, and batch splitting. Keep `CKSyncEngine` behind a thin `CloudSync` interface so direct ops or long-lived `CKModifyRecordsOperation` can still be swapped in if Spike 0 finds background-upload stalls.

---

## 3. Built-in Transcription Engines: Apple Speech + In-Process `Parakeet` (`FluidAudio`) + `WhisperKit` (Zero External App Dependencies)

**Decision:** Afterword is a **self-contained replacement** for third-party transcription apps across **Mac and iPhone**, with **Apple Watch** kept as a lightweight recording client:
- **Built-in Apple Speech (`SpeechAnalyzer` / `SpeechTranscriber`):** Native on-device Apple transcription on macOS 26+ and iOS 26+.
- **Built-in NVIDIA Parakeet TDT (`FluidAudio`):** In-process CoreML Parakeet engine linked into `Afterword-Mac` and `Afterword-iPhone` (omitted from `Afterword-Watch`). Models download directly into `Application Support/Afterword/Models/Parakeet` (`Parakeet TDT v3` default on Mac, `Parakeet Redux` `~220 MB` default on iPhone, plus `Parakeet Ultra` and `Parakeet TDT v2 English`) and run natively on the Apple Neural Engine (empirically measured at 0.14 s cold-load + decode on a 7 s ADTS `.aac` clip on M5 Max).
- **Built-in Whisper (`WhisperKit` via `argmaxinc/argmax-oss-swift`):** In-process CoreML Whisper engine linked into `Afterword-Mac` and `Afterword-iPhone` (omitted from `Afterword-Watch`). Models and tokenizers download directly into `Application Support/Afterword/Models/WhisperKit` (`Large v3 Turbo` default on Mac, `Large v3 Turbo Compact` default on iPhone, plus `Small`, `Base`, `Tiny`), execute offline once downloaded, and stream long audio via `.incremental` VAD chunking inside the `WhisperKitModelStore` actor.
- **Audio import & export:** Both Mac and iPhone import external audio files (`.aac`, `.m4a`, `.caf`, `.wav`, `.mp3`, etc., transcoding non-archive formats to 24 kHz mono ADTS `.aac`) and export/copy transcripts as Plain Text, Timestamped, SRT, and WebVTT.

**Why:**
- Afterword's goal is a unified Mac/iPhone/Watch solution that replaces MacWhisper completely rather than wrapping or falling back to it.
- Embedding `WhisperKit` directly gives identical on-device Whisper accuracy on **both Mac and iPhone** with zero external binary, socket, or license dependencies, clean Swift Task cancellation, and full App Sandbox compatibility if App Store distribution is ever desired later.

**Rejected alternatives:**
- **External MacWhisper `mw` CLI wrapper / fallback:** Requires installing and licensing a separate third-party Mac app, provides no iPhone transcription capability, and forces unsandboxed `Process` execution over a third-party Unix socket. Removed completely in favor of built-in `WhisperKit` + Apple Speech.
- **Watched Folder polling (`WatchFolderTranscriptionEngine`):** No atomic completion signal, brittle folder/naming dependencies, and race conditions on cleanup.
- **Local Apple Watch transcription:** Unnecessary battery/memory/storage overhead on watchOS; the Watch excels as an ultra-simple "just press record" thin client transferring audio to iPhone/CloudKit/Mac.

---

## 4. Watch → iPhone Reliability & Anti-Resurrection

**Decision:**
- `WCSession.transferFile` is the sole v1 Watch transport (continues after Watch suspension; works offline).
- Watch outbox tracks `savedOnWatch → transferQueued → delivered → confirmedByPhone → reclaimed`.
  - `delivered` (set on `didFinish:error == nil`) prevents re-send storms across Watch relaunches, only re-sending if unconfirmed past a multi-hour backoff window.
  - Confirmation is **persisted to disk before Watch audio is deleted**; pending reclaims finish on launch.
- iPhone relies on default iOS file protection (`completeUntilFirstUserAuthentication`), synchronously moves the temp file inside `didReceive`, verifies **SHA-256** (never acking corrupt bytes), commits audio + a **permanent append-only ingest ledger**, and sends a per-record `transferUserInfo` receipt (`WatchTransferAck` bound to `recordingId` + `audioSHA256`).
- Server-side CloudKit tombstones (`deletedAt`) enforce anti-resurrection even if an iPhone reinstall loses the local ledger.

**Rejected alternatives:**
- **`FileProtectionType.completeUnlessOpen`:** Once closed, a file cannot be reopened while the iPhone is locked—worse than the iOS default (`completeUntilFirstUserAuthentication`).
- **`updateApplicationContext(["receivedIDs": ...])` rolling list as sole receipt:** Coalesces and has a size cap, risking overwriting a receipt before the Watch reads it. Per-record `transferUserInfo` receipts are queued reliably by the OS.
- **Direct Watch → CloudKit upload as primary v1 path:** Watch background URL uploads are aggressively deferred by watchOS once recording stops; adding a second primary path introduces dual-delivery deletion races. Can be added later as an explicit foreground "Upload over Wi-Fi now" action using the same CloudKit schema.
- **iPhone-only deletion tombstones:** Deletions made on the Mac never reach an iPhone-only file; permanent ingest ledger + synced CloudKit tombstones close both gaps.

---

## 5. Deletion & Queue Safety

**Decision:**
- **Soft delete (`trashedAt`, 30-day undo window + "Delete Now") → permanent stripped tombstone (`deletedAt`)** with create-only/conditional CloudKit saves (`.ifServerRecordUnchanged`) and self-cleaning of stray `audio-`/`tx-` records.
- **Persisted serial Mac queue** keyed by `(recordingId, engineId)` with a per-attempt `attemptId` (fencing stale completions) and a **2-crash loop guard** (two interrupted launches on the same job mark it `.crashedRepeatedly` until manual retry).
- **Strict engine registry:** Requesting an unavailable explicit engine ID throws `.engineUnavailable` rather than silently substituting another engine.
- **Multi-Mac rule:** Only one designated Mac (e.g., Mac Studio) enables **Auto-transcribe on this Mac**; laptops keep it off and act as library/capture clients.

---

## 6. Audio Enhancement, Speaker Diarization, Video Import, & Share Sheet

**Empirical findings (M5 Max macOS 27.3, FluidAudio v0.18.5):**
- **Background Noise Cleaner (`AudioDenoiseService`, LocalVQE `v1.3` 4.8M / `v1.2` 1.3M):**
  - Never modifies archived `audio.aac`; streams 16 kHz mono Float32 in bounded 4-second chunks through `LocalVqeStream` (`256 ms` batch) + `flush()` into a temporary 16-bit PCM WAV deleted in `defer`, guaranteeing exact 1:1 sample count (`0 ms` timestamp drift).
  - `.cpuOnly` matches `.cpuAndGPU` to `-144 dB` while avoiding a ~2.3 s Metal cold-compile stall (`0.27 s` vs `2.58 s`) and running safely in iOS background tasks.
  - **Speech-preserving 85/15 phase-aligned blend + peak-safe active-speech normalization (`-18 dBFS` target, `-1.0 dBFS` ceiling):** Testing 100% raw LocalVQE across Apple Speech, Parakeet, and Whisper on noisy Watch/reverb recordings showed over-damped unvoiced consonants and `-83 dB` digital silence occasionally tripping ASR VAD (dropping initial words or trailing clauses). Blending `85%` LocalVQE + `15%` phase-aligned original (bounded `<20 KB` dry queue) still reduces noise power by ~16.5 dB while restoring 100% word-for-word ASR accuracy across all 3 engines (`0.586 s` / `RTF 0.048` on 12.1 s noisy audio), backed by an over-suppression safety fallback (`>34 dB` collapse preserves original audio).
- **On-Device Speaker Diarization (`SpeakerDiarizationService`, `OfflineDiarizerManager`):**
  - Uses FluidAudio's disk-backed Pyannote + WeSpeaker VBx pipeline (`Models/Diarizer/`, `isExcludedFromBackup = true`) with unlimited speakers and bounded RAM.
  - When enabled with Parakeet, runs before segment grouping so `SpeakerAlignment.assignSpeakers(to: [TimedTextPiece], turns:)` splits turns at exact word boundaries (`0.669 s` diarization + `0.200 s` Parakeet on a 32 s 2-speaker conversation: 4/4 turns exact). Standalone post-hoc **Identify Speakers** aligns existing transcripts without re-running ASR.
  - User custom speaker names persist in `Transcript.speakerNames`, monotonically advancing `completedAt` so CloudKit syncs renames across devices.
- **Video-to-Audio Import & iOS Share Extension (`AudioImportService`, `Afterword-Share`):**
  - `AVAssetReader` extracts the first enabled audio track from `.mp4`/`.mov`/`.m4v`/etc. into 24 kHz mono ADTS `.aac` (with `AVAudioConverter.downmix = true` so stereo interviews never drop channel 1, and strict `reader.status == .completed` validation). Videos are never archived into CloudKit.
  - `Afterword-Share` stays lightweight (zero ML dependencies) and copies shared media synchronously inside `loadFileRepresentation` into `group.com.kmedved.afterword/SharedInbox/` with atomic `.ready.json` manifests ingested by `Afterword-iPhone` on launch, foreground, or `afterword://import-shared`.
- **Single-model iOS memory discipline:** `TranscriptionCoordinator` unloads sibling CoreML models (`WhisperKit`, `Parakeet`, `Denoiser`, `Diarizer`) before each stage on iOS, responds to `didReceiveMemoryWarningNotification`, enables `com.apple.developer.kernel.increased-memory-limit`, sets WhisperKit `concurrentWorkerCount = 1` on iOS, and protects active & queued transcription jobs from LRU cache eviction.

---

## 7. Deferred to v2 / Out of Scope

- **Planned for v2 (documented in [docs/V2_DICTATION_ROADMAP.md](V2_DICTATION_ROADMAP.md)):**
  - **Hex / Superwhisper / Aqua Voice–class system-wide dictation** (decisions locked 2026-12-01): Mac push-to-talk first; cleanup modes, per-app modes, and a CloudKit-synced personal dictionary; cleanup runs **on-device by default with opt-in, text-only cloud cleanup** (audio never leaves the device); **iOS 26+ in-keyboard dictation** with a permanent warm-session fallback; **no Action Button dependency**.
  - **How iOS in-keyboard dictation actually works:** keyboard extensions still can't record through `AVAudioSession`, even with Full Access. Hex (`anomalyco/hex`, MIT) captures via `getUserMedia` in a hidden `WKWebView` (WebKit's media process records under the containing app's mic permission) and transcribes with Apple `SpeechAnalyzer` in the keyboard (~58 MB measured, limit ~60–90 MB). Not an Apple-documented API: fine for a personally signed app, but an iOS update could close it, so the warm-session handoff (containing app holds the mic; keyboard talks over the App Group) stays as the fallback.
  - Watch complications (note: `AudioRecordingIntent` requires ActivityKit / Live Activities, which are unavailable on watchOS).
- **Intentionally out of scope:**
  - Subtitle Studio / karaoke video burn-in editor (Afterword already exports `.srt` and `.vtt` caption files).
  - Generic user-configurable CLI recipes and HTTP transcription endpoints.

---

## Spike 0 Decision Gates & Fallbacks

| Spike 0 Check | If It Passes | If It Fails (Pre-Agreed Fallback) |
| --- | --- | --- |
| `AVAudioRecorder` → ADTS `.aac` + `SIGKILL` recovery | Use ADTS `.aac` directly on that device. | Try constant-bitrate `.caf` (IMA4/LPCM) → else `AVAudioEngine` tap + `AVAudioFile(.aac)` → last resort uncompressed PCM `.caf`. |
| 45-min ADTS seek in `AVAudioPlayer`, `SpeechAnalyzer`, `WhisperKit` | Keep ADTS `.aac` as archive format (no remuxing). | Add off-Watch passthrough remuxing to `.m4a` on iPhone/Mac before upload/transcription. |
| Signed Mac CloudKit + Push launched **outside Xcode** | Ship Hardened Runtime Mac app directly. | Enable App Sandbox (compatible since WhisperKit runs fully in-process with zero external CLI). |
| iPhone background `CKSyncEngine` upload of 30-min / 3-hr `AudioFile` | Keep `AudioFile` uploads inside `CKSyncEngine`. | Offload `AudioFile` uploads to a long-lived `CKModifyRecordsOperation` while keeping `Library` in `CKSyncEngine`. |
| On-device `WhisperKit` memory & speed on physical iPhone | Keep `Large v3 Turbo (Compact)` as default iPhone Whisper model. | Default iPhone to `Small (Multilingual)` or `Base (English)` while keeping `Large v3 Turbo` on Mac. |
| Physical iPhone & Watch OS versions | If all devices run OS 26+, optionally raise `Package.swift` floors to `.v26` / tools 6.2. | Keep `Package.swift` at Swift tools 6.0 / `.v15`/`.v18`/`.v11` with `@available(macOS 26.0, iOS 26.0, *)` on Apple Speech. |
