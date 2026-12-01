# Architecture Decision Record & Rejected Alternatives

This document records *why* the architecture in [SPEC.md](../SPEC.md) looks the way it does, including empirical findings and alternatives explicitly rejected during design review so future sessions do not re-introduce known traps.

---

## 1. Capture Format: Crash-Safe Streaming Format over `.m4a` and AAC-in-`.caf`

**Decision:** Capture 24 kHz / 48 kbps mono AAC (~21.6 MB/hr) into a crash-safe streaming format—testing in order during Spike 0:
1. `AVAudioRecorder` writing ADTS `.aac`
2. `AVAudioRecorder` writing constant-bitrate `.caf` (IMA4 at 16 kHz or LPCM)
3. `AVAudioEngine` input tap writing ADTS `.aac` through `AVAudioFile`

Keep the captured format directly in v1; only add off-Watch passthrough remuxing to `.m4a` if Spike 0 finds a downstream reader (`AVAudioPlayer` seek, `SpeechAnalyzer`, or MacWhisper `mw`) mishandling ADTS. Always compute duration from `AVAudioFile.length`, never container header estimates.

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

## 3. Mac App Distribution & MacWhisper Integration: Unsandboxed + `mw` CLI

**Decision:** Ship the personal Mac app **unsandboxed** with **Hardened Runtime**, Development or Developer ID signing, and a provisioning profile carrying CloudKit (`com.apple.developer.icloud-*`), Push (`aps-environment`), and microphone (`com.apple.security.device.audio-input`) entitlements. Invoke `/Applications/MacWhisper.app/Contents/MacOS/mw transcribe` directly via `Process` (behind a `CommandRunner` protocol).

**Why:**
- MacWhisper's `mw` CLI communicates over `~/Library/Application Support/MacWhisper/cli.sock` and explicitly refuses sandboxed callers (macOS treats Unix-socket connections as blocked sandbox access, and child `Process` invocations inherit App Sandbox).
- Apple's macOS capability matrix supports CloudKit and Push for Developer ID / non-sandboxed apps with a provisioning profile and Hardened Runtime (explicitly verified in Spike 0 outside Xcode).
- MacWhisper already wraps local WhisperKit and Parakeet models (e.g., `whisperkit:openai_whisper-large-v3-v20240930`, `parakeet-pro:nvidia_parakeet-v3`), avoiding duplicate WhisperKit bundling and Core ML compilation in v1.

**Rejected alternatives:**
- **Watched Folder polling (`WatchFolderTranscriptionEngine`):** No atomic completion signal, fixed timeouts break on long recordings, depends on user-mutable MacWhisper folder/naming settings, and `defer` cleanup can race with active processing.
- **Mandatory App Sandbox + user-installed `NSUserUnixTask` scripts:** Adds manual script installation into `~/Library/Application Scripts/<bundle-id>/` with zero security benefit for a personal app whose job is invoking local CLI binaries. Kept strictly as a fallback behind `CommandRunner` if Mac App Store distribution is ever needed or if Spike 0 finds an unsandboxed CloudKit quirk outside Xcode.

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

## 6. Deferred Until After Core Pipeline Works

Intentionally out of scope for Spike 0 and Milestone 1:
- Watch complications, Action Button, and `AudioRecordingIntent` (note: `AudioRecordingIntent` requires ActivityKit / Live Activities, which are unavailable on watchOS).
- Embedded in-process WhisperKit (only needed if `mw` is unusable or Whisper is wanted on iPhone).
- Generic user-configurable CLI recipes and HTTP transcription endpoints.
- Speaker diarization (canonical `TranscriptSegment.speaker` field is already present so it drops in with zero schema migration later).
- Foreground iPhone Apple Speech fast pass (`BGProcessingTask` / `BGContinuedProcessingTask`).

---

## Spike 0 Decision Gates & Fallbacks

| Spike 0 Check | If It Passes | If It Fails (Pre-Agreed Fallback) |
| --- | --- | --- |
| `AVAudioRecorder` → ADTS `.aac` + `SIGKILL` recovery | Use ADTS `.aac` directly on that device. | Try constant-bitrate `.caf` (IMA4/LPCM) → else `AVAudioEngine` tap + `AVAudioFile(.aac)` → last resort uncompressed PCM `.caf`. |
| 45-min ADTS seek in `AVAudioPlayer`, `SpeechAnalyzer`, `mw` | Keep ADTS `.aac` as archive format (no remuxing). | Add off-Watch passthrough remuxing to `.m4a` on iPhone/Mac before upload/transcription. |
| Unsandboxed Mac CloudKit + Push launched **outside Xcode** | Ship unsandboxed Mac app with `ProcessCommandRunner`. | Switch Mac target to App Sandbox + `NSUserUnixTask` wrapper script behind `CommandRunner`. |
| iPhone background `CKSyncEngine` upload of 30-min / 3-hr `AudioFile` | Keep `AudioFile` uploads inside `CKSyncEngine`. | Offload `AudioFile` uploads to a long-lived `CKModifyRecordsOperation` while keeping `Library` in `CKSyncEngine`. |
| `mw transcribe --format json` license & schema | Use `--format json` with `MacWhisperOutputParser`. | Switch `CommandLineTranscriptionEngine` preset to `--format srt` with `SubtitleTranscriptParser` (or adopt in-process WhisperKit if `mw` itself is unavailable). |
| Physical iPhone & Watch OS versions | If all devices run OS 26+, optionally raise `Package.swift` floors to `.v26` / tools 6.2. | Keep `Package.swift` at Swift tools 6.0 / `.v15`/`.v18`/`.v11` with `@available(macOS 26.0, iOS 26.0, *)` on Apple Speech. |
