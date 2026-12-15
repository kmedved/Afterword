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

## 8. Candidate Engine: Cohere Transcribe 2 and 2.0 Nano (Evaluated 2026-12-07, Recommended via Direct 8-Bit Core ML)

**Status:** Recommended as a fourth in-process Mac engine (`cohere`) backed by **`FluidVoice-Labs`'s Apache 2.0 8-bit Core ML exports** (precomputed `CohereCrossKV` + native 10 ms `CohereTimingHeads`, zero FluidAudio dependency bump); not wired in yet (sequence after Mac dictation v2.1 Gate G1 and Phase 2 coding accuracy). Parakeet / Fluid Speech Pro stays the Mac Studio dictation default.

**What it is:** Cohere Transcribe 2 (2B) and 2.0 Nano (450M), Apache 2.0, released 2026-12-07. FastConformer encoder + GQA autoregressive decoder, 35 s window, 14 languages (en fr de it es pt el nl pl zh ja ko vi ar), automatic language detection, `verbatim` / `clean` transcript modes, native 10 ms alignment heads, no prompting or custom vocabulary, no diarization. Two Core ML distributions were evaluated head-to-head on M5 Max alongside `Fluid Speech Pro`, `Parakeet TDT v3`, and `Whisper Large v3 Turbo`:
- **FluidAudio (`main`, PR #1234, unreleased — Afterword pins `0.18.5`):** `FluidInference/cohere-transcribe-2.0-nano-coreml` (`q8/`, ~530 MB) and `FluidInference/cohere-transcribe-2.0-coreml` (`f16/` only, ~4.3 GB). Fixed 35 s window, 256-slot KV cache, recomputes cross-K/V every decode step, **no alignment heads / no timestamps**, no `Task.checkCancellation()` inside `CoherePipeline`.
- **FluidVoice-Labs (Apache 2.0, same publisher as `Fluid Speech Pro`, with `SHA256SUMS`):** `FluidVoice-Labs/cohere-transcribe-2.0-nano-coreml-8bit` (**508 MB**, ANE, 3 enumerated windows `5 s` / `15 s` / `35 s`) and `FluidVoice-Labs/cohere-transcribe-2.0-coreml-8bit` (**2.1 GB**, GPU, `35 s`). Both use 8-bit LUT quantization per 16 rows, precomputed `CohereCrossKV`, 352-slot KV cache, and FP32 CPU `CohereTimingHeads` (`ctc_logits` + 10 ms `boundary_logits`).

**1. LibriSpeech head-to-head on M5 Max (same harness and WER normalizer; "long" = 6 whole chapters per subset, 85–516 s each):**

| Benchmark (WER %) | FV 2B 8-bit (GPU) | FA 2B FP16 (ANE) | FV Nano 8-bit (ANE) | FA Nano q8 (ANE) | Fluid Speech Pro | Parakeet TDT v3 | Whisper Large v3 Turbo |
|---|---:|---:|---:|---:|---:|---:|---:|
| test-clean short (400) | **1.72** | — | 1.91 | **1.90** | 2.06 | 2.35 | 2.51 |
| test-other short (400) | **2.71** | **2.71** | 3.45 | 3.41 | 3.61 | 3.76 | 4.31 |
| test-clean long (989 s) | **1.60** (VAD 20 s) / 1.90 | **1.60** (VAD) / 1.87 | **2.17** (VAD 20 s) / 2.70 | 2.17 (VAD 20 s) / 2.36 (30 s) | 2.48 | 2.97 | 2.97 |
| test-other long (1,472 s) | **2.12** (VAD 20 s) / 2.35 | 2.33 / 2.43 (VAD) | 2.53 (VAD 20 s) / 2.66 | 2.40 (30 s) / 2.58 (20 s) | 3.36 | 3.77 | 2.76 |

**2. Throughput, short-clip latency, and memory (M5 Max idle, `test-clean-short` buckets p50 / p95 ms):**

| Engine | Long RTFx (min/hr) | `<5 s` | `5–10 s` | `10–20 s` | `>=20 s` | Peak RAM | Download |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Fluid Speech Pro** | 308–395× (~0.2) | **35 / 39** | **43 / 49** | **57 / 94** | **88 / 107** | 85–149 MB | ~650 MB |
| **FV Nano 8-bit (ANE)** | **110–117× (~0.5)** *(87–88× VAD+tim)* | **60 / 83** | **95 / 132** | **139 / 213** | **225 / 283** | 231–403 MB | **508 MB** |
| **FA Nano q8 (ANE)** | 45–71× (~1.0) | 95 / 118 | 140 / 171 | 215 / 281 | 285 / 366 | 66–160 MB | ~530 MB |
| **FV 2B 8-bit (GPU)** | **29–33× (~2.0)** *(incl. timing)* | 229 / 313 | 338 / 475 | 531 / 735 | 653 / 957 | 4.3–5.3 GB | **2.1 GB** |
| **FA 2B FP16 (ANE)** | 8.6–11.5× (~5–7) | — | — | — | 789 / 2935 *(other)* | 209–262 MB | ~4.3 GB |
| **Whisper Large v3 Turbo** | 20–24× (~2.5–3) | 609 / 755 | 733 / 933 | 943 / 1183 | 1156 / 1356 | 245–619 MB | ~1.5 GB |

*(Adding `CohereTimingHeads` to `FV Nano` adds ~15–50 ms on short clips and ~31 ms on a 30 s clip, so dictation skips the timing head while batch recordings enable it.)*

**3. Real-world Afterword mini-suite (noisy 24 kHz ADTS `.aac` + `LocalVQE` 85/15, multi-speaker diarization, technical/ITN, fillers, fast speech):**
- **Noisy Watch/cafe speech (6–10 dB SNR, 24 kHz ADTS `.aac`):** `Cohere 2B` (both FA FP16 and FV 8-bit identical) achieved **1.75% WER** overall (**0.00%** on both 6 dB clips, raw and `LocalVQE`-denoised), vs. `Fluid Speech Pro` (`5.26%` raw → `4.39%` denoised), `Parakeet TDT v3` (`6.14%`), `Cohere Nano` (`7.02%` raw → `8.77%` denoised), and `Whisper Large v3 Turbo` (`8.77%` raw → `11.40%` denoised).
- **Silence / noise hallucination:** All Cohere and Parakeet builds emitted empty text on 30 s digital silence, `-45 dBFS` room tone, and `-30 dBFS` fan noise; `Whisper Large v3 Turbo` hallucinated `"Thank you."` on both silence and room tone plus a stray `"."` on trailing noise.
- **Multi-speaker diarization alignment (`OfflineDiarizerManager` + `SpeakerAlignment`):**
  - **Pause-chunked FluidAudio Cohere collapsed:** greedy Silero VAD chunking (20 s or 30 s cap) merged consecutive speakers across gaps and dropped speaker attribution to **51.8%–52.7% (`1/6–2/6` turns)** on normal 0.70 s-gap dialogue and **53.8% (`1/8` turns)** on rapid 0.15 s-gap dialogue.
  - **Native `CohereTimingHeads` (FV 8-bit + CTC Viterbi + 10 ms boundary refinement) fully solved it:** **100.0% (`6/6` turns)** on normal dialogue (`0.00%` WER for 2B) and **98.8% (`8/8` turns)** on rapid 0.15 s dialogue — matching `Fluid Speech Pro` (`100.0%` / `98.7%`) and `Whisper Large v3 Turbo` (`100.0%` / `98.7%`).
- **Modern technical / AI-coding & ITN (unassisted, no custom dictionary):** `Cohere 2B` led at **17.81% WER (14/22 exact-case terms)** — nailing `PostgreSQL`, `FastAPI`, `HTTP 200`, `v0.18.5`, `WhisperKit`, `Parakeet`, `CloudKit`, `$1,250.50`, `December 7, 2026` — ahead of `Cohere Nano` (`20.55%`, 13/22), `Whisper Turbo` (`27.40%`, 10/22), `Fluid Speech Pro` (`30.14%`, 9/22), and `Parakeet TDT v3` (`49.32%`, 6/22).
- **Fast continuous speech KV-cache truncation (`315 wpm` nonstop 42.7 s clip):** FluidAudio's 256-slot decoder hit **`cappedWindows = 1`** on 35 s sliding windows (eliminated by `20 s`/`30 s` VAD caps), while `FluidVoice-Labs`'s 352-slot decoder had **`cappedWindows = 0`** across every run (and `9.38%`–`9.82%` WER vs. Parakeet's `18.30%`–`19.20%`). Note: the initial eval harness hardcoded `"cappedWindows": 0` in VAD mode; fixed and re-verified on LibriSpeech long (`0` capped windows across both 20 s and 30 s caps).
- **Language detection & `clean` mode:** Explicit vs. `auto` matched on English (1.90% on LibriSpeech; 0.00% on 1.2–2.5 s English command clips), though Cohere's model card warns `auto` degrades under 3–4 s on multilingual sets, so pass explicit locale when configured and merge VAD chunks `< 4 s`. `clean` mode strips conversational fillers *and* discourse markers (`"Um, so wait, you know, Captain Lake?"` → `"So wait, Captain Lake?"`; `"Ah, very well"` → `"Very well"`), so recordings should default to `verbatim`.
- **Critical Core ML runtime lesson:** Long autoregressive `MLModel.prediction` loops inside Swift `async` contexts **must wrap each decode step in `autoreleasepool {}`**, otherwise Core ML E5RT accumulates autoreleased `IOSurface` buffers and throws `Failed to allocate E5 buffer object (3)` after ~8,000 steps.

**Remaining caveats & non-goals:**
1. **Language coverage differs from Parakeet & Whisper:** 14 languages (adds `zh/ja/ko/ar/vi`, drops `ru/uk/sv/da/fi/cs/hu/ro/bg/hr/sk/sl/et/lv/lt/mt`). Validate locales per model like `ParakeetModelCatalog.supportsLocale`; keep Whisper for the 99-language long tail.
2. **Memory profile of `FV 2B 8-bit` (GPU):** Peaks at `~4.3–5.3 GB` unified RAM — negligible on the always-on **M5 Max (128 GB)** transcription hub, strictly **Mac-only** (never iPhone).
3. **iPhone Jetsam untested:** `FV Nano 8-bit` peaked at `231–403 MB` on Mac; defer iPhone support until physically Jetsam-tested on hardware. *(Superseded by §10: upstream Hex's Neural Engine conversion of Nano runs inside `Afterword-Keyboard` on 8 GB iPhones, measured at a 79 MB peak against a 177 MB limit.)*
4. **No custom vocabulary biasing:** Parakeet (`Fluid Speech Pro`) stays the **Mac Studio** dictation default (2× faster on `<5 s` clips + FluidAudio CTC vocabulary boosting in Phase 2).

**Intended shape (when adopted, after Mac dictation Gate G1 & Phase 2):**
- Separate engine ID `cohere` (`tx-<uuid>-cohere`), `CohereModelCatalog` with `cohere-2.0` (2.1 GB `FluidVoice-Labs` 8-bit GPU) ranked above `cohere-2.0-nano` (508 MB `FluidVoice-Labs` 8-bit ANE) in `TranscriptModelQuality`.
- **Direct Core ML runner in Afterword** (no FluidAudio bump required; credits *"Built by Cohere, quantized by FluidVoice"* under Apache 2.0 with `LICENSE`/`NOTICE` + `SHA256SUMS` verification in `Application Support/Afterword/Models/Cohere`, `isExcludedFromBackup = true`).
- **Batch chunking, cancellation, word-boundary holdback, and word alignment:** Afterword-owned Silero VAD pause-chunker capped at `<= 20 s` (merging `< 4 s` fragments) with cooperative `Task.checkCancellation()`, per-chunk progress, `autoreleasepool` per decode step, and native `CohereTimingHeads` CTC Viterbi + 10 ms boundary alignment feeding `SpeakerAlignment.assignSpeakers(to: [TimedTextPiece], turns:)` directly. When nonstop speech hits the `20 s` cap without a pause, use a **`2.0 s` word-boundary holdback** (pattern from `simonw/cohere-transcribe-ui`): align the `20 s` window with `CohereTimingHeads`, commit words ending before `18.0 s`, and carry the trailing `~2 s` of audio as the start of the next window so words are never split mid-syllable without overlapping LCS guesswork.
- **Live transcription & dictation preview state machine (`AfterwordCore`, engine-agnostic):** Port the `LiveSession` architecture from `simonw/cohere-transcribe-ui` as a pure, zero-ML Swift state machine in `Packages/AfterwordCore` fed 16 kHz mono `Float32` PCM from an in-process `AVAudioEngine` tap (no Python/WebSocket layer) and a `transcribe(samples, withTimestamps:)` closure, driving **either** `Fluid Speech Pro` (`35–57 ms` on ANE) **or** `FV Nano 8-bit` (`60–139 ms` on ANE):
  - **Adaptive energy VAD (30 ms / `480`-sample frames):** Rolling 3 s (`100`-frame) RMS history, `noise = p10(recent_rms)` with a cold-start ambient floor guard (so speaking immediately on Record/hotkey does not bias the initial threshold upward), speech when `rms > max(0.006, noise * 3)`.
  - **500 ms pre-roll (`17` frames):** Ring buffer prepended at speech onset (`segStart = frameStart - preroll`) so initial consonants are never clipped.
  - **Rolling non-timestamped partials (`0.3 s` cadence, `>= 0.25 s` speech):** A single serial worker drains queued audio and re-decodes the full open utterance without timing heads, replacing the uncommitted partial text in place (automatic backpressure: slow ticks jump straight to the latest audio instead of queuing stale work).
  - **Pause / stop commit (`1.0 s` silence) with trailing-silence retention:** Runs one final timestamped pass over the entire utterance **including trailing silent frames** (so quiet final words missed by energy VAD are not chopped off), emits `final` with absolute offsets (`segStart + word.start`), clears the partial, and drops noise bursts `< 0.25 s`.
  - **Forced word-boundary commit (`2.0 s` holdback):** When nonstop speech reaches `maxSegment`, runs with word timestamps, commits words with `end <= duration - 2.0 s`, slices raw PCM at `int(keep[-1].end * 16000)`, resets `silence = 0`, and carries the trailing `~2 s` into the next open segment (or drops all but the last `2.0 s` if nothing was recognizable). Cap live `FV Nano 8-bit` at **`15.0 s`** (`~13 s` commits) so every live partial and commit stays inside Nano's fast `5 s / 15 s` ANE encoder shapes (`60–139 ms`) and never triggers the slower `35 s` shape mid-speech (`20.0 s` remains optimal for offline batch VAD and `2B`).
  - **Cross-boundary stitching:** Track `continuing = !endsWithTerminalPunctuation([.!?。？！])`; while `continuing`, lowercase the first character of the next segment's partials and commit only when `len > 1 && first.isUpper && second.isLower && !startsWith("I'")` (preserving `"I'"`, acronyms, and inner-caps), and omit spaces between adjacent CJK characters.
  - **Dual consumers:** Powers both **live Mac dictation HUD preview** (Phase 5) and **opt-in live transcription while recording on Mac** (parallel 16 kHz PCM tap alongside `AudioCaptureService`, leaving v1's crash-safe `.aac` archive untouched; Stop produces an immediate timestamped transcript while the M5 Max hub can still run `Cohere 2B` + diarization afterward as a separate `tx-<uuid>-…` record).
- **`Cohere Transcribe 2 (2B)`:** Top-accuracy opt-in batch engine on the always-on **M5 Max** compute hub (runs on GPU, 29–33× RT, ~2 min/hr, zero ANE contention).
- **`Cohere 2.0 Nano`:** Opt-in Mac recording engine (~110× RT) and explicit opt-in dictation choice (never silent fallback; Parakeet remains Mac Studio dictation default). Defer iPhone until physically tested.
- **Multi-engine transcript diff view:** Because Afterword already persists separate `tx-<uuid>-<engine>` records per engine, add an inline word-level diff toggle when a recording has transcripts from two or more engines (e.g., comparing `cohere` against `parakeet` or `whisperkit`).

*(Harness, real-world audio suite, and raw JSONL results were generated in `/tmp/afterword-cohere-eval`, outside the repo.)*

---

## 9. Native Metal 4 GPU Backend for Cohere Transcribe 2 (2B) & 2.0 Nano (Evaluated & Shipped 2026-12-08)

**Status:** Shipped on macOS 26+ Apple Silicon (`App/Shared/CohereMetal/CohereMetalKernels.metal` + `CohereMetalEngine.swift` + pure-Swift `CohereMetalModelConverter` in `AfterwordCore`), with automatic fallback to `CohereCoreMLRunner` (FluidVoice-Labs 8-bit Core ML) on older macOS or existing Core ML installs.

**Why:** Adapting Bradley Farquharson's MIT-licensed `cohere-metal` Metal 4 (`mpp::tensor_ops`) Nano kernels for **both Nano (`D=768, HD=96`) and 2B (`D=1280, HD=160`, identical 1024-wide decoder)**, adding dynamic 14-language prompts, pure-Swift `model.safetensors` → `weights.bin` conversion (zero Python), and GPU CTC + 10 ms dilated-conv alignment heads eliminates Core ML overhead and ANE contention completely:

| Metric (M5 Max, same audio & WER normalizer) | `cohere-metal` 2B (Metal 4 GPU) | Core ML 2B 8-bit (GPU) | `cohere-metal` Nano (Metal 4 GPU) | Core ML Nano 8-bit (ANE) | Fluid Speech Pro (ANE) |
|---|---:|---:|---:|---:|---:|
| `test-clean-short` WER (400) | **1.66%** | 1.72% | 1.93% | 1.91% | 2.06% |
| `test-other-short` WER (400) | **2.64%** | 2.71% | 3.40% | 3.45% | 3.61% |
| Noisy Watch `.aac` 6–10 dB WER | **1.75%** | **1.75%** | 7.02% | 7.02% | 5.26% |
| Technical / AI-coding WER (exact terms) | **17.81%** (14/22) | **17.81%** (14/22) | 20.55% (13/22) | 20.55% (13/22) | 30.14% (9/22) |
| Long-form throughput (`clean` / `other` avg) | **269×** (13 s/hr) | 29× (2.1 min/hr) | **870×** (4 s/hr) | 88× (VAD+tim) | 352× (10 s/hr) |
| Short-clip latency `<5 s` / `5–10 s` / `>=20 s` (p50 ms) | **29 / 36 / 68** | 229 / 338 / 653 | **10 / 13 / 26** | 60 / 95 / 225 | 35 / 43 / 88 |
| 8 s dictation under heavy ANE load (p50 ms) | **39.3 ms** | — | **13.3 ms** | 350.7 ms | 70.7 ms |
| Dirty peak RAM (+ read-only evictable `mmap`) | **400–460 MB** (+4.0 GB) | 4.3–5.3 GB | **330–385 MB** (+0.85 GB) | 231–403 MB | 85–149 MB |

**Key design choices:**
- **Zero-Python conversion on download:** Downloads official `CohereLabs/cohere-transcribe-2.0[-nano]` (`Apache 2.0`), verifies SHA-256 via HuggingFace `x-linked-etag` when present, folds BatchNorm + bridge projections in pure Swift (`CohereMetalModelConverter`), writes 16 KiB page-aligned `weights.bin` (`isExcludedFromBackup = true`), and deletes the raw `model.safetensors`.
- **Native GPU alignment heads:** Lazy-allocated alignment buffers run only when `includeTiming == true` (batch recordings, diarization, 20 s holdback), keeping dictation footprint minimal while feeding Afterword's shared `CohereWordAligner` (Viterbi + 10 ms boundary refinement).
- **Zero-idle-power GPU clock wake:** Push-to-talk fires a single ~1–2 ms silent Metal dispatch asynchronously on hotkey **key-down** instead of a background heartbeat, avoiding idle battery draw while keeping release latency at full warm GPU clocks (`~13 ms` Nano / `~38 ms` 2B).
- **Both `Cohere 2.0 (2B)` and `Cohere 2.0 Nano` exposed in Mac Dictation:** Because Metal 4 2B beats Fluid Speech Pro on short-clip latency and stays ~39 ms under ANE load, `.cohere2B` joins `.cohereNano`, `.parakeet`, and `.appleSpeech` as an explicit user-selectable dictation engine (still no silent engine fallback; Parakeet + CTC `MacVocabularyBooster` remains selectable for custom project-symbol boosting).
- **In-app M5 Max hardware verification (`Afterword-Mac`):**
  - `--verify-cohere --with-diarize`: both Nano (`658` tensors) and 2B (`1266` tensors) ran `[Metal 4 GPU]` with exact **6/6 turns** on `conv_normal.wav` (`41.8 s`, cold 1.11 s 2B / 1.57 s Nano) and **8/8 rapid turns** on `conv_rapid.wav` (`30.2 s`, cold 0.79 s 2B / 0.48 s Nano).
  - `--verify-dictation --dictation-via-capture` (Gate G1 `< 300 ms` p95, `0` empty runs): **Nano** `20–42 ms` p50 (`28–66 ms` p95 idle; `33–40 ms` p95 ANE-contended across `08s`/`30s`, `97 ms` warm-up); **2B** `45–65 ms` p50 (`46–67 ms` p95 idle; `55–71 ms` p95 ANE-contended across `08s`/`30s`, `302 ms` warm-up).

---

## 10. In-Keyboard iPhone Dictation Engines (Measured on a Physical iPhone Duo, 2026-12-08)

**Decision:** Keyboard dictation transcribes **inside the keyboard extension** (no app switch, no warm session) with **Cohere Transcribe 2.0 Nano** on iPhones with 8 GB or more and **Parakeet TDT v2 (English)** elsewhere (`CohereNanoKeyboardPolicy.recommendedEngine`). Apple Speech takes a dictation while the model downloads or loads, past Nano's 35 s window, or when the keyboard is short of memory, and the keyboard's diagnostics log records why. Afterword downloads the chosen model on unmetered networks. Models live in the App Group (`Library/Application Support/models`) so the keyboard can load them; the keyboard only loads folders marked complete. Ported from upstream Hex (MIT), which ships both in its keyboard.

**Why it was wrong before:** Afterword's keyboard only ever used Apple Speech, and on iOS 27 it reported Apple's model as missing (`AssetInventory.status` → `supported`) because the keyboard process hadn't reserved the locale itself, so Automatic sent every dictation to the app. The keyboard now reserves the locale (installed in 0.03 s when the app already has the files).

**Method (fully automated, `scripts/keyboard-bench`):** a bench build (`AFTERWORD_BENCH`) runs each engine over fixture WAVs inside the real keyboard process, launched through Afterword's bench host with `devicectl`; the Mac scores the output with one text normalizer for every engine. Fixtures (545 clips, 66 min, references fixed in advance): LibriSpeech test-clean / test-other (100 each), FLEURS en_us (100, levelled to -26 dBFS), LibriSpeech-clean mixed with six-speaker café babble at 10 dB and 5 dB SNR and pink noise at 10 dB (40 each), dictation-style TTS sentences with names, numbers and coding terms in four voices (120; synthetic, so for comparing engines only), two long clips (42 s, 82 s), and three silence/noise clips. iPhone Duo (iPhone19,4), iOS 27.3, keyboard memory limit 177 MB.

| WER % (lower is better) | Apple Speech | **Cohere Nano** | **Parakeet V2** | Fluid Speech Pro | Parakeet Ultra | Parakeet v3 | Parakeet Redux |
|---|---:|---:|---:|---:|---:|---:|---:|
| LibriSpeech clean | **2.00** | 2.25 | 2.30 | 2.35 | 2.54 | 2.98 | 2.83 |
| LibriSpeech other | 5.17 | 3.72 | **3.37** | 4.53 | 4.07 | 5.00 | 5.87 |
| Babble 10 dB | 5.58 | **2.85** | 3.21 | **2.85** | 3.33 | 3.56 | 4.63 |
| Babble 5 dB | 19.12 | 6.18 | 9.03 | **6.06** | 6.41 | 8.43 | 8.91 |
| Pink noise 10 dB | 3.09 | **2.26** | 2.49 | 2.97 | 3.09 | 3.33 | 3.80 |
| FLEURS | 7.46 | 5.05 | **4.69** | 5.19 | 4.92 | 5.37 | 6.33 |
| Dictation TTS (exact terms /108) | 8.84 (77) | **4.07 (94)** | 5.52 (90) | 5.32 (85) | 5.46 (87) | 4.63 (86) | 7.80 (63) |
| Long 42 s + 82 s | **0.59** | over 35 s → Apple | 1.18 | 1.18 | 1.18 | 1.18 | 1.18 |
| **All (excluding long for Nano)** | 6.40 | **3.77** | 4.05 | 4.10 | 4.10 | 4.52 | 5.46 |
| Text on silence (3 clips) | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| Recognition p50 / p95 ms | 89–112 / 183–232 | 81 / 120 | **53–59 / 101–108** | 81 / 219 | 76 / 210 | 81 / 220 | 199 / 436 |
| Keyboard peak footprint MB (limit 177) | 30–39 | 79 | 50–52 | 72 | 50 | 56 | 53 |
| First load (compiles) / cached reload | — | 26.4 s / 0.2 s | 11.8–13.7 s / 0.3 s | 9.2 s / 0.2 s | 11.3 s / 0.3 s | 15.5 s / 0.2 s | 5.4 s / 0.5 s |

Two runs on the same fixtures (`apple-speech` and `parakeet-tdt-v2` ran in both; their WER matched exactly, latency within run-to-run noise). No fixture ended the keyboard process.

**Notes:**
- Apple Speech wins only on clean read speech and long-form; it collapses in babble (19.1% at 5 dB) and misses names and terms (`Maya` → "Mighty and", `PostgreSQL` → "post-Ger SQL").
- Cohere Nano's reload in the same process read a *fall* in Neural Engine memory (the earlier load's memory hides the rise), which the ported check took as "not on the Neural Engine"; it now asks Core ML's compute plan when there's no rise (`CohereNanoKeyboardPolicy.loadVerdict`).
- Linking FluidAudio grows the keyboard binary from 8 MB to 27 MB; the keyboard's resting footprint stayed 25–36 MB.
- Not yet measured: the same engines on a 6 GB iPhone (131 MB limit), a real microphone path (speaker → mic), and a cleanup pass after recognition.
- **A recording is never lost to an engine that isn't ready.** Each dictation is saved as a `KeyboardPendingRecording` as it starts transcribing (the record in the App Group bridge, the WAV in the keyboard's own temporary folder). When the chosen model is still loading and Apple Speech's model isn't installed, the dictation waits for the load (up to 60 s) instead of failing. A recording no engine could transcribe (short of memory, Apple Speech's model missing, a failure), or one iOS ended the keyboard during, is transcribed by the next keyboard. Its text types itself into its own field only if fresh (60 s) and never reported as failed; otherwise it's offered as Paste dictation, so a dictation said again is never typed twice. A recording is tried at most 3 times and kept at most 24 h. Empty text from Nano or Parakeet means nothing was heard (none of the 542 speech clips came back empty from any engine), so it no longer triggers a second Apple Speech pass, which used to wait 12 s and switch dictation to the app when Apple's model was missing.
- **Load order and guards.** The speech model never loads while the typing model loads (it waits up to 20 s), and the typing model never starts while a speech model loads. Parakeet now has Cohere Nano's crash-loop guard (two loads in a row that ended the keyboard set the variant aside for a day; downloading it again clears that). Choosing another engine releases the one not chosen, and a settings change applies to a keyboard already on screen.
- **Diagnostics for automated checks** (`keyboard.log`, App Group `Library/Application Support/diagnostics`, never text). Each dictation logs one `dictation:` line of `key=value` fields, quoted where a value has a space:
  - `engine`: whose text it is (`cohere-nano`, a Parakeet variant, `apple-speech`, or `none`).
  - `result`: `text`, `empty` (nothing heard), or `kept` (no engine transcribed it; it's waiting for the next keyboard).
  - `selected`, `fallback` and `reason`: the chosen engine, why it didn't take the dictation, and why nothing did.
  - `waited`, `audio`, `peakDBFS`, `flush` (Stop until the microphone page hands over its last buffer), `total`.
  - `typing` and `typingReady`: the typing model's state.
  - `pending=retry` and `attempt`: on a retried recording.
  - `footprintMB`, `availableMB`, `limitMB`, `neuralMB`: memory.

  Each Dictate tap logs a `route:` line with the same typing and memory fields. Each dictation that ends with text logs `inserted: how=typed|held stopToField=…s`, timed inside the keyboard from Stop. The log also has `assets:` lines (the readiness check), `pending:` lines (a recording kept, retried, replaced or discarded), `engine:` lines (load ordering), and the typing model's own `typing model:` lines.

---

## 11. Shared Phonetic Dictionary Matching (`SoundAlikeSpelling`), Reliability Hardening & Packaging (2026-12-08)

- **Shared `SoundAlikeSpelling` in `AfterwordCore`:** Ported Hex's MIT-licensed `SoundAlikeSpelling` (folded English orthography + voicing-preserving Metaphone `SoundKey`) directly into `DictationFormatter.format(...)` right after `DictationVocabulary.restoringTermSpellings(...)` for all non-`.verbatim` styles. Both Mac push-to-talk and the iPhone keyboard share it automatically at **0 MB model RAM and sub-millisecond latency**:
  - Literal-token boundaries (`@ / + _ - . \ = # $ ~` and backticks) protect emails (`Stacy@example.com`), paths (`/Users/Stacy/config.json`), flags (`--Stacy`), URLs, and snake_case identifiers; months/weekdays (`May`) are never respelled; pairs where both words are `<= 4` letters use a 1-edit budget; and real-lexicon `isCommonWord` checks (`MacEnglishWordChecker` on Mac, memory-mapped `KeyboardCommonWordChecker` using Hex's `en.valid` + `en.names` on iOS) prevent rewriting common sentence openers (`Fill`, `Free`, `Less`, `Lie`, `Mark`) and lowercase English words (`morning commute` vs `commit`).
  - Verified by a 64-case fixed reference quality suite and a **210,626-word `/usr/share/dict/words` sweep (`0` false positives)** (`SoundAlikeAndReferenceScorerTests.swift`). On Mac Studio's reproducible 40-prompt G2 bench (`scripts/dictation-g2-bench.sh --dictation-engine cohere2B`), Cohere 2.0 2B Metal 4 GPU achieved **`17.57% → 8.11%` WER**, **`36.2% → 62.1%` exact tokens**, **`0/8` prose false rewrites (`0.00%` prose WER)**, and **`37 ms` p50 / `44 ms` p95**.
- **Mac Dictation fidelity, Hub symbol sync, & crash safety:**
  - `MacEnglishWordChecker` wires `isWord` into `DictationPipeline.Input` for mid-sentence continuation casing; `DictationPipeline` re-applies dictionary/symbol spellings after LLM cleanup (outside Edit Mode and `.verbatim`); Select-to-Rewrite **Edit Mode defaults to off** (`editModeEnabled = false`, Terminal-blocked even when opted in — verified live on Mac Studio with `--check-selection`).
  - **Hub-synced project symbols:** Each Mac with pinned repos publishes its own `DictationProjectSymbols` (`dictation-project-symbols-<hostID>`, max 200 sanitized multi-part identifiers, zero paths/audio) to the CloudKit `Library` zone — even when push-to-talk is disabled on a transcription hub. Verified live: M5 Hub scanned 5 pinned repos (4,720 files) → published 200 symbols → Mac Studio applied all 200 into `Dictation/synced-project-symbols.json`.
  - **Crash-safe `.aac` & tombstone fencing:** `scripts/verify-mac-aac-crash.sh` verified live `SIGKILL` recovery (`2987 ms` clean + `2944 ms` mid-frame truncation) and 6/6 tombstone anti-resurrection checks on signed `Afterword-Mac`.
- **iPhone in-keyboard hardening, telemetry, live preview, & host-app cleanup:**
  - Audited upstream Hex's `CleanupTaggerV3.1`: Hex forbids bundling cleanup ML weights inside `HEXKeyboard.appex`. Afterword keeps `Afterword-Keyboard.appex` deterministic + `SoundAlikeSpelling` (`66.7 MB / 177 MB` measured peak on physical Duo with `Cohere Nano` + `HexTypingLM-38M`) and puts opt-in AI cleanup (`FoundationModels` out-of-process + BYOK Claude, defaulting to `.rulesOnly`) strictly in the host app's warm session (`PhoneDictationSessionService` + `iPhoneKeyboardSettingsView`).
  - Hardened all keyboard P1/P2 paths (locked by 42 KeyboardKit Simulator tests across 13 suites): sticky warm-session Paste offers (`KeyboardDictationDelivery`), durable retry save + read-back before WAV delete + `KeyboardWAVRepair` (`KeyboardPendingRecordingStore`), `protectedTerms` mid-sentence casing, 1,024-chunk WebCapture drain (`KeyboardCaptureChunkLedger`), immediate `keyboardWillHide` checkpoint + 100 ms flush, non-blocking local-engine readiness & queued typing-model status, privacy-safe "Last dictation" telemetry in Settings, persistent Retry/Paste strip actions, and opt-in live word preview (`KeyboardLivePreview`, off by default, 96/64 MB memory guard).
  - **Cohere Nano restart-without-reinstall cache proof (physical iPhone Duo `iPhone19,4`, iOS 27.3, 2026-12-09):** Measured across two separate extension process restarts with **zero reinstall** (an 80-minute restart and an **11.5-hour overnight eviction** with `0` running `Afterword-Keyboard` processes before launch): `HexTypingLM-38M` reloaded in `0.09–0.14 s (compiled before)` (`28–30 MB`), `assets:` ran non-blocking (`checked=background`), and **Cohere Nano reloaded in `0.3 s (cached)`** (`24.2–36.0 MB / 177 MB`, `neural rise 426 MB`). The very first dictation after overnight eviction ran directly on `cohere-nano` (`typingReady=true`, `0.14 s` transcription, `flush=0.06 s`, `footprintMB=51.9`, plus live `checkpoint=hide` verification). The 26–35 s Core ML compile occurs only after an app install/update, never on routine iOS keyboard eviction.
  - **Full `--lane automatic` + opt-in Live Word Preview hardware pass (physical iPhone Duo `iPhone19,4`, iOS 27.3, 2026-12-09):** Verified with zero reinstall after a fresh keyboard process (`0` background transitions, `0` Jetsam):
    - `--lane automatic --require-typing-ready` (`109.1 s`): Clip 1 (`quick-message`, `5.8 s`) ran `cohere-nano` at `0.00%` WER (`0/9`, `transcribe=0.31 s`, `stopToField=0.32 s`, `56.2 MB / 177 MB`, `checked=background`); Clip 2 (`keyboard-long`, `52.1 s`, `610` chunks `capture=complete`) routed to `apple-speech` (`fallback="longer than 35 s"`) at `1.29%` WER (`2/155`, passing the `<= 3.0%` gate, `stopToField=0.66 s`, `57.1 MB`); Clip 3 (`Draft ` + `quick-message`, `6.1 s`) ran `cohere-nano` at `0.00%` WER (`0/10`, `transcribe=0.16 s`, `stopToField=0.19 s`, `typingReady=true`, `57.5 MB`); and Settings live-displayed `"Last dictation, Cohere Nano · 194 ms"`.
    - `--lane live-preview`: with **Live Word Preview** enabled concurrently alongside `Cohere Nano` + `HexTypingLM-38M`, `preview: result=on` peaked at **`62.5 MB / 177.0 MB`** (`114.5 MB` available headroom — well above the `64 MB` stop guard), and final dictation completed on `cohere-nano` at `0.00%` WER (`transcribe=0.11 s`, `stopToField=0.20 s`, `typingReady=true`, `58.2 MB`), with Live Preview cleanly restored to OFF afterward.
- **205-pair Mac cleanup comparison & 540-clip real Cohere Nano ASR evaluation (`scripts/dictation-cleanup-bench.sh`, M5 Max, 2026-12-09):** Evaluated `rulesOnly` vs. allowlist-based **`Automatic`** (chat/mail/notes apps only — remote viewers like Darko Viewer / Screen Sharing / Chrome Remote Desktop, terminals, coding tools, and unknown apps ALWAYS stay on `rulesOnly`) vs. all-apps **`FoundationModels`** (`temperature=0.1`, production `DictationCleanupSkipPolicy` + `DictationCleanupGuard` + post-LLM style enforcement, uncontaminated prompt with zero bench examples, plus 5 casual profanity controls):
  - **205-pair synthetic bench (`rulesOnly` vs `Automatic` vs all-apps FM):**
    - **`rulesOnly`:** `136/205` (`66.3%`) overall, `30/30` Controls (`0` drifts), `24/25` Code & CLI (`1/3 ms`), `0/25` Self-corrections, `0/25` ASR & homophones, `13/25` WhatsApp texting, at `1 ms` p50 / `2 ms` p95.
    - **`Automatic` (allowlist per-app FM):** **`178/205` (`86.8%`) overall**, **`30/30` Controls (`0` drifts, including `5/5` casual profanity preserved verbatim with zero censoring/euphemisms)**, `0` preambles/fences, `0` em-dashes, **`24/25` Code & CLI at `1 ms` p50 / `3 ms` p95**, `21/25` Self-corrections, `24/25` Fillers & stutters, `24/25` Spoken lists (`ls_08` rewrote `iPhone Duo` → `iPhone Pro`), `25/25` Names & amounts, `19/25` WhatsApp texting (**0 dropped clauses** and `wa_08` prompt-injection fixed!), and **`11/25` (`44%`) out-of-sample ASR & homophones**, at `538 ms` p50 / `733 ms` p95 (`max 800 ms`).
  - **13-Configuration Head-to-Head Benchmark (205 synthetic pairs + 540 real physical-iPhone Cohere Nano clips, M5 Max, 2026-12-09):** Evaluated all contenders through the exact production `DictationPipeline` + `DictationCleanupGuard` + uncontaminated V1 prompt (`OPENAI_API_KEY` hit its `2026-12-09` grant expiry with HTTP 429 `credit_balance_exhausted`, so `gpt-6.1-terra` and `gpt-6-luna` were measured single-utterance-per-call via signed-in Codex CLI for exact accuracy; live Anthropic probing also fixed `AnthropicCleanupClient` `max_tokens` `256 → 1,024`, `thinking.type=between_tools` on Sonnet 5.5, and `thinking.type=disabled` on Haiku 5.5):
    - **`Claude Sonnet 5.5` (`between_tools`, BYOK Anthropic — #1 real WER):** `197/205` (`96.1%`, `28/30` ctrl, `24/25` homophones, `22/25` WhatsApp, `750 ms` p50) · 540 real clips: **`5.05% → 4.56%` (`-0.48 pp`, `54` imp / `27` hurt, `667 / 1,146 ms`)**.
    - **`Gemini 3.5 Flash-Lite` (`thinkingLevel=MINIMAL`, BYOK Google — #1 speed/accuracy Pareto winner):** **`199/205` (`97.1%`)** (**`30/30` ctrl**, `25/25` code, **`24/25` homophones** incl. `"Iranian in Spain"`, `22/25` WhatsApp, **`460 / 609 ms`**) · 540 real clips: **`5.05% → 4.69%` (`-0.35 pp`, `44` imp / `23` hurt, `462 / 611 ms` — faster than on-device Apple FM!)**.
    - **`Gemini 3.5 Flash` (`tb=0`, BYOK Google):** `199/205` (`97.1%`, `30/30` ctrl, `25/25` code, `23/25` homophones, `22/25` WhatsApp, `885 ms`) · 540 real clips: **`5.05% → 4.80%` (`-0.24 pp`, `50` imp / `28` hurt, `931 / 1,341 ms`)**.
    - **`Gemini 4 Hydrogen` (`thinkingLevel=LOW`, BYOK Google — lowest regression count):** `198/205` (`96.6%`, `30/30` ctrl, **`25/25` homophones** incl. `"Iranian in Spain"`, `21/25` WhatsApp, `1,209 ms`) · 540 real clips: **`5.05% → 4.81%` (`-0.23 pp`, `32` imp / ONLY `15` hurt, `1,156 / 2,058 ms`)**.
    - **`Gemini 3.6 Flash` (`tb=0`, BYOK Google — #1 synthetic):** **`200/205` (`97.6%`)** (`30/30` ctrl, `25/25` self-corr, `25/25` code, `23/25` homophones, **`23/25` WhatsApp**, `921 ms`) · 540 real clips: **`5.05% → 4.86%` (`-0.18 pp`, `48` imp / `27` hurt, `940 / 1,256 ms`)**.
    - **`GPT-6.1 Terra` (`effort=none`, OpenAI — accuracy via Codex CLI):** **`199/205` (`97.1%`)** (`30/30` ctrl, `25/25` self-corr, `25/25` lists, `24/25` homophones incl. `"Iranian in Spain"`, `21/25` WhatsApp, `63` wins / `0` regressions) · 540 real clips: **`5.05% → 5.04%` (`-0.01 pp`, `37` imp / `28` hurt; FLEURS `5.85% → 5.20%`, LibriSpeech Clean/Other improved; `+15` on `dictation-tts` from resolving `tts-19`/`tts-02` self-corrections against verbatim refs)**.
    - **`Rules Only` (baseline):** `136/205` (`66.3%`, `30/30` ctrl, `0/25` homophones, `13/25` WhatsApp, `1/2 ms`) · 540 real clips: **`5.05%` (`0.00 pp`)**.
    - **`Claude Haiku 5.5` (`thinking=disabled`, BYOK Anthropic):** **`197/205` (`96.1%`)** (`30/30` ctrl, `25/25` code, `21/25` homophones, `21/25` WhatsApp, **`623 / 834 ms`**) · 540 real clips: **`5.05% → 5.13%` (`+0.08 pp`, `28` imp / `28` hurt, `616 / 1,047 ms`; FLEURS `-14` words, `+15` on `dictation-tts` self-corrections)** — strictly faster & better than `Haiku 5.5 (effort=low)` (`193/205`, `5.18%`, `715 / 1,618 ms`).
    - **`Gemini 3.1 Flash-Lite` (`tb=0`):** `197/205` (`96.1%`, `25/25` homophones, `28/30` ctrl) · 540 real clips: `5.05% → 5.81%` (`+0.77 pp`, `44` imp / `84` hurt, `731 / 1,009 ms`) — superseded completely by `Gemini 3.5 Flash-Lite (MINIMAL)`.
    - **`Apple Foundation Models` (`~3B`, on-device free):** `175/205` (`85.4%`, `178/205` under `Automatic`, `30/30` ctrl incl. `5/5` profanity, `11/25` homophones, `19/25` WhatsApp) · 540 real clips: `5.05% → 6.36%` (`+1.31 pp`, `15` imp / `105` hurt, `560 / 911 ms`).
    - **`GPT-6 Luna` (`effort=none`, OpenAI — accuracy via Codex CLI):** `195/205` (`95.1%`, `30/30` ctrl, `22/25` homophones) · 540 real clips: `5.05% → 6.41%` (`+1.36 pp`, `38` imp / `84` hurt) — paraphrases clean prose.
    - **`Qwen2.5-14B-Instruct-4bit` (local MLX on M5 Max, 8.3 GB):** `193/205` (`94.1%`, `29/30` ctrl, `25/25` code, `19/25` homophones) · 540 real clips: `5.05% → 7.95%` (`+2.91 pp`, `25` imp / `178` hurt, `861 / 2,026 ms`).
  - **Decision locked:** Keep **`Rules Only` as default** when no BYOK key is configured. For opt-in BYOK cloud cleanup across Mac and iPhone keyboard, **`Gemini 3.5 Flash-Lite` (`thinkingLevel=MINIMAL`: `462 ms` p50 / `611 ms` p95, `199/205`, `30/30` ctrl, `-0.35 pp` real WER, pennies/month)** and **`Claude Sonnet 5.5` (`between_tools`: `667 ms` p50, `197/205`, `-0.48 pp` real WER)** are the clear #1/#2 winners, with **`GPT-6.1 Terra` (`effort=none`: `199/205`, `30/30` ctrl, `-0.01 pp` net / strong FLEURS & LibriSpeech gains)** as the best OpenAI choice once the monthly OpenAI credit renews, **`Claude Haiku 5.5` (`thinking=disabled`: `616 ms`, `197/205`, `30/30` ctrl)** as the fast/cheap Anthropic alternative, and **`Gemini 4 Hydrogen` (`LOW`: `1,156 ms`, `25/25` homophones, only `15/540` hurt)** for maximum conservatism when latency isn't tight. Live physical iPhone Duo hardware verification of both in-keyboard BYOK `Gemini 3.5 Flash-Lite` and in-keyboard `FoundationModels` XPC is recorded in §13 below.
- **Hex's `CleanupTaggerV3.1` cleanup tagger, measured (M5 Max, 2026-12-09; adopted as the opt-in Fast Local tier, see §13).** Hex announced "Clean up what I say" as a small local tagger that removes fillers, stutters and self-corrections and formats times and emails, and that "can't hallucinate". The model is `jhu-clsp/ettin-encoder-32m` (Apache 2.0) fine-tuned by Hex, with a 15-state span CRF plus punctuation, case and number-formatting heads. It ships as a 30 MB INT8 Core ML download (`model-cleanup-tagger-3`, SHA-256 `7fe0c6d2…1f603`) that runs on the CPU only. In Hex for iPhone it runs only in the host app: the keyboard extension carries no cleanup weights, and in-keyboard English dictation gets no filler cleanup. We copied Hex's Swift runtime verbatim into a bench-only target (since moved into `AfterwordCore`; see `scripts/cleanup-bench/FAST_LOCAL.md`) and scored it with the same pipeline and guards as the LLM tiers:
  - **205 synthetic pairs (`--stage tagger`, after Afterword's rules, `qwen3` policy):** `166/205` (`81.0%`) against `136/205` for Rules Only and `175/205` for Apple Foundation Models. Latency is `3 ms` p50 and `7 ms` p95, it applied to 198 cases, and nothing failed or timed out. It won 32 cases and lost 2. Self-corrections went `0/25 → 17/25`, fillers and stutters `19 → 25/25`, WhatsApp texting `13 → 22/25`, and ASR homophones stayed at `0/25`, since a tagger can only delete or reformat. The 2 losses were `git commit -m` losing `commit`, so it must stay out of code and terminal apps as the LLM tiers do, and a control sentence's "third" becoming "3rd". Running it on the raw transcript first, in Hex's order (`--stage tagger-pre`), scored `162/205` with 7 losses, because it fights `SpokenCodeSymbols` ("dash dash build" became "-- build").
  - **540 real phone clips × 3 engines (`--tagger-asr auto`):** On LibriSpeech, FLEURS and the noisy sets it changed at most 2 words per set. WER moved `5.05% → 5.30%` on Cohere Nano, `5.34% → 5.47%` on Parakeet V2 and `8.01% → 8.32%` on Apple Speech, almost all of it in `dictation-tts`, whose references are verbatim. Per prompt on Cohere Nano, it left the 27 fluent prompts' words alone, apart from 2 correct format fixes (`6.15 → 6:15`) and one unit abbreviation (`gigabytes → GB`). On the 3 prompts with disfluencies it got one right (`tts-02`: "Tuesday, actually Wednesday" → "Wednesday") and damaged two. `tts-16`: "So I was thinking, maybe we could…" became "So Maybe we could…". `tts-19`: "Turn off the feature flag, wait, no, leave it on…" became "Turn off the feature Leave it on…". The model marked only "flag," as the retracted words, so half of the retracted instruction survived, and Hex's safety layer, which restores whole spans only, did not catch it. The BYOK LLM tiers resolve `tts-19` correctly.
  - **Memory:** loading and running it adds about `33 MB` peak memory footprint (`2.2 → 35.2 MB`; `95 MB` RSS including mapped weights). That fits the Mac and the iPhone host app's warm session. Inside the keyboard it would sit on top of the `62.5 MB` measured peak (`Cohere Nano` + `HexTypingLM-38M` + Live Word Preview), which is unverified on device.
- **Packaging & verification gate:** Added `PrivacyInfo.xcprivacy` across all 5 targets, complete `THIRD_PARTY_NOTICES.md` + Mac/iPhone Acknowledgements UI, automatic build-phase stripping of unused `FluidAudio_LuxTtsG2pResources.bundle` (eSpeak NG GPL-3.0 / CC BY-SA TTS data) from `Afterword-Mac`, `Afterword-iPhone`, and `Afterword-Keyboard` verified absent by one-command `./scripts/verify-all.sh` (6/6 steps passing). Deploy `DictationProjectSymbols` schema to CloudKit Production alongside the Watch hardware pass before external distribution.

## 12. iPhone Keyboard: Hex Resync & Literal Fields (2026-12-09)

**Decision:** Resync the keyboard to Hex `dev` `25604a4d`, and make login-style fields type exactly what was tapped, with one `KeyboardFieldPolicy` shared by typing and dictation cleanup. This was prompted by Jex (github.com/joelhooks/jex), Joel Hooks's MIT iOS fork of Hex. Details and the keep-list for future merges are in [UPSTREAM.md](../Packages/AfterwordKeyboardKit/UPSTREAM.md).

- **Cross-row taps (Hex #3664):** at `0bc0d8db`, the swipe-fitted `en.hxkg` key Gaussians also scored taps. A tap at the exact centre of the key one row off (`i`/`o` landing on `j`/`k`) went uncorrected: "thjs", "thjnk", "everythjnf", "versikn", "workjng" and "mornjng" stayed as typed. That was `17/23` before and is `23/23` after (`TypingRegressionTests.testCrossRowSlipsAtKeyCentresCorrect`). The typing-policy suites with the real `HexTypingLM-38M` are unchanged: `215/215` and `210/210`, and the contested set is `101/225` both before and after.
- **Literal fields:** a web login form that leaves autocorrection and capitals at Default used to get "teh jsmith" capitalized and corrected. `FullKeyboardEngine.needsLiteralText` now covers:
  - secure entry;
  - `.emailAddress` and `.URL` keyboards;
  - the username, email, URL, password, new-password, one-time-code, phone, card-number and card-security-code content types.

  It turns off auto-capitals, autocorrect, text replacement, suggestions, swipe typing, smart quotes and dashes, and the double-space period. Web search boxes also keep `"` and `-` straight now. Keyboard dictation cleanup asks the same policy (`blocksTextCleanup`). That keeps the previous search, URL and number-pad rules, and adds secure entry and the card content types.
- **Passwords chip in email fields (from Jex):** email fields, by content type or Safari's `type="email"` keyboard, now offer the strip's Passwords chip, which takes you to Apple's keyboard where iOS AutoFill lives. In login and email fields the chip also stays after something is typed or filled in, since those fields have no word suggestions now. It only offers: unlike Jex's opt-in "Switch for passwords", the keys never switch keyboards by themselves.
- **Typing model waits during trackpad drags:** every cursor move from the space-bar trackpad restarted `syncTypingLM`'s `40 ms` debounce, so a thumb resting mid-drag ran `HexTypingLM-38M` on the Neural Engine for a spot the cursor was about to leave. The model now waits while the trackpad or a two-thumb selection has the cursor, and reads the field once where the cursor stopped. In `TrackpadAndPasswordsTests`, a 5-pause drag went from `5` model runs to `0`, with `1` at the lift.
- **Not adopted:**
  - **Jex's Gboard context model:** Google's code and weights.
  - **Hex #3644 (streaming audio):** Afterword's keyboard already writes capture to disk as it records, and Cohere Nano and FluidAudio already read it in chunks, so there is nothing to save.
  - **Hex #3740's Typing insights editing:** Afterword has no such screen. Only the keyboard's `editedAt` reload came along.
  - **Jex's other extras:** key hints, SpaceCursor, "Switch for passwords", incognito, long-press delay, cursor speed and clipboard history.
- **Memory on the physical iPhone Duo (iOS 27.3, `scripts/duo-dictation-bench.py`, largest keyboard footprint against a `177 MB` limit):** unchanged. Runs vary by about `3 MB`.

  | Lane | Before (`0bc0d8db`) | After (`25604a4d` + literal fields) |
  |---|---:|---:|
  | `--lane automatic --require-typing-ready` | `58.4 MB` | `58.3 MB`, `58.6 MB` |
  | `--lane live-preview` (`Cohere Nano` + `HexTypingLM-38M` + Live Word Preview) | `62.4 MB`, `65.2 MB` | `62.3 MB`, `62.5 MB` |

  Every run above passed on `Cohere Nano`. On both builds, the first dictation after an install still goes to Apple Speech (`fallback="still loading"`, `63.1 MB` before and `63.9 MB` after) while Nano's Core ML compile runs. That run is a warm-up and isn't counted.

## 13. Fast Local Cleanup: Hex's `CleanupTaggerV3.1` as an Opt-In Tier (2026-12-09)

**Decision:** ship Hex's tagger as `DictationCleanupTier.localTagger`, "Fast Local", opt-in on Mac push-to-talk, in the iPhone app's warm session and, on 8 GB+ iPhones, inside the keyboard. `Rules Only` stays the default. Fast Local is for people who want fillers and simple self-corrections gone at about 100 ms instead of a cloud model's 460 ms or more. It can't fix misheard words; the BYOK tiers still do that.

- **Runtime (`AfterwordCore/Dictation/CleanupTagger`, not on watchOS):** Hex's MIT `CleanupV3` Swift runtime (`dev` `bcd2c508`), moved out of the bench, plus:
  - Hex #3701 (`67de7a60`), ported from Rust: a marginal-posterior gate on the BIO span CRF, a closed `CODE` grammar that keeps prose like "tuple variant" or "extra slash icon" as heard, and a capital for the first word kept after deleted leading words.
  - Three Afterword guards:
    1. A lone ordinal stays as spoken ("the third attempt"). `SpokenNumbers` already writes date ordinals before the tagger runs.
    2. No capital mid-sentence ("So Maybe we could" becomes "So maybe we could"). The tagger reads text the formatter already cased, so a capital it adds mid-sentence is never a sentence start.
    3. A self-correction stays as spoken when deleting it would contradict the model's own sentence start: a confident capital on a lowercase word right after a kept word that doesn't end a sentence. Real case `tts-19`: "Turn off the feature flag, wait, no, leave it on" no longer becomes "Turn off the feature Leave it on".
- **Model (`CleanupTaggerModel`):** the pinned `HexCleanupTagger-3-macos.zip` (30,444,561 bytes, SHA-256 `7fe0c6d2…1f603`), downloaded on demand. It is checked for size and SHA-256 before anything is unpacked, unpacked with Hex's safe archive reader, and compiled once. The `.complete` marker is written last. It lives in `Application Support/Afterword/Models/CleanupTagger` on the Mac and in the App Group's `models/cleanup-v3` on the iPhone, never in an app bundle. It loads on `.cpuOnly` (Hex: INT8 GeGLU is only 44% fixture-exact on the GPU or Neural Engine).
- **Never waits, never runs where text must stay literal:**
  - `CleanupTaggerStage` fails open to the formatter's text while the model loads, and its output still goes through `DictationCleanupGuard`.
  - On the Mac, the global tier runs only in `automaticAIAllowlist` apps (chat, mail, notes). A per-app choice is honored except in terminal or coding profiles and remote viewers. Select-to-Rewrite upgrades to Apple FM.
  - On the iPhone, the keyboard now sends `KeyboardFieldPolicy.blocksTextCleanup` with each warm-session job (`KeyboardCommand.blocksCleanup`, `KeyboardHandoffIntent.blocksCleanup`, both decoded tolerantly). No tier cleans, or sends to a cloud model, dictation from a login, URL, search, number or terminal field. Before this, the warm-session path cleaned those with every tier.
  - In the keyboard, Fast Local loads only on iPhones with at least 7 GB of physical memory, only with 96 MB free, never beside a Cohere Nano, Parakeet or typing-model load, and never again after two loads in a row ended the keyboard (`KeyboardModelLoadGuard` `keyboardCleanupTagger`). It loads while the user speaks and lets go on a memory warning. Diagnostics log `cleanupEngine=fast-local` and a `cleanup model:` load line.
- **Benchmarks (`scripts/cleanup-bench`, `--stage tagger-prod` = the shipping stage, M5 Max):**
  - 205 synthetic pairs: `167/205` (`81.5%`) against `136/205` for Rules Only, with `30/30` controls (the ordinal guard fixed `ct_17`). It has 32 wins and 1 regression: `git commit -m` loses "commit", a terminal case the routing never sends to Fast Local. Under the allowlist it scores `168/205` with 0 regressions. Latency is `3–4 ms` p50 and `7 ms` p95.
  - 540 real phone transcripts: Cohere Nano `5.05% → 5.18%` (`+0.13 pp`; it was `+0.25 pp` before the guards), Parakeet V2 `5.34% → 5.34%` (`0.00 pp`), Apple Speech `8.01% → 8.29%`. LibriSpeech, FLEURS and the noisy sets change by at most 2 words. Almost all of the rest is `dictation-tts`, whose references are verbatim, so correct cleanups count against it ("Tuesday, actually Wednesday" becomes "Wednesday").
- **Mac, signed Debug app (`--verify-cleanup`) on M5 Max & Mac Studio (`Mac17,14`):**
  - **M5 Max:** routing passes. Real GitHub install took `2.75 s`, load `245 ms` (`+36.0 MB` footprint), dictation `4 ms` end to end.
  - **Mac Studio (`Mac17,14`, 2026-12-10):** full `--verify-cleanup` passed end to end:
    - **Fast Local:** real GitHub download + SHA-256 + unpack `1,946 ms`, load `303 ms` (`304.6 → 343.5 MB`, `+38.9 MB`), inference `4–8 ms` (`"Send the report on Wednesday."`, misbounded `"Turn off the feature flag, wait, no, leave it on..."` guard held).
    - **Apple Foundation Models:** `Ready (On-Device)` — self-correction `1,506 ms` (`"Let's ship Afterword on Wednesday at three."`), Select-to-Rewrite `423 ms` (`applied`).
    - **Automatic + BYOK Cloud (`Gemini 3.5 Flash-Lite`) & legacy reconciliation:** live HTTPS cleanup applied in `731 ms` (`"um let's ship Afterword on Tuesday, actually make that Wednesday and double check their coming too"` → `"Let's ship Afterword on Wednesday and double check they're coming too."`); Terminal, T3 Code, Darko Viewer, and Chrome Remote Desktop stay `Rules Only`; legacy `claude-opus-5-5` reconciles to `gemini-3.5-flash-lite` when Google is configured.
- **Tests:** `CleanupTaggerTests` holds Hex's runtime suites, #3701's cases, the Afterword guards, the model store (size, checksum, HTTP and missing-file failures never marked complete) and the stage; all 3 opt-in real-model tests (`AFTERWORD_CLEANUP_TAGGER_ZIP` `16/16` + `TEST_RUNNER_HEX_TYPING_LM_ZIP` `54/54`, `0` skipped) re-verified on merged `main`. `Phase4CleanupTests` covers `fastLocalCleanupRouting`, `automaticBYOKCloudAllowlistAndModelReconciliation`, and `deadlineGateHideAbortAndOutcomes` (`DictationCleanupDeadlineGate.abortActiveForHide()` immediate wake), and `KeyboardBridgeTests` covers `blocksCleanup`.
- **Physical iPhone Duo (`iPhone19,4`), signed Release build, 2026-12-09/10 (`scripts/duo-dictation-bench.py`):**
  - **`--lane fast-local` (solo):** picking Fast Local in Settings downloaded the model from GitHub, checked it, compiled it (`CleanupTaggerV3.7fe0c6d2d0330ad0.mlmodelc`, 30.9 MB of weights) and marked it complete on device. In-keyboard load `203–344 ms`; self-correction clip (`"Tell Maya I will arrive Tuesday, actually Wednesday, and bring the blue folder."`) ran on Cohere Nano + typing model with Fast Local `cleanup=applied` in `8 ms` (`0.29 s` Stop→Field, `0.00%` WER); peak footprint `67.9 MB / 177 MB` (`109 MB` free, `+9.5 MB` over baseline). All gates held (`other_model_loading` while Nano compiled, then `loading`, then `applied`).
  - **All three in-keyboard cleanup modes head-to-head on physical iPhone Duo (2026-12-10, `Cohere Nano` + `HexTypingLM-38M` resident, `177.0 MB` extension limit, `0` Jetsam, `0` background transitions):**

    | Duo Lane | Cleanup Time | Stop → Field | Peak Footprint / 177 MB | `"Tuesday, actually Wednesday"` Output |
    |---|---:|---:|---:|---|
    | `--lane fast-local-live-preview` (Fast Local + Live Word Preview concurrently, `5` preview events, load `239 ms`) | **`21 ms`** | **`0.36 s`** | **`65.6 MB`** (`111.5 MB` free) | `"Tell Maya I will arrive Wednesday, and bring the blue folder."` (**exact, `0.00%` WER**) |
    | `--lane cloud-gemini` (live BYOK `Gemini 3.5 Flash-Lite` via shared Keychain `KBUDR4AV98.com.kmedved.afterword`) | **`412 ms`** warm (`559 ms` cold TLS) | **`0.71 s`** (`0.84 s` cold) | **`69.3 MB`** (`107.7 MB` free) | `"Tell Maya I will arrive Wednesday and bring the blue folder."` (**exact, `0.00%` WER**) |
    | `--lane apple-fm` (live on-device `Apple Foundation Models` XPC, host app `Ready (On-Device)`) | `960 ms` warm (`814 ms` cold) | `1.26 s` (`1.16 s` cold) | **`69.2 MB`** (`107.9 MB` free) | `"Tell Maya I will arrive Tuesday and bring the blue folder."` (`cleanup=applied`, but 3B model kept wrong day) |

  - **Decision:** Keep `Rules Only` default, keep `Fast Local` enabled in the keyboard on 8 GB+ iPhones (even concurrently with Live Word Preview at `65.6 MB / 177 MB`), and recommend `Gemini 3.5 Flash-Lite` for opt-in BYOK cloud cleanup (verified end-to-end across shared Keychain inside `Afterword-Keyboard.appex` at `412 ms` warm, less than half the latency of on-device Apple FM and far higher self-correction reliability). Apple Foundation Models XPC is proven functional and memory-safe (`69.2 MB / 177 MB`, zero in-process weights) directly inside the keyboard extension, though its 3B model remains less reliable than Fast Local or Gemini on self-corrections.
- **Keyboard crash found and fixed along the way:** in one run the keyboard aborted mid-recording (`Afterword-Keyboard-2026-12-09-233652.ips`). A `getUserMedia` request in the capture web view reached WebKit's own permission alert (`WebKit::alertForPermission` → `UIAlertController` → `_UIApplicationAssertForExtensionType`), which UIKit refuses in an app extension. WebKit shows that alert when the web view has no UI delegate deciding the request. In that run Fast Local had loaded at the dictation's start; the trigger isn't proven.
  - `KeyboardWebCapture` now gives its web view a stateless, never-released permission delegate. It grants only the keyboard's page and denies everything after teardown, so a stray request is denied instead of crashing.
  - Fast Local now loads only after a dictation has been transcribed, never while the microphone opens. The cost is that the first dictation in a fresh keyboard process isn't cleaned.
  - The passing run above used both changes.

## 14. Mac ASR Shootout: Afterword Metal 4 Cohere vs Upstream `cohere-metal`, `nanoattention`, and TheWhisper (2026-12-09)

**Decision:** Keep Afterword's own Metal 4 Cohere engine and take three upstream `cohere-metal` correctness fixes. Upstream's Nano speed lead (10–16% on 2–15 s clips in FP16 encoder, 16–29% in INT8 `q8q4`) comes from its `.apple10Wide` Nano encoder tiling and native Metal 4 INT8 `gemm_q8` encoder (both Afterword and upstream already use a 4-bit decoder by default). That clears the pre-set Nano speed bar, but isn't ported here because Nano isn't a Mac dictation default and the gain is 1.5–3.5 ms per clip. On 2B (the Studio's default), Afterword is 9–12% faster on 8–30 s clips and within 1.4 ms at 2 s. Don't adopt `nanoattention`. Don't add TheWhisper for push-to-talk (367 ms plain / 1.1 s prompted); hosted Core ML evaluation for batch Whisper is tracked separately below.

**The three fixes:**
- **Residual tile:** the residual multiplies for clips under about 6.4 s no longer use the 16x32/4 tile, which can add part of the result twice (upstream `0acad39`/`bcd0895`).
- **Weights lifetime:** the weights mapping now stays alive as long as the Metal buffer that uses it (upstream `d9926b8`).
- **`CohereLoopGuard`:** adapted from upstream `6cd458c`. It skips silent windows (peak below -60 dBFS). A window that hits the token cap or repeats a phrase is split at its quietest point and both halves are transcribed again.

**Method (fully automated; `scripts/asr-shootout/run.sh`, scored by `scripts/asr-shootout/score.py` with the keyboard bench's normalizer):**
- **Hardware:**
  - **Accuracy, coding terms, and determinism:** the M5 Max hub (`Mac17,7`, macOS 27.3). Other agents' simulators and screen capture kept its GPU 45–60% busy, which changes timing but not transcripts.
  - **Latency:** the Mac Studio (`Mac17,14`, M5 Max, macOS 27.3), idle. The Debug builds were signed with the two-Mac development profile. The installed `/Applications/Afterword.app` was left untouched; the bench read an APFS clone of its Cohere models (`--cohere-models-root`).
- **Clips:**
  - accuracy: the keyboard bench's 545 fixed-reference clips (66 min, §10);
  - coding terms: the 40-prompt G2 corpus, with every engine's raw text sent through Afterword's own dictionary pipeline via `--verify-dictation-g2 --g2-raw-jsonl`;
  - latency: 2/8/15/30 s clips, warm, timed by wall clock around each transcription, with one protocol for every engine (below).
- **Contenders:**
  - **Afterword:** `--verify-asr-bench`, before (A) and after (A′) the fixes.
  - **Upstream `cohere-metal`:** `03ee5b8`, its own export and `eval`, with the default INT4 decoder.
  - **`nanoattention`:** `v0.3.80` prebuilt `nano`, which ran its Metal 4 `metal4+mpp` path on M5, with its Q8 checkpoints.
  - **TheWhisper large-v3-turbo:** HF snapshot `2b945f9`, CC BY 4.0, converted with `whisperkittools` `84f77a8`. Run in WhisperKit 1.1.1 on the Neural Engine, plain and with the G2 dictionary as a prompt.
  - **Control:** Afterword's stock WhisperKit `large-v3-v20240930_turbo`.

| WER % (lower is better) | LS clean | LS other | FLEURS | Babble 10 | Babble 5 | Pink 10 | Dictation TTS (terms /108) | Long | Text on silence | **All** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Afterword Nano, before / **fixed** | 2.25 | 3.78 | 5.01 | 2.97 | 6.29 | 2.26 | 3.94 (94) | 1.18 | 1/3 → **0/3** | **3.69** |
| `cohere-metal` Nano default (INT4 decoder) / 8-bit / 200 MB | 2.25 | 3.72–3.78 | 5.01–5.10 | 2.97 | 6.18–6.89 | 2.26–2.61 | 3.11–3.94 (92–94) | 0.59 | 0/3 | 3.64–3.67 |
| `nanoattention` Nano Q8 | 2.25 | 3.78 | 5.01 | 2.97 | 6.18 | 2.26 | 4.35 (94) | 0.59 | 1/3 | 3.72 |
| Afterword 2B, before / fixed; `cohere-metal` 2.15B | 1.91 | 3.08 | 4.23 | 2.49 | 4.04 | 2.26 | 3.18 (99) | 0.59 | 0/3 | **2.99** |
| `nanoattention` 2B Q8 | 2.00 | 3.02 | 4.23 | 2.49 | 3.92 | 2.26 | 3.18 (99) | 0.59 | 0/3 | **2.99** |
| TheWhisper turbo | 2.54 | 4.24 | 4.19 | 4.04 | 7.01 | 3.33 | **2.56** (94) | 0.88 | 0/3 | 3.68 |
| Stock Whisper turbo | 2.93 | 5.93 | 5.01 | 3.80 | 8.67 | 3.09 | 3.38 (99) | 8.24 | 1/3 | 4.67 |

| G2 coding corpus (58 exact terms, 8 prose controls) | Raw terms | After Afterword's dictionary pipeline | WER after pipeline | Prose regressions | Per-clip ASR p50 |
|---|---:|---:|---:|---:|---:|
| Cohere 2B (Afterword, `cohere-metal`, `nanoattention` identical) | 23 | 39 | **5.07%** | 0 | 32 ms |
| Cohere Nano | 20 | 38 | 6.08% | 0 | 13 ms |
| TheWhisper, plain | 31 | 42 | 7.09% | 0 | 380 ms |
| TheWhisper, dictionary as prompt | 35 | **43** | 5.74% | 0 | **1,099 ms** |
| Stock Whisper turbo, plain / prompted | 22 / 28 | 34 / 39 | 9.12% / 8.45% | 0 | ~380 ms / ~1.1 s |

The per-clip p50 is on the busy hub, so it only shows the order of magnitude. The stock-turbo rows are a rerun: in the first pass the process ended early, after 33 and 6 clips, and the rerun finished all 40 cleanly. The Afterword Cohere rows were rerun after a fix: the G2 verifier warmed Cohere with 1 s of silence, which the new silence gate skips, so its first clip ran cold. It now warms up on the first clip; terms and WER came out identical.

**Warm latency (Mac Studio, idle):** every engine got the same protocol.
- **Warm-up:** one process per engine run. It loads, runs its harness's own untimed warm-up, then runs the 30 s clip 11 times, untimed.
- **Timed runs:** the 2/8/15/30 s clips, each 11 times back to back. The first run of each is dropped and the median of the other 10 kept.
- **Rounds:** three, with the engine order rotated each round. Each cell is the median of the three rounds. In every Cohere cell the rounds agree within 2.5 ms (ranges in `latency.md`).
- **No `--bench-wake`:** no other engine has a key-down wake.
- **`nanoattention`:** it runs one clip per process and times only its last run. Its value is its own time for run 11, after an 11-run warm-up process on the 30 s clip.
- **Load:** the GPU read 0–5% busy in the samples taken before each round. The first read of each set showed 96–97%, a stale counter.

An earlier version of this table mixed hub runs with different warm-ups and GPU loads, and it overstated Afterword's lead. This table replaces it.

| Warm latency, median ms | 2 s | 8 s | 15 s | 30 s |
|---|---:|---:|---:|---:|
| Afterword Nano, before / fixed | 10.1 / 10.2 | 14.7 / 14.4 | 21.6 / 21.2 | 38.9 / 39.3 |
| `cohere-metal` Nano, default (INT4 decoder) | 8.6 | 12.9 | 18.5 | 38.6 |
| `cohere-metal` Nano, INT8 decoder (`COHERE_METAL_INT4=none`) | 9.9 | 15.6 | 23.4 | 48.9 |
| `cohere-metal` Nano, 8-bit export (`q8q4`) | **7.2** | **11.6** | **17.7** | **37.3** |
| `cohere-metal` Nano, 200 MB compact | 8.7 | 13.0 | 19.4 | 39.7 |
| `nanoattention` Nano Q8 | 10.7 | 15.4 | 22.7 | 45.9 |
| Afterword 2B, before / fixed | 29.1 / 29.0 | **38.2 / 38.2** | **55.4 / 55.5** | **99.6 / 100.0** |
| `cohere-metal` 2.15B | **27.6** | 43.6 | 60.7 | 113.2 |
| `nanoattention` 2B Q8 | 31.8 | 46.4 | 67.5 | 133.8 |
| TheWhisper turbo (WhisperKit, Neural Engine) | 367 | 461 | 605 | 896 |

The INT8-decoder row (`COHERE_METAL_INT4=none`) comes from a second three-round pass of the fixed Afterword Nano against both upstream Nano decoders. Afterword's numbers repeated within 0.2 ms (10.0 / 14.4 / 21.0 / 39.2), and upstream's default repeated exactly.

**Findings:**
- **All Cohere ports transcribe the same.** Every Nano port lands at 3.64–3.72% and every 2B port at exactly 2.99%. The upstream 200 MB compact Nano keeps full-precision accuracy at a quarter of the size. Afterword's recording path splits long audio into windows of 20 s or less, which costs one word per long clip on Nano relative to upstream's 35 s windows (1.18 vs 0.59); 2B shows no difference.
- **The residual-tile fix is latent on M5 Max.**
  - 24 clips of 6 s or less, run 20 times each, gave identical text in both builds, and accuracy didn't change.
  - Upstream reports that the double add reproduces on an M4, not on M5 chips. The fix is for other Macs.
  - On the idle Studio, the fixed build's warm latency is within 0.4 ms of the baseline's on every clip.
- **Repeat loops:**
  - **In recordings:** 0 of 12 real Cohere recordings had a loop (61 Studio dictation rows inspected earlier were 60 repeats of one soak-test sentence, so not real-use evidence). The guard is insurance.
  - **On silence:** the guard's silence gate (`-60 dBFS`) removed Nano's made-up text on 1 of 3 silence clips while leaving quiet speech (`-50 dBFS` peak) untouched.
- **Speed:**
  - **Nano:** upstream's default (FP16 encoder, INT4 decoder) is 10–16% faster than Afterword on 2–15 s clips (8.6 vs 10.2 ms at 2 s) and equal at 30 s. Its 8-bit export (`q8q4`, INT8 encoder + INT4 decoder) is 16–29% faster (7.2 ms at 2 s).
    - Both Afterword (`CohereMetalEngine.swift:707–736`, `quantize_rows_q4`/`gemv_q4`) and upstream's default already run an INT4 decoder; `COHERE_METAL_INT4=none` runs upstream's INT8 decoder (9.9 vs 10.0 ms at 2 s, 48.9 vs 39.2 ms at 30 s, 3.70% WER). Upstream's Nano lead therefore comes from its `.apple10Wide` Nano encoder tiles plus the INT8 `gemm_q8` encoder in `q8q4`.
    - That clears the bar set before the run (at least 10% faster on short clips, accuracy within 0.1 points: 3.67 vs 3.69).
    - It isn't ported here. Nano isn't a Mac dictation default, the gain is 1.5–3.5 ms per clip, and push-to-talk's end-to-end p95 is 85–111 ms (G1). If Nano becomes a Mac default, port upstream's Nano encoder tiles / `gemm_q8` together with `keepWarm()`.
  - **2B, the Studio's default:** Afterword is 9–12% faster than upstream 2.15B on 8–30 s clips (Afterword has explicit large-M `1280/3840` 2B tiles; upstream falls through to `16x32/2`) and 1.4 ms (5%) slower at 2 s, below the 10% bar.
  - **`nanoattention`:** slower than both at every length (Nano 5–17%, 2B 10–34% behind Afterword), so it fails its 20% bar by a wide margin.
- **GPU clocks matter more than the engine on short Nano clips.**
  - On the hub, the same 2 s Nano clip took 33–35 ms after only a short warm-up and 10–15 ms after a 30 s warm-up. That's why the Studio protocol gives every engine the same 30 s warm-up.
  - In real use the single tiny key-down wake doesn't raise the clocks enough. 2B gains only about 5 ms (37 → 32) from warm clocks.
  - Upstream's fix is `keepWarm()`: a full pass on 1 s of silence every 200 ms while the key is held. It's worth porting only if Nano becomes a dictation default.
- **TheWhisper is a real fine-tune, but unsuited for push-to-talk.**
  - It gets 3.68% vs stock turbo's 4.67% overall (and 0.88% vs 8.24% on the 2 long clips, 340 words), while paired bootstrap confirms Cohere 2B beats TheWhisper overall (+0.69 pp, 95% CI +0.29 to +1.12).
  - On Dictation TTS, TheWhisper leads under the keyboard bench normalizer (2.56% vs Cohere 2B's 3.18%), but flips under the standard Whisper English normalizer (3.30% vs Cohere 2B's 2.72%).
  - On G2 (58 exact terms), prompted TheWhisper reaches 43 vs Cohere 2B's 39 after Afterword's pipeline (9 won / 5 lost, McNemar p ≈ 0.42 — not separated on 58 terms). The proper-names lift (15/18 vs 11/18 plain) came from Whisper prompting rather than the fine-tune: stock Whisper turbo with the same prompt reached 16/18.
  - It takes 367 ms plain on the idle Studio's 2 s clip (encoder alone is 269 ms ANE / 321 ms GPU because Whisper pads to a fixed 30 s window), 13× Cohere 2B's 29 ms, and about 1.1 s with the 109-token prompt (G2, hub). That fails Afterword's 300 ms push-to-talk gate.
  - It ties Nano overall (3.68 vs 3.69), so it doesn't clear the bar for a keyboard test on the iPhone Duo.
- **Not tested in the initial shootout:** quantized Cohere 2.15B (`q8/q4` / `mixed`) and upstream `--beam`, hosted `enconvo/thewhisper-large-v3-turbo-coreml`, TheStage's proprietary commercial-seat Apple SDK runtime, Alfonso's CUDA-only GGUF, non-English languages, and first-dictation latency after a long idle gap.

### Follow-Up Team Verification & Decisions (2026-12-10)

Following joint review across Opus, Fable, Astra, Carbon, and Neon, we ran four bounded follow-up tracks:

1. **Quantized Metal 4 Cohere 2.15B & Nano (`q8/q4`) — SHIPPED in Afterword (and `--beam` dropped):**
   - **Initial CLI probe (`cohere-metal`):** `up-2.15b-q8q4` (`2,050.0 MiB` + `40.56 MiB` alignment = `2,090.6 MiB`, `-49.2%`) scored `2.99%` WER (`0/545` clips different from `Ap-2b`, CI `[+0.000, +0.000]`), `0/3` silence, G2 `39/58`, `0.08 s` load, and `20.7 / 32.4 / 49.5 / 101.1 ms` on idle Mac Studio (vs `up-2.15b` FP16 `27.7 / 43.8 / 61.4 / 114.0 ms`).
   - **Shipped native Afterword Metal 4 Q8/Q4 port:**
     - **Pure-Swift conversion & zero-download migration (`CohereSafetensorsConverter.swift`):** on M3-or-newer GPUs, new downloads emit per-row symmetric INT8 encoder linears (`<name>.i8` + `f32` `<name>.i8.s`) and group-32 pre-packed 4-bit decoder linears + head (`<name>.q4` + `f16` `<name>.q4.s`), keeping `dec.embed`, subsampler, cross-KV, and all `40.56 MiB` 10 ms GPU alignment heads byte-identical in FP16/F32. Existing FP16 installs upgrade atomically in place (`upgradeInstalledDirectory`, SIMD `vImageConvert_Planar16FtoPlanarF` + 16-way `DispatchQueue.concurrentPerform`) in **`3.97 s`** for 2B (`4.0 GiB → 2.1 GiB`) and **`0.96 s`** for Nano (`871 MiB → 470 MiB`) on the Studio with zero network traffic (`1.16 s` for 2B on the M5 hub, `-O`, page cache warm).
     - **Metal 4 `gemm_q8` & zero-copy `q4` decoder (`CohereMetalKernels.metal`, `CohereMetalEngine.swift`):** added native `half × int8_t → float` `matmul2d` `gemm_q8` kernels, zero-copy `weights.buffer` binding for pre-packed `q4` decoder weights (no runtime GPU quantization or `packed` buffer; new code still loads FP16 folders, `0a2d1c2`'s unsuffixed layout, and the current `.i8`/`.q4` layout, but **older builds cannot read Q8/Q4 folders**: they now refuse them, see "Upgrade safety" below), typed `PipelineKey` caching, and `isQ8` 2B tiling (`16×32/2` for `M ≤ 200`, large-M 2B tiles for `M > 200`, keeping all residual shapes off `16×32/4` and `32×16/4`).
     - **Measured Afterword Q8/Q4 verification:**
       - **545 clips (M5 Hub):** **2B Q8/Q4** **`2.99%` WER** (identical on every subset to FP16 `2.99%`, `2/545` minor diffs, `0/3` silence, `191.9×` vs `117.4×` RTFx, `28.5 / 40.1 ms` vs `49.2 / 74.9 ms` `≤10 s` p50/p95); **Nano Q8/Q4** **`3.67%` WER** (vs FP16 `3.69%`, `0/3` silence, `471.9×` vs `335.7×` RTFx).
       - **Determinism & 10 ms alignment & G2:** `0/24` nondeterministic clips across 20 repeats on both 2B and Nano; `--verify-cohere` verified `1,700` tensors + 10 ms GPU alignment heads (`31.0×` RT incl. cold load); G2 2B Q8/Q4 exact match **`39/58` (`5.07%` WER, `0/8` prose, PASS)**.
       - **Idle Mac Studio (`Mac17,14`, `-O`, 3 rotated rounds, GPU `0–6%` busy, same binary FP16 vs Q8/Q4):**
         | Engine (idle Mac Studio, median ms) | Size (incl. align) | Cold Load | Peak RAM | 2 s | 8 s | 15 s | 30 s |
         |---|---:|---:|---:|---:|---:|---:|---:|
         | **Afterword 2B Q8/Q4** | **`2.1 GiB`** (`-49%`) | **`0.07–0.10 s`** | **`342 MB`** | **`21.1`** (`20.9–21.2`) | **`33.7`** (`33.6–34.1`) | **`51.1`** (`51.0–51.1`) | **`97.5`** (`97.5–97.5`) |
         | Afterword 2B FP16 (same rounds) | `4.0 GiB` | `1.31–1.91 s` | `424 MB` | `29.2` (`28.8–30.5`) | `38.1` (`38.0–39.2`) | `55.6` (`55.4–56.7`) | `100.0` (`99.5–101.7`) |
         | **Afterword Nano Q8/Q4** | **`470 MiB`** (`-46%`) | **`0.10 s`** | **`299 MB`** | **`8.3`** (`8.3–8.4`) | **`12.7`** (`12.7–13.1`) | **`18.9`** (`18.9–19.2`) | **`38.4`** (`38.4–39.2`) |
       - **Caveats on the numbers above:** the 545-clip, determinism, and G2 runs (10:27–10:28) predate the `0a2d1c2` commit, came from an unoptimized build (`load_s` 267 s), and measured only the in-place upgrade path; the Nano Q8/Q4 row had no FP16 Nano in the same rounds. The re-verification below replaces them.
     - **Upgrade safety (Opus review of `0a2d1c2`, fixed in the follow-up commit):**
       - **Older builds fail closed.** `0a2d1c2` kept quantized tensors under their FP16 names and `format_version` unchanged, so a pre-Q8 build loaded an upgraded folder and bound INT8/4-bit bytes as FP16. On the hub that build returned **empty transcripts with exit 0** on all 3 smoke clips, for both 2B and Nano, with no error. Quantized tensors are now `<name>.i8` / `<name>.q4`. Both the pre-Q8 build and the `0a2d1c2` build now stop with `Missing tensor 'dec.0.self.qkv.w'` (2B and Nano) instead of transcribing. New code still loads `0a2d1c2` folders (same text as `0a2d1c2` on every smoke clip) and re-keys only their `index.json` in place: `weights.bin` keeps its inode, the result is byte-identical to a fresh upgrade's index, and a 2B load including the re-key takes `0.08 s`.
       - **Nothing but an installed Release app modifies the shared models folder.** Verifiers (`--verify-asr-bench`, `--verify-cohere`, `--verify-dictation`, `--verify-dictation-g2`) upgrade only with `--quantize-cohere-metal`. DEBUG builds' app stores (which every verifier run also starts) never upgrade unless launched with `--cohere-background-upgrade`.
       - **M3 and newer only.** Q8/Q4 conversion, upgrade, and loading require Apple GPU family 9 (`gemm_q8` validated on M3/M4 upstream and M5 here). M1/M2 keep FP16, and a Q8/Q4 folder on them counts as not installed, so the next download converts FP16 over it.
       - **Non-blocking, locked upgrade.** The app loads what is installed, then upgrades on a utility queue under an in-process set plus a `flock` on `.<folder>.q8q4.lock` (shared by all three stores and every process). The new folder is `fsync`ed and swapped in with one `renamex_np(RENAME_SWAP)`, which fails rather than resurrect a folder deleted mid-upgrade. The upgrade aborts if `index.json`/`weights.bin` changed since it started. A runner whose files changed reloads on its next use and keeps the old runner if that fails. End to end on the hub: first 2B load on FP16 (`1.33 s`), background upgrade `1.16 s` (`4,112.6 → 2,101.1 MiB`), next clip reloaded on Q8/Q4 in `16 ms`; 24 clips × 3 repeats, `0` failures, `0` nondeterministic, no staging left behind.
       - **No mixed pairs, no leaks.** `CohereMetalWeights` opens the folder once and reads `index.json` and maps `weights.bin` through that descriptor (`openat`). It then checks every tensor against the mapped length, and every INT8/4-bit tensor's scales for dtype and shape, before binding anything. Upgrade staging is `.staging-<folder>-p<pid>-<UUID>`, swept once that process is gone. `0a2d1c2`'s PID-less `.<folder>.q8upgrade-<UUID>` leftovers are swept after an hour.
     - **Final-binary re-verification (hub `Mac17,7`, `-O`, one binary, isolated `--cohere-models-root` APFS clones; FP16 = installed models; upgraded = in-place FP16 → Q8/Q4; fresh = BF16 HF snapshot → Q8/Q4):**
       | Model | WER FP16 | WER upgraded | WER fresh | Transcripts ≠ FP16 (upgraded / fresh) | 95% CI Δ (fresh) | Silence | Determinism (24 × 20) | Word boundaries identical / ≤ 10 ms / ≤ 50 ms | Max shift |
       |---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
       | Cohere 2B | `2.987%` | `2.987%` | `2.987%` | `0 / 0` of 545 | `[0.000, 0.000]` | `0/3` | `0/24` (FP16, upgraded, fresh) | `99.1% / 99.6% / 99.7%` | `250 ms` (long clips `80 ms`) |
       | Cohere Nano | `3.687%` | `3.668%` | `3.668%` | `2 / 2` of 545 (both better) | `[-0.050, 0.000]` | `0/3` | `0/24` (FP16, upgraded, fresh) | `99.2% / 99.6% / 99.7%` | `290 ms` (long clips `110 ms`) |
       - Fresh and upgraded Q8/Q4 differ in only `24` of `2,033,188,864` quantized bytes for 2B (`4` of `391,643,136` for Nano), because BF16 → FP16 is exact for almost every weight. Every pass-through tensor in the fresh export is byte-identical to the installed FP16 model.
       - **Word timings** compare every word matched in order between the FP16 and Q8/Q4 runs (`--bench-timing`: 10 ms alignment heads on all 545 clips, including both long clips). The rare large shifts are short function words (`never`, `had`, `is`) whose start moves into an adjacent pause (2B: `61` of `20,298` boundaries over 50 ms, in `26` clips; Nano: `72` of `20,290`, in `25` clips; the two long clips keep `99.4%` (2B) and `97.6%` (Nano) of boundaries identical).
       - **Same-run Nano FP16 vs Q8/Q4 (Mac Studio, GPU `0–5%` busy before each round apart from the first sample, which still reads the previous run; same `-O` binary, `run.sh latency` protocol: 11 runs per clip, first dropped, 3 rotated rounds; median of round medians, range):**
         | Engine | 2 s | 8 s | 15 s | 30 s |
         |---|---:|---:|---:|---:|
         | Afterword Nano FP16 | `10.0` (`10.0–10.0`) | `14.2` (`14.2–14.5`) | `20.9` (`20.9–21.3`) | `39.2` (`39.0–39.7`) |
         | **Afterword Nano Q8/Q4** | **`8.3`** (`8.3–8.8`) | **`12.8`** (`12.8–13.3`) | **`19.1`** (`19.0–20.0`) | **`38.6`** (`38.5–40.8`) |
         Q8/Q4 is `17% / 10% / 9% / 2%` faster at 2 / 8 / 15 / 30 s. The same test on the hub is not reported: another agent's build plus screen sharing kept its GPU `30–44%` busy throughout, so ranges spanned up to `9.6–83.0 ms`. The 545-clip throughput figures above come from that busy hub too, so they are not a latency comparison.
   - **`--beam` fails its bar (dropped):** both `full-q8q4 --beam` (`140.0×` RTFx) and `full-fp16 --beam` (`101.7×` RTFx) moved 545-clip WER by only **`-0.078 pp`** (`2.99% → 2.91%`, `5` clips better / `1` worse; `q8q4` 95% CI `[-0.165, +0.000]`) and G2 by `+1/58` (`39 → 40`), missing the `≥ 0.15 pp` / `+3/58` bar.

2. **Hosted `TheWhisper Large v3 Turbo` Core ML (`enconvo/thewhisper-large-v3-turbo-coreml`, CC BY 4.0) — SHIPPED as opt-in Whisper preset:**
   - **License audit:** `TheStageAI/AppleSDK` is proprietary commercial-seat licensed (disqualified). `enconvo/thewhisper-large-v3-turbo-coreml` (6-bit AudioEncoder + 8-bit TextDecoder, **`665.3 MB`**, pinned to HF commit `5823379d8e53f2f33dfb9bf60fa4dc958ec132ae`) is **CC BY 4.0** (from `TheStageAI/thewhisper-large-v3-turbo` commit `54ee03e5`, CC BY 4.0, built on MIT `openai/whisper-large-v3-turbo`).
   - **Accuracy & speed (545 clips + G2 via WhisperKit 1.1.1 ANE):** **`3.77%` overall WER** (vs stock Whisper Turbo `4.67%`, paired bootstrap delta `-0.907 pp`, 95% CI `[-1.600, -0.309]`, `89` better / `60` worse; statistically tied with `~1.6 GB` FP16 `opus-tw-fp16` at `+0.088 pp`, CI `[-0.028, +0.216]`), **`0.88%` long WER** (vs stock `8.24%`), **`0/3` silence** (vs stock `1/3`), `19.3×` RTFx (`339 / 432 ms` p50/p95 vs FP16 `16.0×` / `411 ms`), warm load `1.42 s`, `352 MB` peak footprint, `0` nondeterministic clips; G2 **`41/58 (70.7%)`**, `0/8` prose false rewrites. Production `WhisperKitTranscriptionEngine` smoke test (`--verify-engines --variant thewhisper-large-v3-turbo`, `withoutTimestamps: false`, VAD, isolated offline `--models-dir`) passed with `2.69 s` cached offline reload + 28.8 s transcription, `2` segments (`span 80..28720ms`, `validRanges=true`, `monotonic=true`).
   - **Decision:** Added `thewhisper-large-v3-turbo` as an opt-in English-recommended preset in `WhisperModelCatalog` (pinned HF revision, root-layout `HubApiWrapper.snapshot` download and self-contained offline `tokenizerFolder` in `WhisperKitModelStore`, tied rank `4` in `TranscriptModelQuality` pending non-English FLEURS, CC BY 4.0 attribution in both byte-identical copies of `THIRD_PARTY_NOTICES.md`). Stock presets stay default and intact.

3. **Glossary-aware `DictationCleanupGuard` fix & G2 Cleanup + Personal Dictionary screen (`Ap-2b-g2rows.jsonl`):**
   - **Fix:** `DictationCleanupGuard.accepts(..., glossaryTerms:, isCommonWord:)` credits newly introduced personal-dictionary terms inside anchor-bounded LCS gaps, **granting zero credit if the gap overwrote an already-exact glossary term** (catching small-model wrong-name swaps like Apple FM turning `"Quabina Mensah"` into `"Oluwaseun Adeyemi"`), wired across Mac (`DictationPipeline`), iPhone warm session (`PhoneDictationSessionService`), and iPhone keyboard (`KeyboardLocalDictation`).
   - **Tightened after review:** the first version capped credit at `2 × glossary tokens in the gap` and spent it on any dropped words there, so `"Send it to a luwa soon adayami and cancel the meeting tomorrow."` → `"Send it to Oluwaseun Adeyemi."` passed at `5/7 = 71%` and lost `"cancel the meeting tomorrow"`. Now each inserted glossary token credits only the first run of 1–3 original gap words that sounds like it (`SoundAlikeSpelling.spokenSpanMatches`: same folded spelling, or same Metaphone consonant skeleton within `max(2, letters/3)` edits; `"a luwa soon"` → `Oluwaseun`, `"adayami"` → `Adeyemi`), and glossary tokens that are ordinary words (`isCommonWord`, filler, `commonSentenceOpeners`) earn nothing. The counterexample is now rejected (`4/7`). Replaying all `47` recorded G2 cleanup pairs from the screen below gives the same accept/reject decisions as before: `names_08` is still rescued, and both wrong-person swaps are still rejected.
   - **Screen (`Ap-2b-g2rows.jsonl`, 40 G2 clips, 26 dictionary terms, 200 project symbols — `Rules Only` remains default):**
     - **Coding (`com.t3tools.t3code` / `com.apple.Terminal`):** `Rules Only` `39/58` (`11/18` names, `5.07%` WER, `0/8` prose); `Fast Local` `39/58` (`0` applied — properly suppressed in coding apps); `Apple FM` `45/58` (pre-fix `43/58`, `16/18` names, `3.38%` WER, `480 / 544 ms` — tightened guard rejected FM's wrong-person swap on `names_03` while rescuing `names_08`, though FM still had `1/8` prose regression on `prose_01` `"camel case" → "camelCase"` and dropped `--delete` on `cli_07`); `Gemini 3.5 Flash-Lite` **`50/58`** (pre-fix `48/58`), **`18/18` proper names (100%!)**, `14/15` code, `10/16` CLI, **`0/8` prose**, **`1.69%` WER** (`527 / 764 ms` p50/p95 — guard fix rescued `names_08` `"Aluwasun Adayemi" → "Oluwaseun Adeyemi"`).
     - **Messages (`com.apple.MobileSMS`) / Notes (`com.apple.Notes`):** `Fast Local` runs in `2–3 ms` with `0/8` prose regressions (`+3` tokens on code/clock formatting, `15.54% → 14.19%` WER); `Apple FM` reaches `15–16/18` names (`guardRej 2→1` on Notes blocking the wrong-name swap, `1` prose paraphrase miss on Messages `prose_05`); `Gemini 3.5 Flash-Lite` reaches `16–17/18` names (vs `14–15/18` pre-fix, rescuing `names_08`), `0/8` prose regressions (`528–540 ms` p50).
     - **Still deferred:** 400-term synthetic corpus, non-English FLEURS multilingual check, 15-min idle-gap Studio latency, and opt-in local audio retention (needs explicit user privacy approval).

**Reproduce:**
```sh
OUT=/tmp/asr-shootout/results UPSTREAM=~/src/cohere-metal scripts/asr-shootout/run.sh accuracy|g2|determinism|latency [labels...]
python3 -I scripts/asr-shootout/score.py ~/Library/Caches/afterword-keyboard-bench/fixtures-v1/index.json LABEL=rows.jsonl ...
python3 -I scripts/asr-shootout/latency.py /tmp/asr-shootout/results    # run.sh latency prints this table itself
```

The paths for the Afterword binaries and their models, the upstream checkout (`UPSTREAM`, no default) and its models, the `nano` binary, and the converted WhisperKit folders are environment variables documented at the top of `run.sh`. To run the Debug app on a second Mac, embed a development profile that lists that Mac and re-sign with the build's `.xcent` (`codesign --force --sign <identity> -o runtime --entitlements <xcent> --generate-entitlement-der`).

---

### 15. Keyboard Typing Recovery, Opt-In Local Diagnostics, and Messy/Whispered Audio Evaluation (2026-12-10)

Following real-world iPhone keyboard reports (missed spaces between words, uncaught typos like `bepow`/`pelow` → `below`, and quasi-whispered dictation errors) and joint review across all five workflow peers, we landed three scoped upgrades and verified messy/whispered audio empirically:

1. **Keyboard layout, touch, and decoder recovery (isolated in `+Afterword` files on top of Hex `25604a4d`):**
   - **Hex PR `#3764` Duo unfolded geometry & iPadOS 27 clearance (`KeyboardLayout.swift`):** ported exact unfolded Duo metrics (`unfoldedTall`: `49.6 pt` keycap / `14.1 pt` rowGap / `9 pt` gap / `3.3 pt` bottom; `unfoldedWide`: `41.7 pt` keycap / `13.4 pt` rowGap / `4 pt` bottom) and `padKeepsShortcutBarClear = systemMajorVersion < 27`.
   - **Split Duo spacebar gap hit-frame (`KeyboardLayout+Split.swift`) & lift-time slide-to-space (`KeyboardKeyPlaneView.swift`):** populated `gapHitFrame` for both left and right split spacebars so taps in the row gap above Space resolve to Space, and checked `engine.rowTwoSlideToSpace` on `ended(id:sample:)` so fast `b/v/n`→Space taps with zero intermediate `touchesMoved` events commit Space instead of a letter.
   - **Guarded exact 2-word missed-space recovery (`TypingDecoder+Afterword.swift`):** Hex's default `splitReadings` required `lm1 + lm2 <= 16.67` nats, leaving ~52% of everyday adjacent pairs unsplit. Added an isolated English exact 2-word recovery (`lmSum <= 22.0` auto / `<= 24.5` strip, accounting for `2 × 0.92` stupid-backoff) with a curated compound/brand/dev allowlist (`backpressure`, `checksum`, `cronjob`, `lockfile`, `spinlock`, `subagent`, `webhook`, `worktree`, `lowkey`, `onedrive`, `robinhood`, etc. — also guarding `splitReadings` and `missedSpaceReading`), attested-bigram / common-word / `1.5`-nat margin rules, plus relaxed bottom-row `spaceCost` (`exact: k < 3 || (n - k - 1) < 3`).
     - **Measured impact (`AfterwordTypingFixesTests` + `SmartAutocorrectTests`):** natural adjacent-pair recall across the 3,401 eligible pairs from the 650-sentence Hex policy corpus jumped from **~48% auto / ~58% strip → `66.9%` auto (`2,275/3,401`) / `89.8%` strip (`3,055/3,401`)**, while maintaining **`215/215` `false-correction-traps-en`**, **`210/210` `missed-space-en`** (now explicitly asserted for both 160 positive joins and 50 compound negatives), and **`101/225` `contested-context-en`**.
   - **Short-word diagonal & `UITextChecker` typo recovery (`TypingDecoder+Afterword.swift`, `AutocorrectEngine+AfterwordFallbacks.swift`):** row-staggered diagonals (`p↔l`, `o↔k`, `i↔j`, `e↔s`) sit at `~8.88` nats dead-center against Hex's `maxTapCost = 9.0` / `beam = 48` cliff, dropping `bepow` → `below` whenever the tap drifts upper-right. Added (a) a bounded diagonal-neighbor retry (`beam: 96`, `maxTapCost: 10.5`, strictly physical neighbors `<= 1.28` key pitch, same-length `maxEdits: 0`, unchanged Gaussian costs) when an unknown 4–12 letter English word returns zero readings, and (b) a strictly same-length `UITextChecker` fallback (`pelow` → `below`, `wierd` → `weird`, `freind` → `friend`, `recieve` → `receive`) so prefix/suffix technical tokens (`cmake`, `mmap`, `workerd`, `bruh`, `ptal`) are never falsely deleted/inserted.
   - **Live `HexTypingLM-38M` runtime status (`TypingModelRuntimeTelemetry`):** metadata-only App Group telemetry lets Settings › Keyboard report `"Ready · Active in keyboard (31 MB)"` vs `"Ready · Open keyboard to load"`.

2. **Opt-in local diagnostic capture (deliberate local-only exception to "never log text"):**
   - **Privacy contract:** `KeyboardDiagnosticCapture` (iPhone App Group `Library/Application Support/Diagnostics/`) and `MacDictationDiagnosticCapture` (`~/Library/Application Support/Afterword/Diagnostics/`) are **OFF by default**, **auto-expire after 7 days**, exclude all files from iCloud/Time Machine backups (`isExcludedFromBackup = true`), never sync, never touch `AppLog` / `os.Logger` / CloudKit, and strictly block capture in secure, password, OTP, credit-card, address, email, URL, search, and `DictationPrivacyDenyList` fields/apps.
   - When opted in, captures rotating typing JSONL (touches, layout geometry, `word_decision` with taps/readings/neural diagnostics), dictation JSONL (selected vs actual engine, fallback reason, `<|clean|>`/`<|verbatim|>`, 20 ms `vDSP` peak/RMS/p90/noise-floor dBFS, raw/formatted/cleaned text, cleanup status, delivery), and an optional 30-file / 48 MB FIFO WAV ring, with one-tap Export/Reveal, Delete All, and `scripts/pull-diagnostics.sh` (into gitignored `.diagnostics/`).

3. **Cohere Nano `<|clean|>` prompt fix & messy / quiet / muffled / whispered audio benchmark (`scripts/bench-messy-audio.py`):**
   - **Bug fix (`CohereNanoRuntime.swift`, `KeyboardCohereNano.swift`, `KeyboardLocalDictation.swift`):** iPhone `CohereNanoRuntime` previously hardcoded token `221` (`<|verbatim|>`), causing whispered breaths and hesitations to transcribe literally (`"um"`, `"uh"`). Now uses `222` (`<|clean|>`) for all non-verbatim dictation styles and `221` only for `.verbatim`, matching Mac `CohereMetalEngine`.
   - **Controlled messy/whispered benchmark (24 `fixtures-v1` base clips × 7 degradations + 16 `noisy-babble-5db` + 12 `say -v Whisper` clips raw & `-18 dB` + 6 silence/room-tone clips, run through real `Afterword-Mac --verify-asr-bench`):**

     | Engine / Gain | Clean | `-18 dB` | `-30 dB` | `-40 dB` | Muffled | Pink `5 dB` | Pink `0 dB` | Babble `5 dB` | Whisper | Whisper `-18 dB` | Silence Halluc |
     | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
     | **Cohere 2B (raw)** | `1.42%` | **`1.14%`** | **`1.14%`** | **`1.14%`** | **`1.14%`** | `2.28%` | **`4.84%`** | **`4.30%`** | **`5.88%`** | **`8.50%`** | `0/6` |
     | Cohere 2B (`+12 dB` / `+24 dB` norm) | `1.42%` | `1.42%` | `1.14–1.42%` | `1.14%` | `1.14–1.42%` | `2.28%` | `4.84%` | `4.30%` | `6.54%` | `7.19%` | `0/6` |
     | **Cohere Nano (raw)** | `1.42%` | `1.42%` | `1.42%` | `1.42%` | `1.42%` | **`1.71%`** | `7.12%` | `7.74%` | `12.42%` | `17.65%` | `0/6` |
     | Cohere Nano (`+12 dB` / `+24 dB` norm) | `1.42%` | `1.42%` | `1.42%` | `1.42%` | `1.42%` | `1.71%` | `7.12%` | `7.74%` | `14.38%` | `18.30 / 16.99%` | `0/6` |
     | **Parakeet v3 (raw)** | `2.56%` | `2.56%` | `2.85%` | `5.13%` | `3.13%` | `4.27%` | `9.40%` | `8.60%` | `7.84%` | `16.34%` | `0/6` |
     | Parakeet v3 (`+24 dB` norm) | `2.56%` | `2.56%` | `2.28%` | `5.13%` | `3.13%` | `4.27%` | `9.40%` | `8.60%` | `9.15%` | `15.03%` | `0/6` |
     | TheWhisper (raw / `+24 dB` norm) | `1.71%` | `1.71%` | `1.71%` | `1.71%` | `1.71%` | `4.27 / 3.99%` | `8.26%` | `7.74 / 7.45%` | `12.42 / 15.03%` | `13.07 / 15.03%` | `0/6` |
     | Apple Speech (raw / `+24 dB` norm) | `3.13%` | `2.56 / 2.85%` | `2.28 / 2.56%` | `3.99%` | `2.85 / 2.28%` | `7.41%` | `15.38%` | `22.06%` | `32.68 / 32.03%` | `57.52 / 46.41%` | `0/6` |

   - **Decisions from data:**
     - **Do NOT ship software PCM gain normalization:** Cohere's per-bin `(mel - mean) / std` frontend is completely volume-invariant down to `-40 dB` (`1.14%` 2B / `1.42%` Nano flat across `0` to `-40 dB` and muffled audio), and active-RMS normalization + soft limiting slightly regressed raw Whisper across every neural engine (failing the `>= 10%` relative improvement bar). Keep WebKit `autoGainControl: false, noiseSuppression: false` and PCM untouched.
     - **Why whispering fails:** Volume is not the culprit — unvoiced whisper acoustics (no vocal-cord harmonics) + Apple Speech fallback (`32.7–57.5%` WER on whisper, `22.1%` on babble) cause the severe substitutions. Cohere 2B remains #1 across every single messy/whispered condition (`1.14%` quiet/muffled, `4.30–4.84%` noisy, `5.88–8.50%` whisper, `0/6` silence hallucinations); on iPhone, Cohere Nano (`<|clean|>`) beats Apple Speech by 2–4× on noisy/muffled/whispered speech, while Parakeet v3 is also strong on raw whisper (`7.84%`). Real user whisper clips can now be captured locally via Settings › Keyboard › Diagnostics or replayed directly with `scripts/bench-messy-audio.py`.

4. **Out-of-the-box defaults polish (2026-12-10):**
   - **Fast Local (`CleanupTaggerV3.1`) default cleanup tier:** both `MacDictationPreferences.cleanupTier` and `KeyboardPreferences.hostCleanupTier` / `PhoneDictationCleanup.tier` now default to `.localTagger` (chat/mail/notes only, zero network, `~3 ms` Mac / `~21 ms` 8 GB+ iPhone, seamless `.rulesOnly` fallback until downloaded or in code/terminal/literal fields), with automatic unmetered Wi-Fi download once per launch on both Mac (`ensureMacDefaultModels`) and iPhone (`ensureKeyboardModel`).
   - **Fresh Mac automatic `Cohere 2.0 (2B)` download (`AfterwordStore.ensureMacDefaultModels`):** when no local speech model is installed yet, automatic engine routing is active, at least 10 GB disk space is free, and the network is unmetered (never in demo mode or CLI verifiers), a fresh Mac automatically fetches `Cohere 2.0 (2B)` instead of staying on Apple Speech.
   - **iPhone Keyboard default style `.clean` & Live Preview ON on 8 GB+ iPhones:** `KeyboardPreferences.style` and `KeyboardDictationModel.style` now default to `.clean` (matching Mac so casual texts don't rewrite `"gonna" → "going to"`), and `KeyboardLivePreviewSetting.isEnabled` defaults ON on 8 GB+ iPhones (still gated by `KeyboardLivePreviewPolicy`: Apple Speech installed + `>= 96 MB` headroom).
   - **Mac catalog & mail profile parity:** unified `ParakeetModelCatalog.recommendedMacDefault` with Mac dictation on `fluid-speech-pro`, and added `Superhuman`, `Mimestream`, and `Spark` to `DictationAppProfiles.builtInDefaults` (`.mail`).


### 16. Personal-Build Training Capture, Phase 1 (CBT-01 / DEC-08, 2026-12-12)

The owner asked to keep their own keyboard dictations and typing for a couple of weeks, collect them centrally on a Mac Studio, and use them to tune cleanup and the keyboard. A three-model design panel (Fable 5.2, Astra 6.3, Gemini 4 Carbon) reached consensus over two rounds, and the owner approved it with a configurable window (**default 21 days**) and a configurable cap of approved text-only test cases (**default 500**). The format, controls and runbook are in [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md).

- **Can a keyboard keep audio?** Yes, with Full Access: the keyboard records its own dictation into the App Group already (`KeyboardPCMFile`); Phase 1 *moves* that WAV into `Training/<UTC day>/audio/` instead of deleting it. Apple's rules forbid a keyboard sending keystrokes off-device; the keyboard sends nothing. The Studio pulls the App Group over `devicectl` (development-signed installs only), so this exists only in personal builds.
- **Compile-time gating, not a switch:** `AFTERWORD_OWNER_BUILD` (from `Signing.xcconfig`) gates every call site, hook and screen; `Distribution.xcconfig` swaps in `AFTERWORD_DISTRIBUTION`, which also removes the stores and filters from `AfterwordCore`/`AfterwordKeyboardKit`, and the permission strings change with it. Distribution builds delete leftover `Training/`/`TrainingVault/` at launch; personal builds never wipe at launch (only expiry deletes).
- **One privacy check (`KeyboardCapturePolicy`)**, before anything is kept and again as a dictation goes in: secure, literal, cleanup-blocked (search, number pads, terminal-like) and every `TypingJournal.blockedContentTypes` field (credentials, contact handles, address, card) is refused, as are search/Go return keys, unknown traits, and a field or document that changed during the dictation. Retried recordings (field unknown) and held dictations are never kept. The Mac requires the same target at key-down and release, no secure input, and no app on `DictationPrivacyDenyList`.
- **Outcomes without keeping context:** `DictationOutcomeTracker` brackets the inserted text with up to 24 characters either side **held in memory only**, and reports `unchanged` / `edited` (just the dictation's span) / `undone` (chip or erased by the keys) / `redictated` / `unknown` at the next dictation, Return, another field, or hide. It is `unknown` until the field has been read with the dictation in it; the next dictation (kept or not) freezes it; a field whose traits change stops it as `unknown`. An app clearing the field (sending) keeps the last reading. Typing capture reuses Afterword's `TypingLogger` seam (no new hooks inside Hex's engine; strip picks are read around `acceptSuggestion` in `FullKeyboardView`'s strip handler): autocorrections, close calls, near misses, undos and suggestion picks, plus a 5% sample of ordinary words, each with only that word's taps; never `prev`, `deleted`/`inserted` context, or a keystroke stream. *(Superseded for typing by §21 / DEC-22: owner builds now keep every keystroke and the field's text, unfiltered.)*
- **Expiry is the backbone:** the clock starts at capture and covers every copy (phone, vault, derived files under the capture's day folder, reports). The phone sweeps on every app launch and keyboard open (500 MB cap, early reclaim of collected audio); the Mac sweeps hourly and before each pull; the pull refuses anything expired, tombstoned, older-generation, or before a Mac-side purge (`purgeBefore`), using a hash-only ledger so a stale phone copy can't resurrect a purge. The Studio is the only writer of the phone's `collected.json`.
- **Phase 0 fixes shipped alongside:** `scripts/pull-diagnostics.sh` read the wrong App Group (`group.com.afterword.app`; now derived from `Signing.xcconfig`); dictation diagnostics now use the same policy (address/card name/expiry were missing); the 7-day diagnostics expiry now deletes the files (it only turned capture off before), on both iPhone and Mac; typing diagnostics no longer run in `.webSearch` fields.
- **Not built (approved fallback):** an isolated private CloudKit `TrainingSpool` zone, only if the 5-day unattended `devicectl` spike fails.

### 17. Training Capture, Phase 2: Nightly Analysis and Refinement Loop (2026-12-12)

The owner asked to pull training data daily and use it ("This is high value to improve for me"). Phase 2 runs on the Mac Studio every night after the pull; the workflow is in [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md#nightly-analysis-phase-2).

- **`devicectl` stays Plan A**; the CloudKit `TrainingSpool` is still not built. A second LaunchAgent (`training-pull.py install-agent --nightly-at 03:30`) pulls, then analyses.
- **Engines run in the app, headless:** `Afterword-Mac --training-nightly` (personal builds only) exits from `AfterwordApp.init` before any scene, service, hotkey or sync starts, and reuses the app's own loaders: Cohere 2.0 (2B) on Metal 4 and the installed Parakeet, from installed models only (`quantizedUpgrade: .off`, never a download). The analysis itself is pure `AfterwordCore` (unit-tested with a fake transcriber). A separate command-line tool was rejected: it would duplicate the Metal and FluidAudio engine plumbing in a new target.
- **Attribution is by stage, with context:** each edit hunk (with up to two unchanged neighbours either side) is looked up in the raw, formatted and cleaned text and in each Studio transcript, so the stage that last had what the user wanted is the one blamed. Sound-alike misses of names and terms (via `SoundAlikeSpelling`'s keys and `/usr/share/dict/words`) are separated from ordinary misheard words; large rewrites are "reworded" and excluded. Dictations without an edit (every Mac dictation) are only ever "probably misheard", and are reported apart from the error rates and never feed proposals. That takes the Studio's engines *independent* of the one that made the text agreeing with each other and not with it, or, when only one is independent (a Mac dictation made by Cohere 2B), that one missing the text by a third or more.
- **Proposals are scored, never applied:** every proposal (dictionary replacement or term, filler rule, skip a cleanup engine, stop an autocorrection, engine comparison) reports fixes N / breaks M across your edits, your accepted dictations (must not change), the approved test cases, and the G2 bench's 40 references (moved to `scripts/dictation-g2-corpus.tsv`, which the bench now reads too).
- **Expiry covers derived data:** re-transcriptions and attributions are written beside their dictation under its store lock only while it is kept and inside its window; reports carry their sources and are deleted when the first expires or is forgotten; only per-day counts (`trends.jsonl`) outlive the window. Test cases leave it only through an explicit, text-only `promote`.
- **Distribution isolation, checked automatically:** `verify-all.sh` now also builds `AfterwordCore` with and without `AFTERWORD_DISTRIBUTION` and requires the Training Capture symbols in one and none in the other; `release-archive.sh`'s marker list adds the Phase 2 types and the `--training-nightly` flag.

### 18. Training Capture On by Default in Personal Builds (DEC-13, 2026-12-12)

The owner asked to drop the opt-in step: "just default these to on". This replaces §16's per-device one-time consent sheet. It applies only to personal (`AFTERWORD_OWNER_BUILD`) builds, which only the owner's own devices run.

- **Enrolled when never set:** `TrainingStore.enrollByDefault` enrols a device that has no `device.json` (enrolled, not paused, typing included, `consentedAt` = that moment). The default window (21 days) and test-case cap (500) are unchanged. It runs at iPhone app launch, when the keyboard opens before the app ever has, and at Mac app launch for the Mac's own push-to-talk capture. The headless `--training-nightly` run never enrols.
- **The owner's choice sticks:** a `device.json` that exists is never changed, whether enrolled, turned off or paused, and even if unreadable. Delete Everything and Forget keep enrollment, so turning capture off or pausing it survives them and every later launch. The Mac's vault-wide Delete Everything now deletes the Mac's own capture in place instead of removing its folder and restoring a snapshot; otherwise a deletion cut short could leave `device.json` missing and the next launch would re-enable capture. Per-dictation "leave this one out" (the keyboard's tray) and the privacy checks are unchanged.
- **Distribution builds are a full reset:** they still delete the whole `Training/` or `TrainingVault/` folder at launch, settings included. A personal build installed over one afterwards starts again from the default (on). Keeping an off switch outside those folders was rejected: a distribution build would then leave Training Capture state behind.
- **No consent sheet:** both Settings toggles now turn capture on and off directly; both footers and the personal build's microphone and speech permission prompts say it is on by default.
- **Unchanged:** distribution builds compile none of it and still wipe leftovers at launch (checked by `verify-all.sh` and `release-archive.sh`). The keyboard's Labs switches stay off by default.

### 19. Training Capture Hub: Macs Hand Off Over SSH (CBT-09 / DEC-15, 2026-12-13)

The owner asked to centralize Training Capture across the three devices they type and speak on (iPhone, Mac Studio, MacBook Air; "everything else is like used for back-end compute") and to fix the Mac Studio, whose push-to-talk captures never left it. A three-model design panel (Fable 5.2, Gemini 4 Carbon, Astra 6.3) plus read-only checks of each machine found: a working Tailscale mesh with non-interactive SSH between all three Macs; the Studio's vault folder named differently from its `device.json` id (also on M5 Hub); the Air with no Afterword build yet. The owner approved Option 1 and its defaults ("approve your recs"). The workflow is in [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md#macs-hand-off-to-the-hub-dec-15).

- **One hub, Macs push:** M5 Hub, which already runs the pull and nightly agents, is the only vault that keeps other devices' captures. Every other Mac snapshots its own store, tars it, and pipes it to `ssh <hub> handoff` on launch, wake, network change, a minute after each kept dictation, a few seconds after a deletion, and hourly. The hub files it with the same `pull` as a phone (tombstones and generations first, hash-only ledger, window, `purgeBefore`), so the iPhone's rules hold for Macs unchanged, and answers with the receipt, which the Mac saves; the Mac then deletes the audio the receipt lists. Tailscale makes it work away from home with no new service.
- **A key that can do four things:** each Mac has its own `ed25519` key installed on the hub with `restrict` and a forced command (`training-pull.py serve --device <id>`). It can hand off only its own device's store (the upload's `device.json` must match, and never the hub's own), read `status`, approve a test case, or delete everything on the hub. The upload is received outside the vault lock with size and time limits, read entry by entry, and refused whole on any path outside the store's own layout, any link or special file, or any traversal. The owner's normal SSH login is used once, by **Connect**, to install the key (`authorize-mac`).
- **Reports stay on the hub:** client Macs read the hub's reports, proposals and test cases live over that key (Settings › Hub Report…) and never save them; Approve runs on the hub. Only the hub's own Settings shows its vault.
- **Identity by device id:** the receipt names its collector (`collectorID`, `collectorName`); a Mac reclaims audio only on a receipt from another collector, with the same device id and generation. The Mac's own folder is renamed at launch to its `device.json` id (the name the hub files it under), fixing the Studio's and M5 Hub's mismatched folders.
- **Defaults the owner approved:** (1) hand off over Tailscale anywhere, not only at home; (2) **Delete This Mac's Dictations** wipes that Mac's captures and, at the next handoff, the hub's copy of them, while a separate **Delete Everything on the Hub** is fleet-wide (`purgeBefore` first, propagated to every device by its next receipt); (3) one **Keep For** on the hub caps every device (`min(hub, device)`, from capture, across every copy); (4) the hub's own push-to-talk captures stay on and stay in its vault. (5) The Air's push-to-talk will replace MacWhisper ("i'm going to move everything to Afterword"); registering it for a personal build is rollout, after this change.
- **Rejected:** (Option 2) the hub pulling each Mac over SSH — the smallest change, and it needs no Full Disk Access, but it misses a sleeping Air unless the Air also asks to be pulled, and the hub keeps a shell login on the owner's laptops; (Option 3) a private CloudKit training zone — it puts dictation audio in iCloud, where no device can enforce the window, and adds a third zone (DEC-11 already declined it; the `TrainingSpool` zone of §16 stays the iPhone's unbuilt fallback); a separate background agent starting the handoff (the app knows when a capture or deletion happened, and the Air then needs no repo or Python); copying reports to each Mac with the same expiry (a forgotten dictation's quote could linger on an offline Air).

### 20. Keyboard Translation: the 中 Key (CBT-11 / CBT-12 / CBT-14, DEC-17 / DEC-19 / DEC-20, 2026-12-13)

The owner asked for a low-friction way for a family member, who reads Mandarin and has little patience for tech friction, to write English in iMessage, SMS and WhatsApp and send Mandarin, from the everyday keyboard rather than a separate app or keyboard switch.

- **One key, two gestures (DEC-17):** a non-sticky 中 at the strip's end away from the Dictate key. A tap translates what's typed; a hold dictates English and it goes in as Mandarin; the Dictate key stays plain English (and dictating, then tapping 中, works too). Hex's sticky "Translate what I say" dictation mode was rejected: one forgotten switch sends Chinese into an English chat, and a badge is the only reminder.
- **Engine (DEC-19), from two bake-offs:** 30 casual texts, two runs each. CBT-12: Apple Translation and Apple Foundation Models were fastest on the Mac (305 / 543 ms p50) but literal, and changed meaning on idioms ("Break a leg" → 摔断腿; Foundation Models turned "count us in" into "hurry up and join us"). Claude Sonnet 5.5 read most like a native texter. CBT-14, one interleaved run with rotated order: Haiku 5.5 577 / 731 ms (p50 / p95), Sonnet 641 / 1,285, GPT-6 Luna 644 / 1,142, GPT-6.2 Sol 1,047 / 1,353, GPT-6.1 Terra 1,430 / 1,822. Sol matched Sonnet's tone with no slips in 120 replies; Haiku dropped "your" in one message every time; Luna added words and once stray characters; Terra was the most literal; Gemini 3.5 Flash-Lite turned "Lily" into 莉莉. So: Sonnet by default, Haiku, Sol, Flash-Lite and Terra selectable (Luna left out), then Apple Foundation Models on the iPhone when there's no key or connection or the cloud reply fails, marked "On-device"; with both out, the English stays and the strip says why.
- **Its own prompt and validator:** the message in `<message>` tags (Haiku's off-script English replies went from 1 in 60 to 0 in 90), script (简体 / 繁體) and tone (casual family / respectful) switchable, plus a small names and family-terms glossary. Replies are refused when they have no Chinese, run far longer than the message, or stopped at their token limit (cleanup accepts truncated replies; translation doesn't). Accepted ones get Chinese punctuation where Sonnet used ASCII (47 of 120) without touching times, numbers, names, links or emoji, slash alternatives joined as a list, and one final 。 trimmed when the English had no full stop (the OpenAI models added one to about 40% of texts).
- **Safe in place (DEC-20, Option B):** the tap reads the draft, translates, then deletes and inserts only if the field still shows exactly what was read (the cursor is moved to the draft's end and checked first). A translation that comes back after the field changed is offered with Insert, never typed over the edit. Multi-line drafts, drafts showing 280 characters or more, drafts the field refuses the Chinese in (the English goes back), and 中 in an empty field go to the compose bar, which says to select it and tap 中: a one-sentence selection translates exactly what's selected, whatever its length (394- and 654-character selections passed in the CBT-16 reviews). A selection of several sentences or lines goes to the compose bar instead: the fifth review found a host reporting a selected three-sentence message without its middle sentence, and typing over a selection deletes all of it, so the middle sentence was lost beyond Undo. The rule throughout: only text the keyboard has read is ever deleted. The hold inserts the English first, so a keyboard that hides mid-translation loses nothing.
- **Known limitation: hosts that show part of the draft.** A host reports only a window of the text around the cursor: about 300 characters in Messages and a native editor (iOS 27.2 simulator), and in the CBT-16 reviews sometimes only the last sentence of a three-sentence message or the second line of a two-line draft after a field switch. The keyboard can't see past that window, so in such a host a tap can translate only the part shown, for instance only "Save me a seat." of "Running late! Save me a seat." in Messages in the simulator. Undo restores it exactly, nothing is lost, and the cursor stays put; translating one sentence at a time (selecting each, or the compose bar) gets the whole message. The 280-character limit covers the window case. Three ways of detecting hidden text were built and dropped after simulator reviews in the real keyboard extension, because each misread ordinary whole messages ("Hi" opened the compose bar) in Messages and native fields:
  1. A cursor jump one character past the draft's start. Hosts ignore moves past the text, and the cursor came back displaced.
  2. Waiting for the field to report after the delete. Hosts didn't report the keyboard's own deletions in time.
  3. Confirmed in-range moves with a one-character edge step. Host updates arriving after a move changed the report even at the field's edge.

  Testing the tap on real messages on the owner's iPhone (`beaa37e`, before any detector) found it "pretty good".
- **Strip, not chrome:** after translating, Undo (the exact English back, typed or spoken), "On-device" when Foundation Models translated, and optionally Pinyin (`StringTransform.mandarinToLatin`) or an English read-back (a second call), both off by default since the reader reads Mandarin. A one-time tip, "hold 中 to speak English", shows beside Undo after the first tap.
- **Boundaries:** off by default; never in literal or ASCII-only fields (`KeyboardFieldPolicy.blocksTextCleanup`: logins, passwords, email, URLs, search, number pads, codes), checked again before anything is sent or replaced; only the message text (and the glossary entries it mentions) goes to the provider Settings names, with the owner's key from the shared Keychain; nothing is stored. A hold translates only the dictation it started: it lapses when the finger lifts without a dictation starting, and its Retry re-translates that dictation, never the whole field; any typing after the dictation turns its translation into an Insert offer. Ships in personal and Distribution builds; a translated hold dictation is skipped by Training Capture, which stays compiled out of Distribution.

### 21. Training Capture Keeps Everything Typed (CBT-15 / DEC-22, 2026-12-13)

Dogfooding showed the iPhone keyboard's autocorrect is weak ("thenautocror act"), and the CBT-15 diagnosis found Training Capture couldn't measure it: the nightly "stop correcting X to Y" score counted every autocorrection not undone as wanted while the commonest undo (erase and retype) was logged without its words; a hand fix to a third word, a retroactive repair's undo and the journal's retypes never reached capture; only a 5 % sample of ordinary words was kept; and nothing could replay the keyboard on real typing, which needs every touch, the key map and the 160 characters the typing model reads. A cold panel (Fable, Carbon, Astra) proposed fixing the labels now and bounded, letters-only, 7-day sessions behind a picker. The owner, the only one who reads this data, turned the privacy rule down outright: *"I'm the only one inspecting this. I have zero privacy concerns … we should adopt a maximalist 'no privacy' viewpoint here"*, *"get rid of this rule"*, and, of passwords typed into chats, *"whatever. privacy is fake."*

- **What's kept (owner builds only; Distribution still compiles none of it):** `keystrokes.jsonl`, stretches of every event the typing log sees (key map, every touch, every edit, strip contents, each word decision with the text before the cursor, the field's text at the start, on each change and as left, field traits), in every field the keys type in, unfiltered; and in `typing.jsonl`, every word's decision (with the word before, the model's context and the strip) and every correction, with `autocorrect_undo` for erase-and-retype (now with its words), Backspace and strip undos of retroactive repairs, `autocorrect_handfix`, `retyped`, `kept_typed`, and `autocorrect_kept` when an autocorrection is still in the field as it is sent, left or hidden. Both expire with everything else (Keep For, default 21 days), follow Delete Everything and the hub's purges, and are collected by the hub as `keystrokes` beside `typing`.
- **Scorer:** "stop correcting X to Y" now scores fixes = undos, breaks = confirmed keeps (`autocorrect_kept`) for records stamped with `build`; older records keep the old rule.
- **Rejected:** the panel's letters-only 60-second segments, 7-day session window, Off / Corrections Only / Everything picker, Forget Last 5 Minutes / Pause 1 Hour hold, and nightly hub distillation (all privacy bounds the owner declined); two-word episodes (break the old rule without enabling replay); prompted typing exercises (the owner's time). Typing capture's one switch stays Settings › Include Everything I Type (with Pause and Training Capture's own off switch).
- **Next:** a replay bench that types each stretch back through the keyboard on the simulator and scores a decoder change as fixes N / breaks M against what was left in the field, trusted while it reproduces at least 95 % of the recorded decisions.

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
