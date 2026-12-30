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

**Sync Now also reads the zones itself (CBT-203 / DEC-157, 2026-12-30):** `CKSyncEngine.fetchChanges` asks iCloud for nothing until a push has told it of changes, whatever its scope (measured on macOS 27), so a dropped push left Sync Now with nothing to do. A Sync Now button therefore reads each zone's changes since its last such look, with change tokens of its own, names and change tags only, and what isn't on the device goes through the same direct re-fetch and merge as a failed one. Everything else stays with the engine and its pushes.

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
- **Multi-Mac rule:** Only one designated Mac (the hub, today M5 Hub) enables **Auto-transcribe on this Mac**; laptops keep it off and act as library/capture clients.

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
  - `Afterword-Share` stays lightweight (zero ML dependencies; since §48 it links `AfterwordCore` and takes notes too) and copies shared media synchronously inside `loadFileRepresentation` into `group.com.kmedved.afterword/SharedInbox/` with atomic `.ready.json` manifests ingested by `Afterword-iPhone` on launch, foreground, or `afterword://import-shared`.
- **Single-model iOS memory discipline:** `TranscriptionCoordinator` unloads sibling CoreML models (`WhisperKit`, `Parakeet`, `Denoiser`, `Diarizer`) before each stage on iOS, responds to `didReceiveMemoryWarningNotification`, enables `com.apple.developer.kernel.increased-memory-limit`, sets WhisperKit `concurrentWorkerCount = 1` on iOS, and protects active & queued transcription jobs from LRU cache eviction.

---

## 7. Deferred to v2 / Out of Scope

- **Planned for v2 on 2026-12-01, since shipped** ([MAC_DICTATION.md](MAC_DICTATION.md), sections 10 to 13):
  - **Hex / Superwhisper / Aqua Voice–class system-wide dictation** (decisions locked 2026-12-01): Mac push-to-talk first; cleanup modes, per-app modes, and a CloudKit-synced personal dictionary; cleanup runs **on-device by default with opt-in, text-only cloud cleanup** (since DEC-77 a saved Google key turns on Gemini in Automatic); **iOS 26+ in-keyboard dictation** with a permanent warm-session fallback; **no Action Button dependency**.
  - **How iOS in-keyboard dictation actually works:** keyboard extensions still can't record through `AVAudioSession`, even with Full Access. Hex (`anomalyco/hex`, MIT) captures via `getUserMedia` in a hidden `WKWebView` (WebKit's media process records under the containing app's mic permission) and transcribes with Apple `SpeechAnalyzer` in the keyboard (~58 MB measured, limit ~60–90 MB). Not an Apple-documented API: fine for a personally signed app, but an iOS update could close it, so the warm-session handoff (containing app holds the mic; keyboard talks over the App Group) stays as the fallback.
  - Watch complications (note: `AudioRecordingIntent` requires ActivityKit / Live Activities, which are unavailable on watchOS).
- **Intentionally out of scope:**
  - Subtitle Studio / karaoke video burn-in editor (Afterword already exports `.srt` and `.vtt` caption files).
  - Generic user-configurable CLI recipes and HTTP transcription endpoints.

---

## 8. Candidate Engine: Cohere Transcribe 2 and 2.0 Nano (Evaluated 2026-12-07, Recommended via Direct 8-Bit Core ML)

**Status:** Superseded. Section 9's Metal 4 engine shipped instead, and the Core ML runner was removed on 2026-12-23 (section 28). What the evaluation said on 2026-12-07: recommended as a fourth in-process Mac engine (`cohere`) backed by **`FluidVoice-Labs`'s Apache 2.0 8-bit Core ML exports** (precomputed `CohereCrossKV` + native 10 ms `CohereTimingHeads`, zero FluidAudio dependency bump); not wired in yet (sequence after Mac dictation v2.1 Gate G1 and Phase 2 coding accuracy). Parakeet / Fluid Speech Pro stays the Mac Studio dictation default.

**What it is:** Cohere Transcribe 2 (2B) and 2.0 Nano (450M), Apache 2.0, released 2026-12-07. FastConformer encoder + GQA autoregressive decoder, 35 s window, 14 languages (en fr de it es pt el nl pl zh ja ko vi ar), automatic language detection, `verbatim` / `clean` transcript modes, native 10 ms alignment heads, no prompting or custom vocabulary, no diarization. Two Core ML distributions were evaluated head-to-head on M5 Max alongside `Fluid Speech Pro`, `Parakeet TDT v3`, and `Whisper Large v3 Turbo`:
- **FluidAudio (`main`, PR #1234, unreleased — Afterword pins `0.18.5`):** `FluidInference/cohere-transcribe-2.0-nano-coreml` (`q8/`, ~530 MB) and `FluidInference/cohere-transcribe-2.0-coreml` (`f16/` only, ~4.3 GB). Fixed 35 s window, 256-slot KV cache, recomputes cross-K/V every decode step, **no alignment heads / no timestamps**, no `Task.checkCancellation()` inside `CoherePipeline`.
- **FluidVoice-Labs (Apache 2.0, same publisher as `Fluid Speech Pro`, with `SHA256SUMS`):** `FluidVoice-Labs/cohere-transcribe-2.0-nano-coreml-8bit` (**508 MB**, ANE, 3 enumerated windows `5 s` / `15 s` / `35 s`) and `FluidVoice-Labs/cohere-transcribe-2.0-coreml-8bit` (**2.1 GB**, GPU, `35 s`). Both use 8-bit LUT quantization per 16 rows, precomputed `CohereCrossKV`, 352-slot KV cache, and FP32 CPU `CohereTimingHeads` (`ctc_logits` + 10 ms `boundary_logits`).

**Measured (M5 Max):** Cohere 2B led on LibriSpeech, noisy Watch audio and coding terms, and with its timing heads kept speaker turns exact; Nano came close at a quarter of the memory. Neither made up text on silence. Tables: [archive](archive/measurements-2026-12.md#8-cohere-transcribe-2-and-20-nano-core-ml-2026-12-07).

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
  - **Dual consumers:** Powers both **live Mac dictation HUD preview** (Phase 5) and **opt-in live transcription while recording on Mac** (parallel 16 kHz PCM tap alongside `AudioCaptureService`, leaving v1's crash-safe `.aac` archive untouched; Stop produces an immediate timestamped transcript, since DEC-129 only a temporary preview that the hub's transcript of the whole recording replaces: [section 42](#42-a-macs-live-transcript-is-a-temporary-preview-cbt-179--dec-129-2026-12-29)).
- **`Cohere Transcribe 2 (2B)`:** Top-accuracy opt-in batch engine on the always-on **M5 Max** compute hub (runs on GPU, 29–33× RT, ~2 min/hr, zero ANE contention).
- **`Cohere 2.0 Nano`:** Opt-in Mac recording engine (~110× RT) and explicit opt-in dictation choice (never silent fallback; Parakeet remains Mac Studio dictation default). Defer iPhone until physically tested.
- **Multi-engine transcript diff view:** Because Afterword already persists separate `tx-<uuid>-<engine>` records per engine, add an inline word-level diff toggle when a recording has transcripts from two or more engines (e.g., comparing `cohere` against `parakeet` or `whisperkit`).

*(Harness, real-world audio suite, and raw JSONL results were generated in `/tmp/afterword-cohere-eval`, outside the repo.)*

---

## 9. Native Metal 4 GPU Backend for Cohere Transcribe 2 (2B) & 2.0 Nano (Evaluated & Shipped 2026-12-08)

**Status:** Shipped on macOS 26+ Apple Silicon (`App/Shared/CohereMetal/CohereMetalKernels.metal` + `CohereMetalEngine.swift` + pure-Swift `CohereMetalModelConverter` in `AfterwordCore`). The Core ML fallback it shipped with is gone since 2026-12-23 (section 28).

**Why:** Adapting Bradley Farquharson's MIT-licensed `cohere-metal` Metal 4 (`mpp::tensor_ops`) Nano kernels for **both Nano (`D=768, HD=96`) and 2B (`D=1280, HD=160`, identical 1024-wide decoder)**, adding dynamic 14-language prompts, pure-Swift `model.safetensors` → `weights.bin` conversion (zero Python), and GPU CTC + 10 ms dilated-conv alignment heads eliminates Core ML overhead and ANE contention completely:

**Measured (M5 Max):** the same accuracy as Core ML, 29 ms against 229 ms on short clips for 2B and 10 ms against 60 ms for Nano, unaffected by a busy Neural Engine. Table: [archive](archive/measurements-2026-12.md#9-metal-4-cohere-backend-2026-12-08).

**Key design choices:**
- **Zero-Python conversion on download:** Downloads official `CohereLabs/cohere-transcribe-2.0[-nano]` (`Apache 2.0`), verifies SHA-256 via HuggingFace `x-linked-etag` when present, folds BatchNorm + bridge projections in pure Swift (`CohereMetalModelConverter`), writes 16 KiB page-aligned `weights.bin` (`isExcludedFromBackup = true`), and deletes the raw `model.safetensors`.
- **Native GPU alignment heads:** Lazy-allocated alignment buffers run only when `includeTiming == true` (batch recordings, diarization, 20 s holdback), keeping dictation footprint minimal while feeding Afterword's shared `CohereWordAligner` (Viterbi + 10 ms boundary refinement).
- **Zero-idle-power GPU clock wake:** Push-to-talk fires a single ~1–2 ms silent Metal dispatch asynchronously on hotkey **key-down** instead of a background heartbeat, avoiding idle battery draw while keeping release latency at full warm GPU clocks (`~13 ms` Nano / `~38 ms` 2B).
- **Both `Cohere 2.0 (2B)` and `Cohere 2.0 Nano` exposed in Mac Dictation:** Because Metal 4 2B beats Fluid Speech Pro on short-clip latency and stays ~39 ms under ANE load, `.cohere2B` joins `.cohereNano`, `.parakeet`, and `.appleSpeech` as an explicit user-selectable dictation engine (still no silent engine fallback; Parakeet + CTC `MacVocabularyBooster` remains selectable for custom project-symbol boosting).

---

## 10. In-Keyboard iPhone Dictation Engines (Measured on a Physical iPhone Duo, 2026-12-08)

**Decision:** Keyboard dictation transcribes **inside the keyboard extension** (no app switch, no warm session) with **Cohere Transcribe 2.0 Nano** on iPhones with 8 GB or more and **Parakeet TDT v2 (English)** elsewhere (`CohereNanoKeyboardPolicy.recommendedEngine`). Apple Speech takes a dictation while the model downloads or loads, or when the keyboard is short of memory, and the keyboard's diagnostics log records why. Nano takes dictations of any length (CBT-98): `CohereNanoRunner` streams the recording from its file one 35 s window at a time, so the keyboard holds at most one window's audio (`CohereNanoKeyboardPolicy.allowsTranscription` charges one window), where it used to send anything past 35 s to Apple Speech. Afterword downloads the chosen model on unmetered networks. Models live in the App Group (`Library/Application Support/models`) so the keyboard can load them; the keyboard only loads folders marked complete. Ported from upstream Hex (MIT), which ships both in its keyboard.

**Why it was wrong before:** Afterword's keyboard only ever used Apple Speech, and on iOS 27 it reported Apple's model as missing (`AssetInventory.status` → `supported`) because the keyboard process hadn't reserved the locale itself, so Automatic sent every dictation to the app. The keyboard now reserves the locale (installed in 0.03 s when the app already has the files).

**Measured on the phone (545 clips):** Nano 3.77% WER, Parakeet V2 4.05%, Apple Speech 6.40%; Nano answers in 81 ms (p50) and peaks at 79 MB of the keyboard's 177 MB. Method and tables: [archive](archive/measurements-2026-12.md#10-in-keyboard-engines-on-the-iphone-duo-2026-12-08).

**Notes:**
- Apple Speech wins only on clean read speech and long-form; it collapses in babble (19.1% at 5 dB) and misses names and terms (`Maya` → "Mighty and", `PostgreSQL` → "post-Ger SQL").
- Cohere Nano's reload in the same process read a *fall* in Neural Engine memory (the earlier load's memory hides the rise), which the ported check took as "not on the Neural Engine"; it now asks Core ML's compute plan when there's no rise (`CohereNanoKeyboardPolicy.loadVerdict`).
- Linking FluidAudio grows the keyboard binary from 8 MB to 27 MB; the keyboard's resting footprint stayed 25–36 MB.
- Not yet measured: the same engines on a 6 GB iPhone (131 MB limit), a real microphone path (speaker → mic), and a cleanup pass after recognition.
- **A recording is never lost to an engine that isn't ready.** Each dictation is saved as a `KeyboardPendingRecording` as it starts recording (the record in the App Group bridge, the WAV in the keyboard's own temporary folder), beside any others still waiting. When the chosen model is still loading and Apple Speech's model isn't installed, the dictation waits for the load (up to 60 s) instead of failing. A recording no engine could transcribe (short of memory, Apple Speech's model missing, a failure), or one iOS ended the keyboard during, is transcribed by the next keyboard, oldest first; with several, each waits until the text before it has been typed, pasted or dismissed. A dictation Afterword's warm session couldn't transcribe goes to the keyboard the same way (its WAV moves to the App Group's `KeyboardBridge/pending-audio`, kept out of backups). Until then it is Afterword's alone, from the moment it starts recording: WAV and record are in its Application Support (`WarmDictationRecovery`), and if the App Group won't take them, Afterword shows Try Again and offers it to the keyboard again each time it opens. Its text types itself into its own field only if fresh (60 s) and never reported as failed; otherwise it's offered as Paste dictation, so a dictation said again is never typed twice. A recording is tried at most 3 times and kept at most 24 h. Empty text from Nano or Parakeet means nothing was heard (none of the 542 speech clips came back empty from any engine), so it no longer triggers a second Apple Speech pass, which used to wait 12 s and switch dictation to the app when Apple's model was missing.
- **Load order and guards.** The speech model never loads while the typing model loads (it waits up to 20 s), and the typing model never starts while a speech model loads. Parakeet now has Cohere Nano's crash-loop guard (two loads in a row that ended the keyboard set the variant aside for a day; downloading it again clears that). Choosing another engine releases the one not chosen, and a settings change applies to a keyboard already on screen.
- **Diagnostics for automated checks** (`keyboard.log`, App Group `Library/Application Support/diagnostics`, never text). Each dictation logs one `dictation:` line of `key=value` fields, quoted where a value has a space:
  - `engine`: whose text it is (`cohere-nano`, a Parakeet variant, `apple-speech`, or `none`).
  - `result`: `text`, `empty` (nothing heard), or `kept` (no engine transcribed it; it's waiting for the next keyboard).
  - `selected`, `fallback` and `reason`: the chosen engine, why it didn't take the dictation, and why nothing did.
  - `waited`, `audio`, `peakDBFS`, `flush` (Stop until the microphone page hands over its last buffer), `total`.
  - `typing` and `typingReady`: the typing model's state.
  - `pending=retry` and `attempt`: on a retried recording.
  - `footprintMB`, `availableMB`, `limitMB`, `neuralMB`: memory.

  Each Dictate tap logs a `route:` line with the same typing and memory fields. Each dictation that ends with text logs `inserted: how=typed|held stopToField=…s`, timed inside the keyboard from Stop. The log also has `assets:` lines (the readiness check), `pending:` lines (a recording kept, retried, dismissed or discarded), `engine:` lines (load ordering), and the typing model's own `typing model:` lines.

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
  - Restart, long-clip and Live Word Preview passes on the Duo: [archive](archive/measurements-2026-12.md#11-duo-hardware-passes-and-cleanup-model-comparison-2026-12-09).
- **205-pair Mac cleanup comparison & 540-clip real Cohere Nano ASR evaluation (`scripts/dictation-cleanup-bench.sh`, M5 Max, 2026-12-09):** Evaluated `rulesOnly` vs. allowlist-based **`Automatic`** (chat/mail/notes apps only — remote viewers like Darko Viewer / Screen Sharing / Chrome Remote Desktop, terminals, coding tools, and unknown apps ALWAYS stay on `rulesOnly`) vs. all-apps **`FoundationModels`** (`temperature=0.1`, production `DictationCleanupSkipPolicy` + `DictationCleanupGuard` + post-LLM style enforcement, uncontaminated prompt with zero bench examples, plus 5 casual profanity controls):
  - The thirteen configurations' scores: [archive](archive/measurements-2026-12.md#11-duo-hardware-passes-and-cleanup-model-comparison-2026-12-09).
  - **Decision locked:** Keep **`Rules Only` as default** when no BYOK key is configured. For opt-in BYOK cloud cleanup across Mac and iPhone keyboard, **`Gemini 3.5 Flash-Lite` (`thinkingLevel=MINIMAL`: `462 ms` p50 / `611 ms` p95, `199/205`, `30/30` ctrl, `-0.35 pp` real WER, pennies/month)** and **`Claude Sonnet 5.5` (`between_tools`: `667 ms` p50, `197/205`, `-0.48 pp` real WER)** are the clear #1/#2 winners, with **`GPT-6.1 Terra` (`effort=none`: `199/205`, `30/30` ctrl, `-0.01 pp` net / strong FLEURS & LibriSpeech gains)** as the best OpenAI choice once the monthly OpenAI credit renews, **`Claude Haiku 5.5` (`thinking=disabled`: `616 ms`, `197/205`, `30/30` ctrl)** as the fast/cheap Anthropic alternative, and **`Gemini 4 Hydrogen` (`LOW`: `1,156 ms`, `25/25` homophones, only `15/540` hurt)** for maximum conservatism when latency isn't tight. Live physical iPhone Duo hardware verification of both in-keyboard BYOK `Gemini 3.5 Flash-Lite` and in-keyboard `FoundationModels` XPC is recorded in §13 below.
- **Hex's `CleanupTaggerV3.1` cleanup tagger, measured (M5 Max, 2026-12-09; adopted as the opt-in Fast Local tier, see §13).** Hex announced "Clean up what I say" as a small local tagger that removes fillers, stutters and self-corrections and formats times and emails, and that "can't hallucinate". The model is `jhu-clsp/ettin-encoder-32m` (Apache 2.0) fine-tuned by Hex, with a 15-state span CRF plus punctuation, case and number-formatting heads. It ships as a 30 MB INT8 Core ML download (`model-cleanup-tagger-3`, SHA-256 `7fe0c6d2…1f603`) that runs on the CPU only. In Hex for iPhone it runs only in the host app: the keyboard extension carries no cleanup weights, and in-keyboard English dictation gets no filler cleanup. We copied Hex's Swift runtime verbatim into a bench-only target (since moved into `AfterwordCore`; see `scripts/cleanup-bench/FAST_LOCAL.md`) and scored it with the same pipeline and guards as the LLM tiers:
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
  - On the Mac, the global tier runs only in `fastLocalAllowlist` apps (chat, mail, notes). A per-app choice is honored except in terminal or coding profiles and remote viewers. Select-to-Rewrite upgrades to Apple FM.
  - On the iPhone, the keyboard now sends `KeyboardFieldPolicy.blocksTextCleanup` with each warm-session job (`KeyboardCommand.blocksCleanup`, `KeyboardHandoffIntent.blocksCleanup`, both decoded tolerantly). No tier cleans, or sends to a cloud model, dictation from a login, URL, search, number or terminal field. Before this, the warm-session path cleaned those with every tier.
  - In the keyboard, Fast Local loads only on iPhones with at least 7 GB of physical memory, only with 96 MB free, never beside a Cohere Nano, Parakeet or typing-model load, and never again after two loads in a row ended the keyboard (`KeyboardModelLoadGuard` `keyboardCleanupTagger`). It loads while the user speaks and lets go on a memory warning. Diagnostics log `cleanupEngine=fast-local` and a `cleanup model:` load line.
- **Measured:** 167 of 205 pairs against 136 for Rules Only, 3 ms a dictation on the Mac and 21 ms in the keyboard, no harm to real transcripts beyond verbatim references. Tables and device passes: [archive](archive/measurements-2026-12.md#13-fast-local-2026-12-0910).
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

**Measured (545 clips, 40 coding prompts, idle Mac Studio):** method and tables in the [archive](archive/measurements-2026-12.md#14-mac-asr-shootout-2026-12-0910).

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
     - **Measured:** Q8/Q4 transcribes like FP16 (2B 2.987% WER in both; Nano 3.668% against 3.687%) at about half the size, and is 2 to 28% faster ([archive](archive/measurements-2026-12.md#14-mac-asr-shootout-2026-12-0910)).
     - **Upgrade safety (Opus review of `0a2d1c2`, fixed in the follow-up commit):**
       - **Older builds fail closed.** `0a2d1c2` kept quantized tensors under their FP16 names and `format_version` unchanged, so a pre-Q8 build loaded an upgraded folder and bound INT8/4-bit bytes as FP16. On the hub that build returned **empty transcripts with exit 0** on all 3 smoke clips, for both 2B and Nano, with no error. Quantized tensors are now `<name>.i8` / `<name>.q4`. Both the pre-Q8 build and the `0a2d1c2` build now stop with `Missing tensor 'dec.0.self.qkv.w'` (2B and Nano) instead of transcribing. New code still loads `0a2d1c2` folders (same text as `0a2d1c2` on every smoke clip) and re-keys only their `index.json` in place: `weights.bin` keeps its inode, the result is byte-identical to a fresh upgrade's index, and a 2B load including the re-key takes `0.08 s`.
       - **Nothing but an installed Release app modifies the shared models folder.** Verifiers (`--verify-asr-bench`, `--verify-dictation`, `--verify-dictation-g2`) upgrade only with `--quantize-cohere-metal`. DEBUG builds' app stores (which every verifier run also starts) never upgrade unless launched with `--cohere-background-upgrade`.
       - **M3 and newer only.** Q8/Q4 conversion, upgrade, and loading require Apple GPU family 9 (`gemm_q8` validated on M3/M4 upstream and M5 here). M1/M2 keep FP16, and a Q8/Q4 folder on them counts as not installed, so the next download converts FP16 over it.
       - **Non-blocking, locked upgrade.** The app loads what is installed, then upgrades on a utility queue under an in-process set plus a `flock` on `.<folder>.q8q4.lock` (shared by all three stores and every process). The new folder is `fsync`ed and swapped in with one `renamex_np(RENAME_SWAP)`, which fails rather than resurrect a folder deleted mid-upgrade. The upgrade aborts if `index.json`/`weights.bin` changed since it started. A runner whose files changed reloads on its next use and keeps the old runner if that fails. End to end on the hub: first 2B load on FP16 (`1.33 s`), background upgrade `1.16 s` (`4,112.6 → 2,101.1 MiB`), next clip reloaded on Q8/Q4 in `16 ms`; 24 clips × 3 repeats, `0` failures, `0` nondeterministic, no staging left behind.
       - **No mixed pairs, no leaks.** `CohereMetalWeights` opens the folder once and reads `index.json` and maps `weights.bin` through that descriptor (`openat`). It then checks every tensor against the mapped length, and every INT8/4-bit tensor's scales for dtype and shape, before binding anything. Upgrade staging is `.staging-<folder>-p<pid>-<UUID>`, swept once that process is gone. `0a2d1c2`'s PID-less `.<folder>.q8upgrade-<UUID>` leftovers are swept after an hour.
   - **`--beam` fails its bar (dropped):** both `full-q8q4 --beam` (`140.0×` RTFx) and `full-fp16 --beam` (`101.7×` RTFx) moved 545-clip WER by only **`-0.078 pp`** (`2.99% → 2.91%`, `5` clips better / `1` worse; `q8q4` 95% CI `[-0.165, +0.000]`) and G2 by `+1/58` (`39 → 40`), missing the `≥ 0.15 pp` / `+3/58` bar.

2. **Hosted `TheWhisper Large v3 Turbo` Core ML (`enconvo/thewhisper-large-v3-turbo-coreml`, CC BY 4.0) — SHIPPED as opt-in Whisper preset:**
   - **License audit:** `TheStageAI/AppleSDK` is proprietary commercial-seat licensed (disqualified). `enconvo/thewhisper-large-v3-turbo-coreml` (6-bit AudioEncoder + 8-bit TextDecoder, **`665.3 MB`**, pinned to HF commit `5823379d8e53f2f33dfb9bf60fa4dc958ec132ae`) is **CC BY 4.0** (from `TheStageAI/thewhisper-large-v3-turbo` commit `54ee03e5`, CC BY 4.0, built on MIT `openai/whisper-large-v3-turbo`).
   - **Accuracy & speed (545 clips + G2 via WhisperKit 1.1.1 ANE):** **`3.77%` overall WER** (vs stock Whisper Turbo `4.67%`, paired bootstrap delta `-0.907 pp`, 95% CI `[-1.600, -0.309]`, `89` better / `60` worse; statistically tied with `~1.6 GB` FP16 `opus-tw-fp16` at `+0.088 pp`, CI `[-0.028, +0.216]`), **`0.88%` long WER** (vs stock `8.24%`), **`0/3` silence** (vs stock `1/3`), `19.3×` RTFx (`339 / 432 ms` p50/p95 vs FP16 `16.0×` / `411 ms`), warm load `1.42 s`, `352 MB` peak footprint, `0` nondeterministic clips; G2 **`41/58 (70.7%)`**, `0/8` prose false rewrites. Production `WhisperKitTranscriptionEngine` smoke test (`--verify-engines --variant thewhisper-large-v3-turbo`, `withoutTimestamps: false`, VAD, isolated offline `--models-dir`) passed with `2.69 s` cached offline reload + 28.8 s transcription, `2` segments (`span 80..28720ms`, `validRanges=true`, `monotonic=true`).
   - **Decision:** Added `thewhisper-large-v3-turbo` as an opt-in English-recommended preset in `WhisperModelCatalog` (pinned HF revision, root-layout `HubApiWrapper.snapshot` download and self-contained offline `tokenizerFolder` in `WhisperKitModelStore`, tied rank `4` in `TranscriptModelQuality` pending non-English FLEURS, CC BY 4.0 attribution in both byte-identical copies of `THIRD_PARTY_NOTICES.md`). Stock presets stay default and intact.

3. **Glossary-aware `DictationCleanupGuard` fix & G2 Cleanup + Personal Dictionary screen (`Ap-2b-g2rows.jsonl`):**
   - **Fix:** `DictationCleanupGuard.accepts(..., glossaryTerms:, isCommonWord:)` credits newly introduced personal-dictionary terms inside anchor-bounded LCS gaps, **granting zero credit if the gap overwrote an already-exact glossary term** (catching small-model wrong-name swaps like Apple FM turning `"Quabina Mensah"` into `"Oluwaseun Adeyemi"`), wired across Mac (`DictationPipeline`), iPhone warm session (`PhoneDictationSessionService`), and iPhone keyboard (`KeyboardLocalDictation`).
   - **Tightened after review:** the first version capped credit at `2 × glossary tokens in the gap` and spent it on any dropped words there, so `"Send it to a luwa soon adayami and cancel the meeting tomorrow."` → `"Send it to Oluwaseun Adeyemi."` passed at `5/7 = 71%` and lost `"cancel the meeting tomorrow"`. Now each inserted glossary token credits only the first run of 1–3 original gap words that sounds like it (`SoundAlikeSpelling.spokenSpanMatches`: same folded spelling, or same Metaphone consonant skeleton within `max(2, letters/3)` edits; `"a luwa soon"` → `Oluwaseun`, `"adayami"` → `Adeyemi`), and glossary tokens that are ordinary words (`isCommonWord`, filler, `commonSentenceOpeners`) earn nothing. The counterexample is now rejected (`4/7`). Replaying all `47` recorded G2 cleanup pairs from the screen below gives the same accept/reject decisions as before: `names_08` is still rescued, and both wrong-person swaps are still rejected.
   - **Screen** (40 coding prompts, `Rules Only` stays the default): [archive](archive/measurements-2026-12.md#14-mac-asr-shootout-2026-12-0910).
     - **Still deferred:** 400-term synthetic corpus, non-English FLEURS multilingual check, 15-min idle-gap Studio latency, and opt-in local audio retention (needs explicit user privacy approval).

**Reproduce:** the harness ran from commit `17038f5` (`scripts/asr-shootout`), and is gone since; `scripts/asr-bench` ([ASR_BENCH.md](ASR_BENCH.md)) replaced it.

---

## 15. Keyboard Typing Recovery, Opt-In Local Diagnostics, and Messy/Whispered Audio Evaluation (2026-12-10)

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

3. **Cohere Nano `<|clean|>` prompt fix & messy / quiet / muffled / whispered audio benchmark ([`scripts/bench-messy-audio.py` at `e34bfcc`](https://github.com/kmedved/Afterword/blob/e34bfcc/scripts/bench-messy-audio.py)):**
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
     - **Why whispering fails:** Volume is not the culprit — unvoiced whisper acoustics (no vocal-cord harmonics) + Apple Speech fallback (`32.7–57.5%` WER on whisper, `22.1%` on babble) cause the severe substitutions. Cohere 2B remains #1 across every single messy/whispered condition (`1.14%` quiet/muffled, `4.30–4.84%` noisy, `5.88–8.50%` whisper, `0/6` silence hallucinations); on iPhone, Cohere Nano (`<|clean|>`) beats Apple Speech by 2–4× on noisy/muffled/whispered speech, while Parakeet v3 is also strong on raw whisper (`7.84%`). This benchmark replayed those clips with [`scripts/bench-messy-audio.py` at `e34bfcc`](https://github.com/kmedved/Afterword/blob/e34bfcc/scripts/bench-messy-audio.py).

4. **Out-of-the-box defaults polish (2026-12-10):**
   - **Fast Local (`CleanupTaggerV3.1`) default cleanup tier:** both `MacDictationPreferences.cleanupTier` and `KeyboardPreferences.hostCleanupTier` / `PhoneDictationCleanup.tier` now default to `.localTagger` (chat/mail/notes only, zero network, `~3 ms` Mac / `~21 ms` 8 GB+ iPhone, seamless `.rulesOnly` fallback until downloaded or in code/terminal/literal fields), with automatic unmetered Wi-Fi download once per launch on both Mac (`ensureMacDefaultModels`) and iPhone (`ensureKeyboardModel`).
   - **Fresh Mac automatic `Cohere 2.0 (2B)` download (`AfterwordStore.ensureMacDefaultModels`):** when no local speech model is installed yet, automatic engine routing is active, at least 10 GB disk space is free, and the network is unmetered (never in demo mode or CLI verifiers), a fresh Mac automatically fetches `Cohere 2.0 (2B)` instead of staying on Apple Speech.
   - **iPhone Keyboard default style `.clean` & Live Preview ON on 8 GB+ iPhones:** `KeyboardPreferences.style` and `KeyboardDictationModel.style` now default to `.clean` (matching Mac so casual texts don't rewrite `"gonna" → "going to"`), and `KeyboardLivePreviewSetting.isEnabled` defaults ON on 8 GB+ iPhones (still gated by `KeyboardLivePreviewPolicy`: Apple Speech installed + `>= 88 MB` headroom, 96 MB before section 40).
   - **Mac catalog & mail profile parity:** unified `ParakeetModelCatalog.recommendedMacDefault` with Mac dictation on `fluid-speech-pro`, and added `Superhuman`, `Mimestream`, and `Spark` to `DictationAppProfiles.builtInDefaults` (`.mail`).


## 16. Personal-Build Training Capture, Phase 1 (CBT-01 / DEC-08, 2026-12-12)

The owner asked to keep their own keyboard dictations and typing for a couple of weeks, collect them centrally on a Mac Studio, and use them to tune cleanup and the keyboard. A three-model design panel (Fable 5.2, Astra 6.3, Gemini 4 Carbon) reached consensus over two rounds, and the owner approved it with a configurable window (**default 21 days**) and a configurable cap of approved text-only test cases (**default 500**). The format, controls and runbook are in [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md).

- **Can a keyboard keep audio?** Yes, with Full Access: the keyboard records its own dictation into the App Group already (`KeyboardPCMFile`); Phase 1 *moves* that WAV into `Training/<UTC day>/audio/` instead of deleting it. Apple's rules forbid a keyboard sending keystrokes off-device; the keyboard sends nothing. The Studio pulls the App Group over `devicectl` (development-signed installs only), so this exists only in personal builds.
- **Compile-time gating, not a switch:** `AFTERWORD_OWNER_BUILD` (from `Signing.xcconfig`) gates every call site, hook and screen; `Distribution.xcconfig` swaps in `AFTERWORD_DISTRIBUTION`, which also removes the stores and filters from `AfterwordCore`/`AfterwordKeyboardKit`, and the permission strings change with it. Distribution builds delete leftover `Training/`/`TrainingVault/` at launch; personal builds never wipe at launch (only expiry deletes).
- **One privacy check (`KeyboardCapturePolicy`)**, before anything is kept and again as a dictation goes in: secure, literal, cleanup-blocked (search, number pads, terminal-like) and every `TypingJournal.blockedContentTypes` field (credentials, contact handles, address, card) is refused, as are search/Go return keys, unknown traits, and a field or document that changed during the dictation. Retried recordings (field unknown) and held dictations are never kept. The Mac requires the same target at key-down and release, no secure input, and no app on `DictationPrivacyDenyList`.
- **Outcomes without keeping context:** `DictationOutcomeTracker` brackets the inserted text with up to 24 characters either side **held in memory only**, and reports `unchanged` / `edited` (just the dictation's span) / `undone` (chip or erased by the keys) / `redictated` / `unknown` at the next dictation, Return, another field, or hide. It is `unknown` until the field has been read with the dictation in it; the next dictation (kept or not) freezes it; a field whose traits change stops it as `unknown`. An app clearing the field (sending) keeps the last reading. Typing capture reuses Afterword's `TypingLogger` seam (no new hooks inside Hex's engine; strip picks are read around `acceptSuggestion` in `FullKeyboardView`'s strip handler): autocorrections, close calls, near misses, undos and suggestion picks, plus a 5% sample of ordinary words, each with only that word's taps; never `prev`, `deleted`/`inserted` context, or a keystroke stream. *(Superseded for typing by §21 / DEC-22: owner builds now keep every keystroke and the field's text, unfiltered.)*
- **Expiry is the backbone:** the clock starts at capture and covers every copy (phone, vault, derived files under the capture's day folder, reports). The phone sweeps on every app launch and keyboard open (500 MB cap, early reclaim of collected audio); the Mac sweeps hourly and before each pull; the pull refuses anything expired, tombstoned, older-generation, or before a Mac-side purge (`purgeBefore`), using a hash-only ledger so a stale phone copy can't resurrect a purge. The Studio is the only writer of the phone's `collected.json`.
- **Phase 0 fixes shipped alongside:** `scripts/pull-diagnostics.sh` read the wrong App Group (`group.com.afterword.app`; now derived from `Signing.xcconfig`); dictation diagnostics now use the same policy (address/card name/expiry were missing); the 7-day diagnostics expiry now deletes the files (it only turned capture off before), on both iPhone and Mac; typing diagnostics no longer run in `.webSearch` fields.
- **Not built (approved fallback):** an isolated private CloudKit `TrainingSpool` zone, only if the 5-day unattended `devicectl` spike fails. (Closed: the tailnet uploads of §24 took its place.)

## 17. Training Capture, Phase 2: Nightly Analysis and Refinement Loop (2026-12-12)

The owner asked to pull training data daily and use it ("This is high value to improve for me"). Phase 2 runs on the hub every night after the pull; the workflow is in [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md#nightly-analysis-phase-2).

- **`devicectl` stays Plan A**; the CloudKit `TrainingSpool` is still not built. A second LaunchAgent (`training-pull.py install-agent --nightly-at 03:30`) pulls, then analyses.
- **Engines run in the app, headless:** `Afterword-Mac --training-nightly` (personal builds only) exits from `AfterwordApp.init` before any scene, service, hotkey or sync starts, and reuses the app's own loaders: Cohere 2.0 (2B) on Metal 4 and the installed Parakeet, from installed models only (`quantizedUpgrade: .off`, never a download). The analysis itself is pure `AfterwordCore` (unit-tested with a fake transcriber). A separate command-line tool was rejected: it would duplicate the Metal and FluidAudio engine plumbing in a new target.
- **Attribution is by stage, with context:** each edit hunk (with up to two unchanged neighbours either side) is looked up in the raw, formatted and cleaned text and in each Studio transcript, so the stage that last had what the user wanted is the one blamed. Sound-alike misses of names and terms (via `SoundAlikeSpelling`'s keys and `/usr/share/dict/words`) are separated from ordinary misheard words; large rewrites are "reworded" and excluded. Dictations without an edit (every Mac dictation) are only ever "probably misheard", and are reported apart from the error rates and never feed proposals. That takes the Studio's engines *independent* of the one that made the text agreeing with each other and not with it, or, when only one is independent (a Mac dictation made by Cohere 2B), that one missing the text by a third or more.
- **Proposals are scored, never applied:** every proposal (dictionary replacement or term, filler rule, skip a cleanup engine, stop an autocorrection, engine comparison) reports fixes N / breaks M across your edits, your accepted dictations (must not change), the approved test cases, and the G2 bench's 40 references (moved to `scripts/dictation-g2-corpus.tsv`, which the bench now reads too).
- **Expiry covers derived data:** re-transcriptions and attributions are written beside their dictation under its store lock only while it is kept and inside its window; reports carry their sources and are deleted when the first expires or is forgotten; only per-day counts (`trends.jsonl`) outlive the window. Test cases leave it only through an explicit, text-only `promote`.
- **Distribution isolation, checked automatically:** `verify-all.sh` now also builds `AfterwordCore` with and without `AFTERWORD_DISTRIBUTION` and requires the Training Capture symbols in one and none in the other; `release-archive.sh`'s marker list adds the Phase 2 types and the `--training-nightly` flag.

## 18. Training Capture On by Default in Personal Builds (DEC-13, 2026-12-12)

The owner asked to drop the opt-in step: "just default these to on". This replaces §16's per-device one-time consent sheet. It applies only to personal (`AFTERWORD_OWNER_BUILD`) builds, which only the owner's own devices run.

- **Enrolled when never set:** `TrainingStore.enrollByDefault` enrols a device that has no `device.json` (enrolled, not paused, typing included, `consentedAt` = that moment). The default window (21 days) and test-case cap (500) are unchanged. It runs at iPhone app launch, when the keyboard opens before the app ever has, and at Mac app launch for the Mac's own push-to-talk capture. The headless `--training-nightly` run never enrols.
- **The owner's choice sticks:** a `device.json` that exists is never changed, whether enrolled, turned off or paused, and even if unreadable. Delete Everything and Forget keep enrollment, so turning capture off or pausing it survives them and every later launch. The Mac's vault-wide Delete Everything now deletes the Mac's own capture in place instead of removing its folder and restoring a snapshot; otherwise a deletion cut short could leave `device.json` missing and the next launch would re-enable capture. Per-dictation "leave this one out" (the keyboard's tray) and the privacy checks are unchanged.
- **Distribution builds are a full reset:** they still delete the whole `Training/` or `TrainingVault/` folder at launch, settings included. A personal build installed over one afterwards starts again from the default (on). Keeping an off switch outside those folders was rejected: a distribution build would then leave Training Capture state behind.
- **No consent sheet:** both Settings toggles now turn capture on and off directly; both footers and the personal build's microphone and speech permission prompts say it is on by default.
- **Unchanged:** distribution builds compile none of it and still wipe leftovers at launch (checked by `verify-all.sh` and `release-archive.sh`). The keyboard's Labs switches stay off by default.

## 19. Training Capture Hub: Macs Hand Off Over SSH (CBT-09 / DEC-15, 2026-12-13)

The owner asked to centralize Training Capture across the three devices they type and speak on (iPhone, Mac Studio, MacBook Air; "everything else is like used for back-end compute") and to fix the Mac Studio, whose push-to-talk captures never left it. A three-model design panel (Fable 5.2, Gemini 4 Carbon, Astra 6.3) plus read-only checks of each machine found: a working Tailscale mesh with non-interactive SSH between all three Macs; the Studio's vault folder named differently from its `device.json` id (also on M5 Hub); the Air with no Afterword build yet. The owner approved Option 1 and its defaults ("approve your recs"). The workflow is in [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md#macs-hand-off-to-the-hub-dec-15).

- **One hub, Macs push:** M5 Hub, which already runs the pull and nightly agents, is the only vault that keeps other devices' captures. Every other Mac snapshots its own store, tars it, and pipes it to `ssh <hub> handoff` on launch, wake, network change, a minute after each kept dictation, a few seconds after a deletion, and hourly. The hub files it with the same `pull` as a phone (tombstones and generations first, hash-only ledger, window, `purgeBefore`), so the iPhone's rules hold for Macs unchanged, and answers with the receipt, which the Mac saves; the Mac then deletes the audio the receipt lists. Tailscale makes it work away from home with no new service.
- **A key that can do four things:** each Mac has its own `ed25519` key installed on the hub with `restrict` and a forced command (`training-pull.py serve --device <id>`). It can hand off only its own device's store (the upload's `device.json` must match, and never the hub's own), read `status`, approve a test case, or delete everything on the hub. The upload is received outside the vault lock with size and time limits, read entry by entry, and refused whole on any path outside the store's own layout, any link or special file, or any traversal. The owner's normal SSH login is used once, by **Connect**, to install the key (`authorize-mac`).
- **Reports stay on the hub:** client Macs read the hub's reports, proposals and test cases live over that key (Settings › Hub Report…) and never save them; Approve runs on the hub. Only the hub's own Settings shows its vault.
- **Identity by device id:** the receipt names its collector (`collectorID`, `collectorName`); a Mac reclaims audio only on a receipt from another collector, with the same device id and generation. The Mac's own folder is renamed at launch to its `device.json` id (the name the hub files it under), fixing the Studio's and M5 Hub's mismatched folders.
- **Defaults the owner approved:** (1) hand off over Tailscale anywhere, not only at home; (2) **Delete This Mac's Dictations** wipes that Mac's captures and, at the next handoff, the hub's copy of them, while a separate **Delete Everything on the Hub** is fleet-wide (`purgeBefore` first, propagated to every device by its next receipt); (3) one **Keep For** on the hub caps every device (`min(hub, device)`, from capture, across every copy); (4) the hub's own push-to-talk captures stay on and stay in its vault. (5) The Air's push-to-talk will replace MacWhisper ("i'm going to move everything to Afterword"); registering it for a personal build is rollout, after this change.
- **Rejected:** (Option 2) the hub pulling each Mac over SSH — the smallest change, and it needs no Full Disk Access, but it misses a sleeping Air unless the Air also asks to be pulled, and the hub keeps a shell login on the owner's laptops; (Option 3) a private CloudKit training zone — it puts dictation audio in iCloud, where no device can enforce the window, and adds a third zone (DEC-11 already declined it; the `TrainingSpool` zone of §16 stays the iPhone's unbuilt fallback); a separate background agent starting the handoff (the app knows when a capture or deletion happened, and the Air then needs no repo or Python); copying reports to each Mac with the same expiry (a forgotten dictation's quote could linger on an offline Air).

## 20. Keyboard Translation: the 中 Key (CBT-11 / CBT-12 / CBT-14, DEC-17 / DEC-19 / DEC-20, 2026-12-13)

The owner asked for a low-friction way for a family member, who reads Mandarin and has little patience for tech friction, to write English in iMessage, SMS and WhatsApp and send Mandarin, from the everyday keyboard rather than a separate app or keyboard switch.

- **One key, two gestures (DEC-17):** a non-sticky 中 at the strip's end away from the Dictate key. A tap translates what's typed; a hold dictates English and it goes in as Mandarin; the Dictate key stays plain English (and dictating, then tapping 中, works too). Hex's sticky "Translate what I say" dictation mode was rejected: one forgotten switch sends Chinese into an English chat, and a badge is the only reminder.
- **Engine (DEC-19), from two bake-offs:** 30 casual texts, two runs each. CBT-12: Apple Translation and Apple Foundation Models were fastest on the Mac (305 / 543 ms p50) but literal, and changed meaning on idioms ("Break a leg" → 摔断腿; Foundation Models turned "count us in" into "hurry up and join us"). Claude Sonnet 5.5 read most like a native texter. CBT-14, one interleaved run with rotated order: Haiku 5.5 577 / 731 ms (p50 / p95), Sonnet 641 / 1,285, GPT-6 Luna 644 / 1,142, GPT-6.2 Sol 1,047 / 1,353, GPT-6.1 Terra 1,430 / 1,822. Sol matched Sonnet's tone with no slips in 120 replies; Haiku dropped "your" in one message every time; Luna added words and once stray characters; Terra was the most literal; Gemini 3.5 Flash-Lite turned "Lily" into 莉莉. So: Sonnet by default, Haiku, Sol, Flash-Lite and Terra selectable (Luna left out), then Apple Foundation Models on the iPhone when there's no key or connection or the cloud reply fails, marked "On-device"; with both out, the English stays and the strip says why.
- **Its own prompt and validator:** the message in `<message>` tags (Haiku's off-script English replies went from 1 in 60 to 0 in 90), script (简体 / 繁體) and tone (casual family / respectful) switchable, plus a small names and family-terms glossary. Replies are refused when they have no Chinese, run far longer than the message, or stopped at their token limit (cleanup accepts truncated replies; translation doesn't). Accepted ones get Chinese punctuation where Sonnet used ASCII (47 of 120) without touching times, numbers, names, links or emoji, slash alternatives joined as a list, and one final 。 trimmed when the English had no full stop (the OpenAI models added one to about 40% of texts).
- **Safe in place (DEC-20, Option B):** the tap reads the draft, translates, then deletes and inserts only if the field still shows exactly what was read (the cursor is moved to the draft's end and checked first). A translation that comes back after the field changed is offered with Insert, never typed over the edit. Multi-line drafts, drafts showing 280 characters or more, drafts the field refuses the Chinese in (the English goes back), and 中 in an empty field go to the compose bar, which says to close it, select one sentence at a time and tap 中, or type it there: a one-sentence selection translates exactly what's selected, whatever its length (394- and 654-character selections passed in the CBT-16 reviews). A selection of several sentences or lines goes to the compose bar instead: the fifth review found a host reporting a selected three-sentence message without its middle sentence, and typing over a selection deletes all of it, so the middle sentence was lost beyond Undo. The rule throughout: only text the keyboard has read is ever deleted. The hold inserts the English first, so a keyboard that hides mid-translation loses nothing.
- **Known limitation: hosts that show part of the draft.** A host reports only a window of the text around the cursor: about 300 characters in Messages and a native editor (iOS 27.2 simulator), and in the CBT-16 reviews sometimes only the last sentence of a three-sentence message or the second line of a two-line draft after a field switch. The keyboard can't see past that window, so in such a host a tap can translate only the part shown, for instance only "Save me a seat." of "Running late! Save me a seat." in Messages in the simulator. Undo restores it exactly, nothing is lost, and the cursor stays put; translating one sentence at a time (selecting each, or the compose bar) gets the whole message. The 280-character limit covers the window case. Three ways of detecting hidden text were built and dropped after simulator reviews in the real keyboard extension, because each misread ordinary whole messages ("Hi" opened the compose bar) in Messages and native fields:
  1. A cursor jump one character past the draft's start. Hosts ignore moves past the text, and the cursor came back displaced.
  2. Waiting for the field to report after the delete. Hosts didn't report the keyboard's own deletions in time.
  3. Confirmed in-range moves with a one-character edge step. Host updates arriving after a move changed the report even at the field's edge.

  Testing the tap on real messages on the owner's iPhone (`beaa37e`, before any detector) found it "pretty good".
- **Strip, not chrome:** after translating, Undo (the exact English back, typed or spoken), "On-device" when Foundation Models translated, and optionally Pinyin (`StringTransform.mandarinToLatin`) or an English read-back (a second call), both off by default since the reader reads Mandarin. A one-time tip, "hold 中 to speak English", shows beside Undo after the first tap.
- **Boundaries:** off by default; never in literal or ASCII-only fields (`KeyboardFieldPolicy.blocksTextCleanup`: logins, passwords, email, URLs, search, number pads, codes), checked again before anything is sent or replaced; only the message text (and the glossary entries it mentions) goes to the provider Settings names, with the owner's key from the shared Keychain; nothing is stored. A hold translates only the dictation it started: it lapses when the finger lifts without a dictation starting, and its Retry re-translates that dictation, never the whole field; any typing after the dictation turns its translation into an Insert offer. Ships in personal and Distribution builds; a translated hold dictation is skipped by Training Capture, which stays compiled out of Distribution.

## 21. Training Capture Keeps Everything Typed (CBT-15 / DEC-22, 2026-12-13)

Dogfooding showed the iPhone keyboard's autocorrect is weak ("thenautocror act"), and the CBT-15 diagnosis found Training Capture couldn't measure it: the nightly "stop correcting X to Y" score counted every autocorrection not undone as wanted while the commonest undo (erase and retype) was logged without its words; a hand fix to a third word, a retroactive repair's undo and the journal's retypes never reached capture; only a 5 % sample of ordinary words was kept; and nothing could replay the keyboard on real typing, which needs every touch, the key map and the 160 characters the typing model reads. A cold panel (Fable, Carbon, Astra) proposed fixing the labels now and bounded, letters-only, 7-day sessions behind a picker. The owner, the only one who reads this data, turned the privacy rule down outright: *"I'm the only one inspecting this. I have zero privacy concerns … we should adopt a maximalist 'no privacy' viewpoint here"*, *"get rid of this rule"*, and, of passwords typed into chats, *"whatever. privacy is fake."*

- **What's kept (owner builds only; Distribution still compiles none of it):** `keystrokes.jsonl`, stretches of every event the typing log sees (key map, every touch, every edit, strip contents, each word decision with the text before the cursor, the field's text at the start, on each change and as left, field traits), in every field the keys type in, unfiltered; and in `typing.jsonl`, every word's decision (with the word before, the model's context and the strip) and every correction, with `autocorrect_undo` for erase-and-retype (now with its words), Backspace and strip undos of retroactive repairs, `autocorrect_handfix`, `retyped`, `kept_typed`, and `autocorrect_kept` when an autocorrection is still in the field as it is sent, left or hidden. Both expire with everything else (Keep For, default 21 days), follow Delete Everything and the hub's purges, and are collected by the hub as `keystrokes` beside `typing`.
- **Scorer:** "stop correcting X to Y" now scores fixes = undos, breaks = confirmed keeps (`autocorrect_kept`) for records stamped with `build`; older records keep the old rule.
- **Rejected:** the panel's letters-only 60-second segments, 7-day session window, Off / Corrections Only / Everything picker, Forget Last 5 Minutes / Pause 1 Hour hold, and nightly hub distillation (all privacy bounds the owner declined); two-word episodes (break the old rule without enabling replay); prompted typing exercises (the owner's time). Typing capture's one switch stays Settings › Include Everything I Type (with Pause and Training Capture's own off switch).
- **Next:** a replay bench that types each stretch back through the keyboard on the simulator and scores a decoder change as fixes N / breaks M against what was left in the field, trusted while it reproduces at least 95 % of the recorded decisions.

## 22. Speech-Model Frontier: Measured Table, Tolerant Pareto Rule, Air Push-to-Talk (CBT-23 / CBT-24 / CBT-26, DEC-30 / DEC-31, 2026-12-14)

Thirteen downloadable presets plus Apple Speech cluttered Settings, and their summaries contradicted each other ("Recommended on Mac — highest speed and accuracy" on a Whisper model the shootout ranks fifth). Settings now show a **Speed vs accuracy** chart and list only the models nothing else beats on both, plus everything the user has, uses, or needs; "Show all N models" lists the rest. Nothing is removed: routing, sync, the CLI and `TranscriptModelQuality` never read the filtered list.

- **One run, one data source.** `scripts/asr-frontier/benchmarks.json` holds aggregate numbers and provenance only (no transcripts, no personal audio). `generate.py swift` writes `ModelBenchmarks+Data.swift` from it; a unit test fails if the two drift. A new model or Mac is an edit to the JSON, with no UI change (the scripts that ingested this run are in `scripts/asr-frontier` at `e34bfcc`). The chart names the measured hardware exactly (DEC-31: not "base M-series" or "laptop tier").
- **Accuracy (545 English clips, MacBook Air M4 32 GB, `277e884`, one process per model):** Cohere 2B 2.99, Nano 3.67, TheWhisper 3.78, Parakeet TDT v2 4.06, Fluid Speech Pro 4.09, Ultra 4.10, TDT v3 4.52, Whisper Turbo Compact 4.78, Turbo 4.81, Redux 5.51, Apple Speech 6.36, Whisper Small 7.29, Base 10.50, Tiny 14.19 errors per 100 words. Every model matched its earlier M5 Max score, so accuracy is shared across devices; speed is per device. Whisper Small, Base and Tiny typed text over all three silent clips.
- **Recordings speed (same Air, 30 s clip, 3 rotated rounds, scaled to an hour):** TDT v2 12 s, Fluid Speech Pro 18 s, Ultra and TDT v3 20 s, Nano 26 s, Base 42 s, Redux 46 s, Apple Speech 48 s, 2B 1.7 min, TheWhisper 2.1 min, Small 2.2 min, Compact 2.7 min, Turbo 2.8 min per hour of audio. Other apps kept the GPU 23–53% busy, which slows Cohere (GPU) more than the Neural Engine models.
- **Push-to-talk speed (same Air, real gate `scripts/dictation-bench.sh`: replayed capture, key-up → paste, 3 voices × 4 lengths, 2 rounds with the engine order rotated):** median at 8 s (pooled p95 at 2 / 8 / 15 / 30 s): Cohere Nano 94 ms (115 / 161 / 240 / 113), Parakeet Ultra 107 (128 / 157 / 126 / 167), TDT v3 111 (130 / 376 / 109 / 167), Fluid Speech Pro 112 (121 / 144 / 105 / 140), TDT v2 112 (129 / 117 / 129 / 140), Apple Speech 122 (218 / 143 / 182 / 188), Redux 226 (290 / 301 / 287 / 289), Cohere 2B 363 (199 / 467 / 1,725 / 8,737). Only 2B fails the 300 ms gate in earnest, from 8 s up (TDT v3's 8 s p95 is one outlier, Redux sits at the line). The decode-only bench had Parakeet ahead of Nano (56 vs 71 ms); with the real capture path Nano is faster than every Parakeet.
- **Backlog bug, fixed.** `MacLiveCohereDictationSession` queued every 0.1 s capture chunk and the live session decoded a rolling partial every 0.3 s of audio, so a model slower than that fell behind and `finish()` waited out the whole queue: 2B on the Air took 2.4 s p50 / 5.2 s p95 from key-up to paste on 30 s dictations against an 868 ms one-shot decode. The worker now takes everything captured since its last batch in one `append` (at most one partial per batch) and appends the key-up batch with `emitPartial: false`, so the lag is bounded by one decode. Back to back on the Air (same conditions, other apps keeping the GPU 35–47% busy), key-up → paste p50 / p95: 2B before the fix 611 / 1,204 ms at 8 s, 3,932 / 5,248 ms at 15 s, 11,519 / 13,558 ms at 30 s; after it 378 / 478, 630 / 1,005, 727 / 797 ms; Nano after it 107 / 170, 137 / 287, 73 / 120 ms. 2B still fails the 300 ms gate on the Air from 8 s up (its decode alone is too slow there), which is why Automatic prefers Nano on base chips. The table's push-to-talk run used the pre-fix build; only 2B's long-dictation tail differs, and its detail line gives both. `MacLiveRecordingTranscriber` (opt-in live text while recording) feeds the session the same way and is left for a follow-up.
- **The frontier rule (`ParetoEvaluator`, unit-tested):** eligibility first (language via each catalog's `supportsLocale`, TheWhisper English-only, Nano needs an 8 GB iPhone in the keyboard, Whisper never offered for push-to-talk), then dominance with tolerances: speeds under 100 ms (push-to-talk, keyboard) or 1 min per hour (recordings) are "instant" and tie, other speeds within 5% tie, errors within 0.1 per 100 words tie, and a tie on both goes to a model more than 10% smaller. The strict textbook frontier on the Air recordings data is {2B, Nano, TDT v2}; the tolerant one is {2B, Nano}, because 12 vs 26 s per hour is a difference nobody waits on while Nano makes 0.4 fewer errors per 100 words; for push-to-talk the frontier is {2B, Nano} even strictly, because Nano is both faster and more accurate than every Parakeet in the real gate. Keyboard (iPhone Duo, §10): Nano on 8 GB; TDT v2 plus Ultra on 6 GB (they tie within noise); Ultra for European languages on 6 GB (it ties Fluid Speech Pro with 30% less memory).
- **Always listed:** the model in use, installed and downloading models, Apple Speech, models behind any transcript in the library, and on Mac push-to-talk Fluid Speech Pro while the vocabulary booster is on. "Show all" is one local setting per device (App Group on iPhone, shared by the app and the keyboard), never synced.
- **Automatic push-to-talk on base chips (DEC-31):** `MacChipClass` reads the Metal device name; on a base chip (e.g. "Apple M4") Automatic takes Cohere Nano before Cohere 2B, so 2B downloaded for recordings no longer slows push-to-talk there. Explicit choices are untouched (Invariant 5), Pro/Max/Ultra keep 2B first, and on a base chip with only 2B installed, Settings offers the Nano download. Copy frames it as speed vs accuracy (about one more error per 150 words); the personal-clip sanity check is not quoted, because those clips' reference text came from Nano itself.
- **iPhone recordings default:** new installs get Parakeet Ultra (4.10 vs Redux 5.46 errors, 76 vs 199 ms in the keyboard, and 64 vs 142 ms on the Air). An install that never chose a variant but already has Redux downloaded keeps Redux (`ParakeetModelCatalog.compactVariantToPin`), so nobody gets a surprise download.
- **Not measured yet:** Whisper on iPhone, 6 GB iPhones, M4 Pro and Max, M1/M2 (FP16 Cohere), non-English accuracy. The chart lists unmeasured models under the plot instead of guessing a position.

## 23. Keyboard Autocorrect: Missed Space With a Slip, Stray Spaces and Leftovers (CBT-36 / DEC-21, 2026-12-14)

CBT-15's diagnosis of the owner's "thenautocror act" found the decoder couldn't split a run when the space had landed on the bottom-row letter above the bar *and* a word beside it had a slip (each half got no edits, and the missed-space fallback capped two words' cost at a flat unknown word's), couldn't rejoin a word with a space tapped inside it, and completed the leftover after an unread word into a new word ("ct" → "act"). The owner asked to "start the fixes now" (DEC-21 Options 2 and 3; Option 6 waits for real keystroke data).

- **Bench first (DEC-21 Option 1's bench):** `TypingMissBenchTests` types 80 natural sentences from the policy suites through the real keyboard with seeded thumb noise (σ 0.13 key pitch on every tap) and one injected slip per sentence, plus noisy clean and technical-trap controls, and gates the result. Before → after (sentences exactly right): clean 79/80 → 79/80 (1 word error either way); technical traps with noise 75/79 → 75/79 (the same four sentences); bottom-row space 41/80 → 78/80; bottom-row space + dropped letter 0/70 → 50/70; + swapped letters 0/78 → 69/78; no space + dropped letter 23/74 → 47/74; stray space 0/78 → 50/78. Hex's suites hold: false-correction traps 215/215, missed space 210/210; natural pairs 66.9% auto (unchanged) / 89.9% strip (89.8%).
- **Option 2 (`afterwordBottomRowSplit`):** a tap over the space bar on the bottom row is read as the space, with one dropped, added or swapped letter allowed in a word of four letters or more beside it ("thenkeybord" → "the keyboard"); two words spelled as typed around it only when the tap sat low on its key. An exact split of all the letters still wins ("meetingnotes" stays "meeting notes", not "meeting toes"), and so does any cheaper exact two-word reading over a slipped one ("noticeswith" → "notices with"). The missed-space fallback lets two words cost 1.5 nats more per letter past six than the flat unknown-word cost (`missedSpaceLengthAllowance`).
- **Option 3:** a space anywhere on the bar is read away when the two halves joined make a word and at least one half isn't one, by a 4-nat margin ("beau tiful" → "beautiful"; two real words are never joined, and a first word autocorrect made a word of its own letters counts as one, so "im proving" stays "I'm proving"); a first fragment autocorrect already changed into a word of another length keeps its taps for this ("wor ker" → "worker"), and the word before it is read from the field. A rejoin is taken only when it clears its own margin by more than a space-as-letter merge clears its. A short run that begins a longer word only splits as typed ("beauti" no longer becomes "be auto"). A two- or three-letter leftover right after a word left as typed that is no word (here or in the partner language) isn't completed with more letters ("thenautocror ct" keeps "ct"); fixes that keep its letters still go in ("cloudkit teh" → "cloudkit the").
- **Cost:** decode time on the simulator, one interleaved run after a shared warm-up over 2,504 tokens (half of them bottom-row runs): p50 1.90 → 1.90 ms, p95 7.5 → 9.4 ms, p99 9.9 → 12.8 ms. Only unknown runs of five letters or more that nothing else read pay it.
- **Not yet:** Option 6 (a second look at the last two words with the 38M model's `scoreClause`, folding in Option 5's two edits for long words) and the replay bench on real `keystrokes.jsonl` (CBT-37). Rare second words ("skillet", "trivet") still lose to common ones until the language model can vote.

---

## 24. Training Capture Off Home Wi-Fi: iPhones Push Over the Tailnet (CBT-52 / CBT-53, DEC-44, 2026-12-17)

The owner asked that Training Capture "sync without being on home wifi", on the same tailnet. Evidence on M5 Hub: hourly `devicectl` pulls succeed only over `localNetwork` at home (the 2026-12-17 11:46 pull failed while the phone was out: "not able to fulfill the requested usage"), Tailscale 1.102.4 with MagicDNS and `tailscale serve` already fronting two local services on 443/8443, and the iPhone's measured volume (2026-12-13 to 12-16: 3.4–8.9 MB of audio a day, keystrokes up to 1.6 MB). The design pass (with the warm CBT-09 Fable and Carbon panelists) recommended Option 1; the owner approved it with every default. The workflow is in [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md#iphones-send-over-the-tailnet-dec-44).

- **Push over HTTPS inside the tailnet, home pull kept:** a stdlib `ThreadingHTTPServer` on `127.0.0.1`, fronted by `tailscale serve` on its own port (10000, never Funnel, never 443/8443), hands each upload to the same `handoff` a Mac's SSH upload uses, so tombstones, generations, the hash-only ledger, the window, `purgeBefore` and the receipt are unchanged. Diagnostics go to a separate folder kept 7 days.
- **Zero-setup pairing:** the home `devicectl` pull writes `hub.json` (URL and a per-phone bearer token bound to the phone's device id) onto the phone; the hub keeps only the token's SHA-256. No QR code, no typing, no shared secret across devices.
- **Background `URLSession` from the keyboard and the app:** survives the keyboard closing and dead zones; iOS wakes the app for answers the keyboard didn't live to see. Only changed days and uncollected audio go, as a raw-DEFLATE ustar written by a small pure-Swift writer (`TrainingArchive`). Cellular allowed; Low Data Mode waits.
- **Receipt-gated cleanup, Delete Everything at once:** the phone deletes audio only on a receipt for its exact device id and generation; Forget and Delete Everything start an upload immediately.
- **Warm Session / Whisper Mode clips kept:** held (moved, not deleted) until the keyboard confirms the text went into an allowed field, then kept as `ios-warm-session`; otherwise dropped.
- **Rejected:** a private CloudKit training zone (dictation audio in iCloud, where no device enforces the window; DEC-11 declined it); SSH from the phone (no client, key handling in a keyboard extension); a public Funnel endpoint; waking the hub to pull over the tailnet (`devicectl` can't reach a phone off the local network).

## 25. Keyboard: Real-Tap Replay Bench, Hex Parity and Wider Anchored Letter Odds (CBT-56 / CBT-57, DEC-47, 2026-12-17)

The owner, dogfooding on the Duo's cover screen: "I'm still missing on most of my typing". CBT-56 read the raw vault (Dec 15–16: 2,126 touch-downs, 271 words, 93% of letter taps on the cover screen): about 8% of letter taps typed a key other than the one meant, so about 30% of words had a typo; autocorrect fixed 74% of them, and in 36 of the 37 it missed or got wrong the meant word was not in the strip. The owner approved Option 3 (a replay bench on the real taps) with Option 1 (personal offsets in the hit test, wider anchored letter odds), then added that Hex and Subtle both feel better on the same phone.

- **Hex parity:** Hex's App Store 1.0.7 (`9872f26a`) is an ancestor of the synced `88f6e3bb` with no iOS change between them. Typing, hit testing, Duo geometry, settings defaults, decoder parameters and `en.hextm` / `.valid` / `.names` / `.spellings` / `.hxkg` / `never-suggest.tsv` are identical (renames aside). The differences: CBT-36's additions; the lift-time row-2 slide onto space (fired once in 2,126 taps); and the keyboard window's system gesture gate, which Afterword skipped (to spare a UIKit console warning) when turning off `delaysTouchesBegan`. With it skipped, the Duo's edge taps still arrived up to 104 ms late (shift: p90 84 ms against 26 ms for other keys); every recognizer is now cleared, as in Hex. Each keyboard keeps its own learned touch profile (separate App Groups), so how much Hex's longer-trained profile helps can't be read from the hub.
- **The bench (`scripts/typing-replay.py run`, `TypingReplayBenchTests`):** labels each word by what the field later showed (the next word's context, a later text change, the stretch's end), taking as many words as best cover the letters typed (a run split by hand reads whole); after a short prefix, a later view whose word doesn't resemble the typed or committed one is another message and ends the search. Rewrites and words with no later text are typed for context, not scored. Only records the vault still keeps are read (window, purge, current generation). The episodes live under `TrainingVault/.replay/<random>/` (0600) only for the run, deleted on a signal too, by the next run, by the hub's and the Mac app's vault sweep once an hour old, and by Delete Everything; the test skips without them and writes counts only, so no typing reaches git. The keyboard is the Duo cover's (466 pt screen, 452 pt view, globe key), each configuration learning Learn how I type and Adaptive touch from nothing, in time order, each word typed with only what earlier words taught. Fidelity against the phone: layout 100%, typed letters 97.5%, committed words 97.5% (199 replayable words, 164 scored; the held-out later half is 82 words, 345 taps). Limits: each tap is replayed at its recorded down point with even timing, so rollover and slides aren't exercised, and when a configuration commits other text than the phone did, the next word starts from the phone's text.
- **Results (per 100 words; tap error over words typed letter for letter):**

  | | Tap error | Missed | Wrong fix | Undone |
  |---|---|---|---|---|
  | Before, held out | 8.7% | 4.9 | 1.2 | 0.0 |
  | After, held out | 5.5% | 3.7 | 1.2 | 0.0 |
  | Before, all 164 | 7.9% | 5.5 | 0.6 | 1.8 |
  | After, all 164 | 5.2% | 4.9 | 1.2 | 1.2 |

  Word by word, after against before: held out 1 better, 0 worse, 11 taps fixed, 0 broken; all 1 better, 0 worse, 19 taps fixed, 1 broken (one word moved from Undone to Wrong fix, still one wrong word). With the 38M typing model loaded, as on the phone.
- **Out of sample (Dec 17, typed after the tuning above):** with the Dec 17 keystrokes in the vault, the same bench scores 456 words (1,805 taps; fidelity 97.4% typed letters, 98.1% committed words; the engine's own timers on the replay's clock). Later half (228 words, 880 taps): tap error 7.0% → 5.7%, Missed 2.6 → 2.6, Wrong fix 2.2 → 2.2, Undone 0 → 0 per 100 words (14 taps fixed, 2 broken, no word changed). All 456: 7.4% → 5.5%, Missed 3.9 → 3.5, Wrong fix 1.3 → 1.5, Undone 0.9 → 0.7 (37 taps fixed, 3 broken; 2 words better, 0 worse). The tap-level gain holds on data it was never tuned on; at the word level the decoder was already fixing most of those taps.
- **Shipped: letter odds reach 12 pt at 0.5 nats a point** (Hex: 5 pt, 0.8). Swept 8–15 pt and 0.4–0.8: 15 pt added nothing over 12, and 0.4 broke a deliberate tap. Still anchored: a deeper claim costs more odds, and 12 pt from each border leaves the middle 20 pt of a 43.5 pt pitch to its own key. CBT-36's synthetic bench is unchanged (clean 79/80, technical traps 75/79, bottom-row space 78/80, + swap 69/78, no space + dropped letter 47/74, stray space 50/78) except bottom-row space + dropped letter, 50/70 → 49/70.
- **Not shipped: personal offsets in the hit test.** Adaptive touch engages on the owner's taps (381 accepted, 19 sessions, 26 centres), but Settings › Labs › Shift key targets, even at full strength (all of each offset, 0.35 pitch, a quarter-nat margin), changed no tap: his rows drift toward each other (top row 4.8 pt low, middle row 5.2 pt high), which leaves the border between them where it was. CBT-56's −26% estimate shifted each tap by its meant key's offset, which a keyboard can't know; the bench corrects it. Shift key targets stays an opt-in Labs switch.
- **Not yet:** CBT-58 (Option 2): context-checked real-word and multi-edit candidates; most of what the bench still misses are real-word errors. It needs about 2,000 labelled words. The gesture-gate fix is unverified on the Duo (it was away from home during this run).

## 26. Learning From the Real Clips: Clip-Health Alerts, Kept-but-Misheard, Blind Listening (CBT-61 / CBT-63, DEC-51, 2026-12-17)

The owner: "I need you to have a process for learning from the real clips … not my vibes check", and then "I'm not going to do any manual labeling", which ruled out a labelled real-dictation suite. He asked, through his Clip Review thread, for direct listening by an agent. Evidence on M5 Hub (2026-12-17 Duo clips): all four midday street dictations had `selectedEngine` Cohere Nano, `actualEngine` apple-speech and `fallbackReason` "set aside after the keyboard closed while loading" (an install wiped Nano's compiled cache; its 331.5 s first compile outlived the keyboard twice), and nothing read those fields. "Passing" for "Testing" was kept as typed and scored 0 % error. The analysis treated kept text as truth, so engine proposals scored the engine that ran against its own output. The three evening Nano clips were all undone; DF23 holds 1.725 s of exact zeros mid-phrase with `captureComplete` true and `droppedChunks` 0. The design panel (CBT-61: Fable 5.2, Opus 5.5, and Carbon late) agreed on flags at ingest plus the reference check on every outcome.

- **Alerts at every ingest, not at 03:30:** fallback (2+ in an hour), rejected (3+ undone or re-dictated in an hour), gap (100 ms+ of exact zeros inside a clip), from the records and the WAV alone, as a Mac notification; one per device and kind per 6 hours of captures. Replayed on the real clips: the fallback alert fires at the second street dictation ("2 of 2 dictations since 12:20 PM ran on Apple Speech, not Cohere Nano (set aside after the keyboard closed while loading)"), and in the evening the rejected alert fires on the three undone Nano clips and the gap alert on DF23 (the only clip with exact-zero runs). One fallback alone (a model still loading, Dec 15) raises nothing.
- **Kept is not truth:** the reference check (Cohere 2B + Parakeet on the hub) now covers `unchanged`, and adds short spans both references heard alike (`Passing` → `testing`); such a dictation counts in the error rate and stops being a must-not-change case and an engine yardstick.
- **The microphone from the audio:** a 9.3–10.3 kHz against 11–11.9 kHz cliff of −15 dB or more marks a Bluetooth headset (all Dec 17–18 clips, and Dec 15 14:47's two), since the keyboard's label can't be trusted.
- **Blind listening (agent-invoked):** `listen` lists flagged clips with paths only; `listen --record` keeps the agent's verbatim transcript with `[uncertain]` and `[...]` marks beside the dictation; the nightly scores engines on audible words only and sorts trouble into capture, fallback, recognition and cleanup.
- **Rejected:** a labelled real-dictation suite (no manual labelling); ranking engines on the hub's own references alone (2B is both a referee and a candidate, and on street audio 2B and Parakeet disagree with each other); keeping any audio past the window.
- **Open:** listening runs only when an agent is invoked; scheduling it (a daily T3 task with an audio-capable model) needs the owner's go-ahead, since it sends flagged clips to that model's provider. Ranking engines needs enough blindly heard clips; with no labels, the hub's references stay a flag, not a verdict.

## 27. Defaults Changed Since (2026-12-18 to 21)

Where an earlier section names another default, this one holds.

- **Cleanup (DEC-77; every app and with context since DEC-101, section 31):** Automatic uses BYOK **Gemini 3.5 Flash-Lite** in chat, mail and notes apps once a Google key is saved. It gets the dictation's text and up to 80 personal dictionary words, plus the active custom mode's instructions and, in Edit Mode, the selection; never audio, and the text around the cursor only when that is turned on. Without a working key it cleans up on-device. It scored 200 of 205 cleanup pairs and rewrote none of the 8 prose controls. Sections 11 and 13 kept Rules Only as the default.
- **Microphone (DEC-70, DEC-82):** Mac push-to-talk uses the USB or built-in microphone even with a Bluetooth headset connected, so the headset never drops to its call profile. The iPhone keyboard uses the headset's microphone when one is connected.
- **Hub race (DEC-83, personal builds):** the iPhone keyboard, and Macs without Cohere 2B, also send a dictation to the hub and use whichever answer comes first within a short deadline ([TRAINING_CAPTURE.md](TRAINING_CAPTURE.md)). Never for secure fields or denied apps, and never when an engine was chosen by name.
- **Restart after a crash (DEC-75):** a LaunchAgent supervisor reopens the Mac app unless it was quit normally (`LoginItemService`).

## 28. Cohere on Metal Only, and the Early Decode Withdrawn (2026-12-23)

- **Cohere's Core ML backend is removed.** The Mac app needs macOS 26 on Apple silicon, and every such Mac runs the Metal 4 engine, so the 8-bit Core ML runner, its downloads and the choice between the two could no longer be reached. An FP16 install is still upgraded to Q8/Q4 in place. The iPhone keyboard's Nano is another conversion (section 10) and stays on Core ML.
- **The early decode is withdrawn.** Taking the preview's newest decode as the push-to-talk text cut key release to paste from 87.5 to 43.5 ms (p50, 48 runs each on the hub, Cohere 2B), but with a quiet microphone it left out soft last words that were captured (CBT-87), and a version that never does was slower than before on 15 to 30 s dictations. The text again comes from decoding everything captured, and previews feed the HUD only ([MAC_DICTATION.md](MAC_DICTATION.md), "The preview never becomes the text").

---

## 29. Cohere Recordings in 35 s Windows, Not 20 s (CBT-112 / DEC-96, 2026-12-24)

- **The change.** `CohereChunker` cuts recordings into windows of up to 35 s, the Metal engine's limit and Cohere's own chunk length, instead of 20 s (a leftover from the Core ML runner, section 8). Cutting at the last pause in a window's second half and the 2 s word-boundary holdback in continuous speech are unchanged.
- **Why.** On AMI's long meetings, upstream `cohere-metal` decoding the same weights in 35 s chunks beat Afterword's recording path (2B 24.44 vs 25.12, Nano 25.26 vs 25.88, CBT-42). The gap was all deletions (794 more for 2B, worse in 13 of 16 meetings) with the same long dropouts, so it came from words lost at the extra window edges, not from whole windows going missing.
- **Result (hub, `--seed-demo`, paired bootstrap against the CBT-42 runs, mean WER per meeting, keyboard-bench normalizer; the Whisper normalizer agrees):** AMI 2B 25.12 → 24.30 and Nano 25.88 → 25.14 (both intervals exclude 0); NOTSOFAR 2B tie (29.71 → 29.66), Nano 30.71 → 30.52 (better); DiPCo 2B tie, Nano 37.96 → 37.14; Earnings-21 tie for both (2B +0.05, interval includes 0); the 545-clip set unchanged for 2B (2.956%) and 3.647 → 3.624% for Nano. Fewer windows also roughly halved 2B's decode time per hour of audio (indicative: the GPU was busy).
- **Not a windowing gap: Earnings-21's deletions.** Upstream 2.15B in the same clean mode scores 9.15 on Earnings-21 against Afterword's 9.05, so Afterword wasn't behind there. Most of 2B's deletions (43% of its errors, against Fluid Speech Pro's 16%) are clean mode leaving out fillers and false starts that the verbatim references keep; in verbatim mode 2B scores 7.05. Recordings stay in clean mode.

---

## 30. All-Clip Blind Listening, 7-Day Cloud Cleanup Failover, and Rejected Proposals (2026-12-25)

- **All-clip blind listening (`--all`) and dual scoring:** Owner approved blind listening for all eligible phone and Mac dictation clips (not just flagged ones) to remove selection bias. Unflagged clips carry `selection: "unflagged"` and are pooled in a separate table from flagged clips. The 195-clip census (`141` iPhone + `54` Mac PTT; `118` paired iPhone Nano clips, `3,746` words) confirmed Cohere 2B beats Nano by `+0.77 pp` on wrong/extra words (`Sub+Ins`: `6.09%` vs `6.86%`, 95% CI `[+0.13, +1.51]`; 2B wins `27`, Nano wins `11`, ties `80`, and `59/77` ties on unflagged clips) and that raw verbatim WER misleads against Parakeet (`11.16%` vs `15.03%`) solely because clean-mode Cohere omits spoken fillers (`Sub+Ins`: Cohere 2B `6.09%`, Nano `6.86%` vs Parakeet `8.30%`). `TrainingAudibleScore` and `TrainingReportBuilder` now report Verbatim WER, Wrong+Extra (`Sub+Ins`), and No-filler WER side by side.
- **Automatic cloud cleanup 7-day backoff + Gemini→Sonnet failover (three providers since section 31):** On an auth, billing, or out-of-tokens/quota exhaustion error (HTTP `401`/`402`/`403`, including Google/OpenAI quota-exhausted `429` bodies normalized to `402` while transient per-minute bursts stay `429`), `CloudCleanupFailureStore` records a per-provider 7-day backoff (per key since section 34). In `Automatic` mode (when the primary provider has a saved key), `CloudFailoverCleanupStage` backs off the primary provider for 7 days and switches to `claude-sonnet-5-5` (or `gemini-3.5-flash-lite` if Anthropic was primary) in the meantime, falling back to `Fast Local` (iPhone) or Apple Foundation Models (Mac) if both are unavailable. Manual named cloud models preserve Invariant 5 (never silently swap models; skip backed-off network calls immediately).
- **Confidence & race instrumentation (DEC-93 kept):** `TrainingDictationRecord` logs `appBuild`, Cohere Nano greedy `localMinLogProb`/`localMeanLogProb`/`localTokenCount`, and `localReadyMs`/`hubReadyMs` without changing live hub-race behavior. `DictationCleanupGuard` also rejects silent negation drops/additions (`negation_dropped`/`negation_added`) when the speaker did not self-correct.
- **Rejected / skipped by owner:**
  - **Selective dark-library backfill (`DEC-33`):** Skipped — the 111.5 h of imported recordings are training/evaluation audio only, not a personal archive to index in the app.
  - **External off-CloudKit backup (`CBT-39`):** Skipped for the same reason.
  - **Dropping trailing periods on short dictations:** Rejected — owner prefers keeping the trailing period ("slightly more formal as a rule").

---

## 31. No Privacy Limits on Personal Builds; Full-Context Cleanup in Every App (CBT-118 / DEC-101, 2026-12-26)

**The owner's standing rule:** personal builds (`AFTERWORD_OWNER_BUILD`) have no privacy constraints. Optimize strictly for accuracy, latency and everyday use; never gate, throttle or warn about data leaving the device. `AFTERWORD_DISTRIBUTION` stays free of Training Capture and hub code, and the reliability rules stand: never into a password or secure field, never press Return, never corrupt literal paths or CLI flags, never lose audio, never silently swap an engine asked for by name.

**What prompted it:** on 2026-12-26 Cohere Nano heard "shot clock" as "shockwalk" and "pbpstats" as "PvP stats" in T3 Code, where Automatic used rules only, and two-word mishearings ("Shut clockwork.") skipped cleanup as "short and clean". Nothing told a model what the owner had been talking about.

- **Automatic cleans up in every app**, terminals, coding tools, browsers and remote viewers included. Password managers, secure fields and an app that can't be named stay on rules. A terminal's text is put on one line *after* cleanup, also under the user's own per-app profile and in a remote viewer, so a model's line break never runs a command. Fast Local keeps its chat, mail and notes list: its tagger drops words like "commit".
- **One call, more context (0 extra requests).** `DictationCleanupRequest` carries the app and window, 1,000 characters on each side of the cursor, the last 5 minutes' dictations (5, 240 characters each), up to 80 project identifiers and, in personal builds, the hub's recurring phrases and active T3 Code threads. It goes in the **user** prompt as tagged read-only blocks, so the system prompt stays the same for prompt caching, with the rule that nothing in it may be copied and no spoken number replaced. Apple's on-device model (4,096 tokens) and a local LLM get only 120 characters around the cursor.
- **The hub's `GET`/`POST /v1/context`** ([TRAINING_CAPTURE.md](TRAINING_CAPTURE.md)) is fetched in the background as a dictation starts; Stop reads whatever is in memory and never waits.
- **Only everyday acknowledgements skip the model** ("yes", "sounds good", "got it"); any other short text goes through it, and the "was it said?" check now covers one-word dictations too.
- **The guard lets phonetic repairs through:** b, p and v count as one consonant, and a phrase may match across word breaks ("shock walk" → "shot clock"), only when checking a model's reply, never in `SoundAlikeSpelling.apply`. Negation, numbers, profanity, refusals and the 70% clause floor are unchanged.
- **Three providers in Automatic:** the selected model, then Gemini 3.5 Flash-Lite, GPT-6.1 Terra (GPT-6.2 Sol since section 35), Claude Sonnet 5.5, passing over any without a key or in its 7-day backoff, then on-device. This replaces section 30's rule that a missing key for the selected provider never spends another provider's.
- **One set of cleanup settings on every device:** `DictationCloudSettings` (`dictation-cloud-settings`, `Library` zone) syncs the tier, model, Automatic's cloud switch and the context switch; the latest edit wins. A device where nobody has edited them since this shipped uploads nothing and takes on what another one chose. New keys sync through iCloud Keychain by default.
- **The keyboard says when cloud cleanup is out:** a refused key or empty account (401, 402, 403) at once, a running backoff every 10 minutes at most; Settings › Last dictation shows what cleanup did.

---

## 32. Keyboard: Context-Checked Real-Word Fixes, Two-Edit Words and Strip Offers Tried and Dropped (CBT-58 / DEC-47 Option 2, 2026-12-26)

The owner approved DEC-47 Option 2 once the vault held enough typing: fix a real word typed as another one edit away when the sentence says so (border taps first), read long unknown words with two edits, and always offer the best alternative in the strip. Each piece was built behind a decoder parameter that was off by default and ran through the real-tap replay bench (§25). Thresholds were picked on the earlier half and judged on the held-out later half. The bench replayed 3,545 cover-screen words from Dec 14–25, 3,047 of them scored. Fidelity against the phone, with the shipped keyboard as the baseline: layout 100%, typed letters 97.5%, committed words 97.4%. All runs had the 38M typing model loaded, as on the phone.

- **Baseline (`85ce75f`), per 100 words:**

  | | Tap error | Missed | Wrong fix | Undone |
  |---|---|---|---|---|
  | Earlier half (1,523 words, 5,781 taps) | 6.2% | 3.6 | 1.4 | 1.1 |
  | Held out (1,524 words, 5,440 taps) | 7.2% | 4.5 | 2.2 | 1.6 |

  CBT-57's letter odds still help on the new taps: on the held-out half, 153 taps fixed and 25 broken; 8 words better and 3 worse.
- **What is still missed (earlier half: 77 missed or wrongly fixed):**
  - 46 were typed as another real word:
    - 21 with a letter missing or added;
    - 6 with a substitution deep in the wrong key;
    - only 5 with a substitution on the key's border.
  - 6 were missed spaces.
  - About 5 were long unknown words two edits off.
  - The word meant was in the strip before space for only 5 of the 68 held-out misses.
- **Real-word fixes by context, dropped.**
  - **How it worked:** every real word one edit from the one typed was scored by the 38M model on the sentence so far: a letter swapped where the tap nearly reached that key, one added or dropped, or two switched. The best was taken when the model liked it at least N nats better than the word typed.
  - **Why it failed:** the slips that were meant scored 2–5 nats better, the same range as words typed correctly. At 3 nats or more, 4 real slips came with 29 correct words; at 5 nats or more, 2 with 5.
  - **Held out:**
    - at 6 nats: 0 words better, 2 worse (Undone 1.6 → 1.8);
    - at 9 nats: 0 better, 1 worse;
    - at 12 nats: no change.
  - The stock-centre check on space (`SuggestionWorker`, with Adaptive touch on) also had to let such a fix through; it was measured that way.
- **Two-edit readings for unknown words of 6+ letters, dropped.**
  - **Earlier half:** 2 words better, 0 worse.
  - **Held out:** 2 better, 2 worse; Undone 1.6 → 1.7.
  - It was the same at both penalties tried (2 and 5 nats).
- **Offering the real-word slip in the strip, dropped.**
  - At 2 nats or more it reached the strip only 6 times: never the word meant, 4 times when the word typed was right.
  - The held-out misses offered in the strip stayed at 5.
- **Kept:** the bench's earlier-half split and its paired counts, the miss breakdown by kind, the "missed but offered in the strip" count, and the shipped keyboard as its baseline.
- **Where the rest is:**
  - Undone (1.1–1.6) and Wrong fix (1.4–2.2) together now cost about as much as Missed. Corrections of words typed right are the clearer next target.
  - The real-word slips that are left need a stronger signal than one sentence's odds, such as a correction learned from the owner's own repeated fixes.

---

## 33. Dictations Stream to the Hub, Which Also Cleans Them Up (CBT-119 / DEC-101 Option 1, Phase 2, 2026-12-26)

Until now a device uploaded the whole clip at Stop, waited for the hub's text, and then asked the cloud model itself. Now the hub has the audio by the time the owner stops, and one answer brings the finished text.

- **Audio goes while it's spoken:** 16 kHz PCM in pieces of about 150 ms, in order, one request at a time (`HubStreamingSession`, `/v1/transcribe/chunk`), then one `/finish` with the tail. The keyboard no longer holds the clip's PCM (up to 9.2 MiB) beside the local model.
- **Cleanup runs on the hub**, right after Cohere 2B and outside its decode gate, so another device's dictation never waits for a provider. It is the device's own request: its formatter settings, dictionary, context, tier and model, through the same `DictationCleanup` guards. Automatic keeps its provider failover; a model chosen by name is asked alone, and never again by the device.
- **The local model still runs every time** on the device's own recording, so a hub that is slow, busy or away costs nothing but the race.
- **No retry of a broken stream.** A lost chunk ends the upload and the local model has the dictation: resending would take longer than it.
- **The one-shot `/v1/transcribe` stays** for apps not updated yet.

[TRAINING_CAPTURE.md](TRAINING_CAPTURE.md) has the endpoints, deadlines and limits.

---

## 34. Several API Keys per Provider, Each With Its Own Backoff (CBT-136, 2026-12-26)

- **Keys:** a provider has up to five, asked in order. The first stays under the Keychain account a single key always had (`anthropic-api-key`), so saved keys and older builds keep working; backups are items of their own (`anthropic-api-key-2` and so on). One list in one item was rejected: an older build would send the whole list as the key, and two devices' edits would overwrite each other.
- **Rotation (`CloudCleanupFailureStore.rotate`):** a key refused with HTTP 401, 402 or 403 (exhausted quotas are normalized to 402, section 30) rests for 7 days and the next one is asked in the same call. Only when a provider has none left does Automatic go on to the next provider. A model chosen by name uses its own provider's keys and no other's (Invariant 5). A rate limit (429), an outage or no connection doesn't rotate. Translation and summaries rotate too, but ask a resting key last instead of never.
- **The backoff belongs to the key, not the provider.** It is kept by provider and the first 16 hex digits of the key's SHA-256, so a different key is never held back by the old one's failure. This replaces section 30's per-provider backoff; what an older build saved is dropped, and each key is asked once more.
- **A key replaced on one device reaches the others on their next dictation.** `MacKeychainKeyCache` used to look for synced keys only for providers it had none for, so the hub kept a dead key. It now re-reads iCloud Keychain's keys as every dictation starts (one query of the Data Protection Keychain: about 2 ms, never a prompt, and not held up by one). A synced key wins over the same place's key in the login keychain.
- **Warnings** (Settings' banner, the keyboard's notice) wait until no key is left to ask. A single resting key only has its own badge in Settings, with Retry Now.

---

## 35. Automatic's OpenAI Model Is GPT-6.2 Sol (CBT-135 / CBT-136, 2026-12-26)

- **The change.** Where Automatic goes on to OpenAI, on the devices and on the hub, it asks `gpt-6.2-sol` (`service_tier: "default"`, reasoning effort `low`) instead of `gpt-6.1-terra`. Gemini 3.5 Flash-Lite stays first and Claude Sonnet 5.5 last. Terra chosen by name stays Terra (Invariant 5).
- **Why.** On the 205 cleanup pairs, through the OpenAI API at `dd46d9c`, the strict scores are close to a tie, but only Sol repaired the mishearings `hm_01` and `hm_02`, and it is faster than Terra:

| Model | Strict score | Full reply p50 / p95 | Cost per 1,000 dictations |
|---|---:|---:|---:|
| `gpt-6.2-sol` | 199/205 | 587 / 876 ms | $1.55 |
| `gpt-6.1-terra` | 197/205 | 786 / 1,048 ms | $0.78 |
| `gpt-6-luna` | 198/205 | 372 / 710 ms | $0.08 |

- **The cost** is twice Terra's, paid only while Gemini has no key left to ask. Luna is the fastest and cheapest by far, but missed both `hm` pairs.

---

## 36. T3 Messages, the Screen, the Clipboard and Learned Terms as Cleanup Context (CBT-128 / DEC-101, 2026-12-26)

A first dictation into an empty composer gave cleanup nothing to go on: thread titles, but not the names in the thread. All of this is personal builds only, more read-only background in section 31's one call, and none of it is waited for at Stop.

- **The T3 thread is the one the owner last wrote in**, not the most recently active one: agents had written two in three of that week's messages with the role `user`, and the threads at the top were mostly ones the owner hadn't written in for an hour, or ever. The hub finds it in about 3 ms (5.5 GB database) by going through threads newest first and stopping at the first one older than the owner's newest message.
- **The screen is read up from the field.** With fewer than 200 characters around the cursor, the Mac reads the window's Accessibility tree backwards from the field, so an empty composer gets the newest messages above it. It has 25 ms in all, while the owner speaks, and every call to the app may take only what is left. Reading from the top of the pane instead took 7 times as long in a test window with a 200-message chat and returned the messages furthest from the composer.
- **The clipboard counts for five minutes after a copy.** The pasteboard doesn't say when that was, so the Mac looks at its change count every 5 seconds and leaves out its own pastes. A copy from another device is left out: it would have to come over the network first.
- **Learned terms come from what was really said**, mostly blind listens, not from what the speech model wrote. An ordinary phrase counts only when it was misheard at least twice ("shot clock"); counting every frequent phrase filled the list with "totally understand" and "quiet room".
- **Ignoring a term** removes it from the hub's phrases too, on that device. The personal dictionary is never changed.

---

## 37. Older Claude Settings Move to Automatic, and a Stricter Cleanup Guard (CBT-124 / CBT-134, 2026-12-26)

An audit of 241 real dictations found the iPhone still on "Claude by name" from before DEC-101, its key out of credit: 68 dictations went in without cleanup, because a model chosen by name never falls back (Invariant 5).

- **A Claude choice older than the settings sync becomes Automatic with Gemini 3.5 Flash-Lite, once** (personal builds). "Older" means no device has edited these settings since they began to sync, or the iPhone's preferences were written before DEC-101 added Automatic's cloud switch; the keyboard sees the second by itself, before the app next runs. It doesn't look for a saved refusal, which section 34 drops. A choice made since, and one of another provider's model, stays. It is the same ledger edit as the "Send context" default: on its own, that edit would have sent the iPhone's Claude choice to every Mac.
- **The guard refuses added words in longer dictations** (six content words or more): a content word nobody said that sounds like nothing around it, with no heard word it could stand for, or joined on with "or" ("Mac Air" → "Mac or PC"). One word for another ("cash" → "cache") stays the 70% floor's business. On 594 saved cloud replies no verdict changed; of the owner's 70 applied cleanups two are now refused, both of them wrong.
- **"No" is compared, not only counted.** "um no we should wait" opens with "no", and after a comma "no rush" counts when the other text says it too, so adding the comma isn't adding or dropping a negation.
- **A name heard as two words earns credit for both** ("base camp" for "Basecamp", "air tables" for "Airtable").
- **A web address keeps every letter, except a host label that sounds like a dictionary term** ("tracking.pppstats.com" with "pbpstats" in the dictionary). `SoundAlikeSpelling` makes that repair itself, so the prompt still tells the model to leave addresses alone. Only everyday endings count (`.com`, `.org`, …), never one a file can have.
- **The prompt says a real English word can be misheard too**, only with background to judge by.
- **GPT-6.2 Sol can be chosen for cleanup**, and Settings' Switch button offers it for OpenAI, as Automatic does (section 35).
- **A cloud failure says which provider, why, and what became of the text (CBT-140)**, never "Check Settings" or "paused" alone: "Anthropic key is out of credit" over "Not cleaned up · Add credit and Retry Now". `CloudFailure` words it once, for the keyboard, the Mac's overlay and menu, translation, summaries, titles, Settings and the diagnostics, which alone keep the HTTP status. A paused key gives the reason it was refused for, and the hub sends its own with the text (`cleanupFailure`). When notices show is as before (section 30's rule, which the Mac's overlay now follows too), except that an automatic title no longer fails silently when its provider takes no key.

---

## 38. Keyboard: Undone Was Mostly the Bench; Three Precision Fixes Tried and Dropped (CBT-121 / DEC-99, 2026-12-26)

The owner approved a pass to cut Undone (1.6 per 100 words held out in §32) and Wrong fix (2.2). Every autocorrection on the earlier half was clustered first, with nothing from the held-out half looked at.

**Most of the 1.6 was the replay, not the keyboard.** Three gaps in what the bench replayed caused it:
- **Space slides:** a thumb that lands low on the bottom row and slides onto the bar is read as space when it lifts (`rowTwoSlideToSpace`). The bench replayed only where the space touch lifted, as a tap, so it typed the letter: "all" became "alln". That accounted for 9 of 17 Undone and 3 of 22 Wrong fixes on the earlier half.
- **Shift:** capitals typed with Shift ("AAG", "NBA", "IP") went in lowercase, so autocorrect changed acronyms the phone's all-caps rule leaves alone.
- **Reverts:** when the owner took back a correction, the phone learned to keep that word. The bench never replayed that.

The bench now replays all three: the space touch from where it went down, Shift as typed, and a revert (the pull-down undo path) right after a correction of a word typed right. The revert only teaches the keyboard for later words, so nothing leaks backward. Fidelity against the phone rose from 97.4% to 98.7% of committed words.

**The faithful baseline** (`dd46d9c`'s keyboard; 3,091 scored words through Dec 26, 38M model loaded; per 100 words):

| | Tap error | Missed | Wrong fix | Undone |
|---|---|---|---|---|
| Earlier half (1,545 words) | 6.2% | 3.7 | 1.2 | 0.3 |
| Held out (1,546 words, 5,530 taps) | 7.2% | 4.5 | 1.9 | 0.3 |

Undone is already under 0.5. What's left on the earlier half:
- **Undone (3 real):**
  - a six-letter name split into three two-letter words;
  - "xhigh" with its first letter dropped;
  - "agy" made into another word.
- **Wrong fix (19):** roughly half are rewrites or labels that don't line up. The real ones:
  - domain tokens turned into common words: "frc", "gpt";
  - near-ties where the second reading was meant: it/to, watched/watcher, apply/Apple, she's/sues;
  - a few others, each different.

**Tried and dropped** (none changed the held-out half for the better):
- **A realistic precision test for the two deliberate-word guards.** These are the "unknown capitalised word is a name" rule and the "dropping a precise first letter" rule. Their `TypingDecoder.areCentered` test needs a tap within 0.01 pt of a key's centre, which only test taps ever meet. Using `arePrecise` instead: at 0.25 of a pitch nothing changed; at 0.35, 1 word was worse on each half.
- **No three-to-six-word splits under 8 letters:** 1 earlier-half word better (the name), none held out.
- **Breaking near-ties with the 38M model** (second reading within 1–2 nats, the model preferring it by 1–2 nats): 1 earlier-half word worse at the looser setting, nothing otherwise.

**Kept:** the three replay fixes, and a count of how many reverts the bench replayed. The `areCentered` guards stay as Hex has them: the realistic version doesn't help on the owner's taps.

---

## 39. Calls Are Recorded on the Mac, Each Side on Its Own Channel (CBT-144 / DEC-27 Option A1, DEC-29, 2026-12-26)

Replaces MacWhisper for Zoom, Teams, Meet, FaceTime and iPhone calls. How it works, and what only a live call can show: [CALL_RECORDING.md](CALL_RECORDING.md). The owner chose to build before the live-call checklist (DEC-29).

- **One stereo ADTS `.aac`, left = Me, right = Others**, from a system-wide process tap and the microphone in one drift-compensated aggregate device. One file keeps one SHA-256, one `AudioFile` and the existing crash recovery. Two files would drift apart and recover separately. A mono mix, as MacWhisper records, gives up knowing who spoke. The Phase 0 spike killed a stereo recording mid-write: about 170 ms lost, the sides still 68–70 dB apart.
- **The tap takes the whole Mac's sound**, not the call app's: Meet and Teams play through helper processes, and half a call lost is worse than a stray notification. Afterword and the owner's screen-sharing viewer are left out.
- **ScreenCaptureKit was turned down** (needs Screen Recording, which macOS keeps asking about, and its clock isn't the microphone's), and so was a virtual audio driver.
- **The microphone is the call app's**, not dictation's choice: the call has already put a headset in its call profile, and the Mac Studio has no microphone of its own.
- **Ask is the default for every app.** Auto starts only where the owner chose it, and Discard moves such a recording to Trash.
- **A live preview is provisional.** It mixes both sides, so it can't tell who spoke, and saved under the hub's engine it would have kept the hub from ever transcribing the channels. A transcript made channel by channel now outranks any mixed one of the same engine: in the queue, when saving, and in both directions of sync (`TranscriptModelQuality.grade`). Without the second, a hub on Nano would have had its result refused beside a 2B preview and picked the call again forever.
- **Echo is taken out of the transcript, never the audio.** On speakers, the others' words come in on Me's channel too; words on Me's side that repeat what the others were saying at that moment are dropped, and any word they didn't say stays. Not yet measured on real calls. The energy gate the design also had waits for such a measurement.
- **Schema:** `Recording.audioLayout`, `Recording.callApp` and `Transcript.audioLayout`, all optional strings, on Development. An older build mixes the channels and gets a correct transcript without speakers.

---

## 40. Spoken Email Addresses, One-Off Vocabulary and Refused Cleanups (CBT-157 / CBT-159 / CBT-163, 2026-12-28)

On build 572 the owner's own address still went in as "Kmedvinovsky at gmail.com", although the hub's list had it first and the model was given it.

- **The guard took the spoken address for a web address.** With code symbols on (T3 Code), the formatter writes "gmail dot com" as "gmail.com". A reply with "kmedvedovsky@gmail.com" then had no "gmail.com" of its own left and was refused as `url_changed`, even when every letter had been heard right. "name at host" written as an address on that host is no longer a changed web address; whose address it is stays `email_changed`'s business.
- **A known address is written out before cleanup**, from the personal dictionary or the hub's list, when the one to three words before "at gmail.com" sound like it. The guard refuses a reply whole, so a repair left to the model goes with any other mistake in it: the clip that prompted this was refused for a changed number. "At" is an ordinary word, so an address nobody listed is left to the model.
- **Training Capture keeps the refused reply** (`cleanupRejectedText`). Without it, none of the 13 refusals in the vault could be judged.
- **Four spellings are put right before cleanup, in personal builds:** "collats" and "Colats", "shockwalk", "PvP stats" and "PPP stats". Both Cohere models write them, and none is a word the owner uses. "Collabs", "co-ads" and "shock lock" can be, so they stay the model's.
- **The hub learns a term from one dictation** when what was heard instead sounds like it, or when the owner has typed it too. Its own minimum of two kept out Spotrac, Kalshi, Brier and lemmas. "Sol" was 133rd because spoken it always opened its clause, where a capital says nothing; capitals in typed messages now count too. "Lean" stays out, since "lean on it" is far more common, but "Lean verify" is in.
- **The keyboard's live preview starts with 88 MB free instead of 96.** Of the Duo's 80 dictations after the `UIInputView` fix, 36 fell back to the waveform; at 88 MB it would have been 20, by the memory logged just before the choice. It still stops below 64 MB. Not yet measured on the phone.
- **The typing bench ends a message where the field empties.** It had matched words to the next message in the same field: 36 of 164 misses and 6 of 48 wrong fixes weren't real. `typing-replay.py score` gives the phone's own numbers, folded and unfolded apart, and writes nothing.

---

## 41. The Owner's Speech as a Permanent Corpus, Labeled by Two Models (CBT-162, CBT-166, CBT-167 / DEC-108, DEC-121, DEC-122, 2026-12-28)

What it does and how to run it: [ASR_BENCH.md](ASR_BENCH.md). DEC-108 was the first version, 3-minute excerpts of recordings with one blind label each. This replaces it before it was ever run.

- **Labels in two steps by two companies (DEC-121).** A model that only hears the audio writes names the way they sound, which marks down the engine that got them right. One that also reads the context can make a wrong guess look certain. So Step 1 hears and knows nothing, Step 2 knows and hears nothing, every change is listed, and the report scores engines against both and says when the order flips.
- **Nothing an engine wrote gets near a reference.** The library's transcripts lend the segmenter their times only. A title the app generated came from a transcript, so it counts as one. The model that cleans up dictations, `gemini-3.5-flash-lite`, can't be either step. Checking its name isn't enough: since 2026-12-01 Google answers `gemini-2.5-flash` with it, so what each answer says served it is checked too.
- **Whole days and whole recordings are held out, before anything is labeled.** Clips of one day share names and subjects, so splitting clip by clip would leak. The hub's own vocabulary for cleanup had been learning from every day, so the bench would have graded it on words it had been fed. It now leaves held-out days out, and T3 Code messages sent on them, since many are dictated. The cost: about one day in seven teaches it nothing.
- **Contiguous clips, not spliced ones.** Taking the dead air out and joining the rest would make fuller 30 to 60 s clips and fewer calls, but every join is a sound no microphone made, and `offset_s` would no longer say where a clip is.
- **An edit's reference names the engine it started from,** so that family isn't graded on it (bench invariant 4). Most dictations ran on Cohere, so Cohere has few gold clips.
- **Dictations can outlive the window (DEC-122),** by a setting that is off until chosen and can be turned back. Copies are made at every sweep, not just before expiry, because the Mac app sweeps the vault too and knows nothing of the archive. The app also rewrites `settings.json` without the setting, so it is kept in a file of its own as well. Flipping back never deletes the archive.
- **Deletions are carried over by comparing,** at every sweep, with the tombstones, generations and ledger already there, so a Forget in the Mac app counts without the app knowing about the corpus. What is forgotten is written down first, for a `bench_vault.py` running at the time.
- **Not done:** no LaunchAgent for `queue`, and nothing in the app. Neither step has been tried on the owner's audio; `pilot` comes first.

## 42. The iPhone Keyboard Catches Up with DEC-101 (CBT-176 / DEC-125, 2026-12-29)

The keyboard still had exclusions from before personal builds dropped their privacy limits (section 31).

- **Search boxes and terminal-like fields are ordinary text in personal builds:** the hub hears them, cleanup runs with context, and Training Capture keeps them. "Terminal-like" (autocorrection and capitals off) also describes many web and code editors, so the old rule left real writing as heard. One switch, `KeyboardFieldPolicy.opensSearchAndTerminals`, decides for cleanup, the hub and capture; distribution builds have it off and behave as before.
- **One line there.** A line break in a terminal or a search box is a Return, so every dictation that goes into one, pasted or typed, is flattened to one line, a spoken "new line" included. The cost: a web editor with both off gets one line too.
- **Still as heard, never sent or kept:** secure, password, code, card, login, email, URL and phone fields, and number pads. Cleanup and the hub used to refuse only a card's number and security code; now they refuse its name and expiry as well, in every build. Postal addresses are still cleaned up but not kept, and now go to the hub from the keyboard as they already did from the warm session.
- **Unchanged:** Voice Edit Mode and 中 stay out of search boxes and terminals. A rewrite can hold line breaks, and a terminal's selection is its scrollback.
- **Held, retried and translated dictations are kept,** marked `held`, `retried` or `translated`. They were dropped because nothing says afterwards whether the text was right, but the audio and what the engine heard are as good as any other's. Only `typed` ones get an outcome ([TRAINING_CAPTURE.md](TRAINING_CAPTURE.md#held-retried-and-translated-dictations-dec-125)).

---

## 43. A Mac's Live Transcript Is a Temporary Preview (CBT-179 / DEC-129, 2026-12-29)

Revises DEC-06, under which the live transcript of anything but a call was final: saved under the hub's engine and model, it kept the hub from transcribing the recording. But the live speech detector goes by loudness and can skip quiet speech, which then stayed missing.

- **Every live transcript is marked** (`Transcript.isLivePreview`) and gives way to any transcript of the whole recording by the same engine, whatever the models: in the queue, when saving, and in both directions of sync. A preview never replaces a full transcript. A call's channels still outrank everything mixed (section 39).
- **The hub transcribes the recording as if it had no transcript.** Until then the Mac shows "live preview", and Identify Speakers is off, since its work would be thrown away.
- **No new CloudKit field.** The mark is in the transcript's JSON, and a preview's `Transcript.model` on the server ends in `+preview`, so the two can be compared without opening the file. An older build ignores both, and drops the mark if it re-saves the transcript.
- **Live transcripts saved before this aren't marked** and stay as they are.

---

## 44. Recording from Outside the App, Mac Shortcuts, and Search That Opens at the Words (CBT-175 / DEC-132, 2026-12-29)

- **The iPhone starts and stops a recording from Siri, Shortcuts, the Action Button, Control Center and the Lock Screen.** Start and Toggle are `AudioRecordingIntent`s that open the app and go through the same dispatcher as the Watch's (`QuickCapture`), so capture, limits and crash recovery are the app's own. Stop runs without opening it.
- **A Live Activity runs for as long as the recording does,** with the clock and Stop. It isn't optional: AppIntents crashes the app when an `AudioRecordingIntent` returns while recording without one. So Start and Toggle are `LiveActivityIntent`s too, which lets them start it before the app is in front, and with Live Activities off for Afterword they record and end in an error instead of returning. One left behind by a killed app is taken down at the next launch.
- **`Afterword-iPhoneWidgets` has no entitlements at all, so no App Group** (DEC-111: the App Store Connect key can't bind the group to a new App ID). It never needs the app's data: the control and Stop run in the app, the Lock Screen widget opens `afterword://record`, and the Live Activity is handed its start time. The cost: the control can't show whether a recording is running, so it is a button and not a switch.
- **The Mac has Start, Stop, Toggle, Search Recordings and Get Latest Transcript** in Shortcuts, in personal and distribution builds. They run in the app without bringing it forward, as plain `AppIntent`s.
- **A search result opens at the line that has the words.** The list shows the line and its time; the recording scrolls to it, steps through the others and has Play cued to it. Cueing loads nothing: no audio session, no iCloud download, until Play. When only another engine's transcript has the words, that one is shown.
- **Left out:** Markdown auto-export and free-text transcript editing.
- **Still to check on an iPhone:** the control, the Action Button and the Live Activity while locked.

---

## 45. Typing Bench: Deeper Candidates and Mid-Word Repairs (CBT-177 / DEC-126, 2026-12-29)

CBT-45 decides on Jan 5 whether TapSpanNet-10M is worth building: only if 25-30% of real misses are words the decoder can't reach at all. The audit's 65% (58 of 89) couldn't say. It read the phone's log, which kept three readings and two near misses, so a word further down the decoder's list looked the same as one that wasn't on it.

- **The list is now kept.** In personal builds the phone logs the decoder's best 20 for each finished word (`candidates`). They come from the search space already runs, and no decision changes. The added time at space isn't measured on the phone.
- **`typing-replay.py reach` answers for what is already logged.** It decodes each logged miss again from its taps, with a beam of 1,024 against the keyboard's 48. Which words are on the list depends on the taps and keys alone, so it needs neither a full replay nor the 38M model, and takes under a minute once built. The order within the list leaves out that model and the owner's touch offsets.

**The phone's misses, Dec 14 to 28** (152; 145 decoded again, 7 left out because this build doesn't put the unfolded split keyboard's keys where they were logged):

| Where the word meant stood | Misses | Share |
|---|---|---|
| 1st to 3rd on the whole list | 59 | 40.7% |
| 4th or lower | 0 | 0% |
| **On no list** | **86** | **59.3%** |
| - one or two edits from what was typed | 27 | 18.6% |
| - three or more edits | 31 | 21.4% |
| - a word its word list lacks | 9 | 6.2% |
| - not asked, e.g. one letter typed | 19 | 13.1% |

- **59.3% is over the bar, but not all of it is TapSpanNet's to win.** Three or more edits are seldom a slip of the thumbs; many may be the owner changing the word. Without them it is 37.9%. The clearest case for a tap model, a known word one or two edits away, is 18.6%, under the bar. 15 of the 86 were in the strip all the same.
- **A longer list wouldn't help.** No miss stood 4th or lower. For 50 of the 59 the keyboard's own search had the word near the top and still kept what was typed, which is what the learned keep-or-correct gate (2M parameters or fewer) is for. The other 9 turn up only with the wider beam.
- **How far to trust it:** none of the 86 was among the readings the phone logged. Of all 240 readings logged for misses and wrong fixes, 221 are on the list again; most of the other 19 are capitalised, likely names the phone had learned, which this starts without.

**Mid-word repairs.** The scorecard reads only the letters that stayed, so a slip fixed before space counted as right. A repair is one to three of a word's own letters taken back before its space; more is usually another word, and going back past the space is counted apart. Missed, Wrong fix and Undone are counted as before.

| | Scored | Repaired | Per 100 | Still wrong | Wrong or repaired, per 100 |
|---|---|---|---|---|---|
| Folded | 3,542 | 198 | 5.6 | 7 | 10.5 |
| Unfolded | 472 | 15 | 3.2 | 0 | 10.8 |
| All | 4,014 | 213 | 5.3 | 7 | 10.5 |

**For CBT-45 on Jan 5:** run `score`, `reach` and `run --typing-lm` again on the log as it is then. `run --typing-lm` types every word and holds the build lock for over half an hour, so give it a time of its own. The learned keep-or-correct gate and the check of upstream Hex stay on that list beside TapSpanNet.

---

## 46. Notes Are Plain Files Beside the Recordings (CBT-182 / DEC-145 Option 1A, Phase 1, 2026-12-29)

How they work: [NOTES.md](NOTES.md). The first design (CBT-161, PR #72) was a separate encrypted store with its own keys and archive format. It was closed. Its screens, the owner's own work from `darko-notes`, were carried over.

- **No second storage system.** A note is Markdown and a JSON manifest in a folder, written like a recording: atomic files, a lock, a tombstone. Agents and people can read it with anything, and nothing has to be migrated or unlocked. Private notes come next (Phases 2 and 3, CBT-183), in a folder and CloudKit zones of their own, with the key in iCloud Keychain.
- **The two CloudKit zones already there.** Text and topics in `Library`, attachments in `Audio`, so the iPhone's rule of never fetching files by itself holds without another zone to scope.
- **Nothing is written down about what must be uploaded.** A list of pending notes can disagree with the files after a crash. Comparing each note with the copy iCloud last had can't, and that copy is the common ancestor a merge needs anyway.
- **Two devices changed one note: fields and topics merge, the newer text stays, the older text becomes a second note.** Merging lines of prose makes sentences nobody wrote. Its ID is computed from the two versions, so every device that sees the conflict makes the same second note.
- **The iPhone gets two tabs, not a Notes button in the library.** The record button stays where it was, above the tab bar.
- **Push-to-talk types into the open note and nowhere else in Afterword.** The view asks AppKit which editor has the caret, so a search field or a settings field can't qualify by accident.
- **Dropped:** a CRDT, or version history in Phase 1; one SQLite file (agents couldn't read it, and it can't sync piece by piece); `NSTextView` through `TextEditor` (no checkboxes, links or control over what a dictation inserts).

---

## 47. Private Is a Sealed Copy of the Same Stores (CBT-183 / DEC-145 Option 1A, Phase 2, 2026-12-29)

How it works: [PRIVATE.md](PRIVATE.md).

- **The same repositories, screens and transcription queue as the open library, over sealed files.** A second `AfterwordStore` exists while the section is unlocked and no longer. A separate app-within-the-app would have meant a second player, editor and queue to keep right.
- **A key in iCloud Keychain, and no recovery code.** The owner's devices already share a Keychain, so there is nothing to write down or type. The price is that losing it, and every device with a copy, loses the section. A 24-word code (the closed CBT-161) was turned down in DEC-145.
- **Face ID guards the opening, not the Keychain item.** An item that needs Face ID (`.biometryCurrentSet`) can't be in iCloud Keychain, and would be lost with a new face or finger.
- **Sync never needs the key.** Records are the sealed files, so a locked iPhone and the hub keep up. Only what changed on two devices waits for an unlock.
- **Two more zones instead of more records in the old ones.** The iPhone chooses what it fetches by zone, and deleting or resetting Private in iCloud mustn't touch a recording. What each zone's loss, reset and acknowledgement means is now decided zone by zone (`CloudZone`).
- **Moving is copying and deleting, with a new ID.** Turning a record private in place would leave it readable in iCloud's `Library` zone and in every device's files. A tombstone reaches them all, and invariant 4 stays whole, because an ID that was deleted isn't used again when something is moved back.
- **The two transcription queues take turns, one job each,** so an iPhone still has one model in memory. A private one is only started for what has no transcript.
- **Dictating in Private never leaves the device, also in personal builds.** DEC-101 lets everything else go out, and the section is the one place that is about it not doing so.
- **Dropped:** `VaultCore`, libsodium and BIP39 (CryptoKit does all of it); one encrypted database (it can't sync piece by piece); locking when the app is only covered by Control Center or the app switcher (the picture there is a lock, and a minute's grace is for exactly that).

---

## 48. Recording and Sharing Straight into Private, and Versions of a Note (CBT-187 / DEC-145 Option 1A, Phase 3, 2026-12-29)

How they work: [PRIVATE.md](PRIVATE.md), [NOTES.md](NOTES.md).

- **Sealed as it is recorded, not recorded and then sealed.** A file moved into Private after Stop has been on the disk in the clear for as long as the recording took, and a crash would leave it there. Chunks that are only ever added to the end also keep invariant 1 without a repair step.
- **One key per recording, and the chunk's number as its nonce.** Random nonces would need storing and leave a chance of using one twice. A counter under a key that was never used before leaves none, also after a crash, because a draft is never written to again once its writer is gone. A chunk the disk refused is tried again as the same sealed bytes.
- **The engine tap or nothing.** `AVAudioRecorder` can only write files in the clear, so there is no fallback to it. On a Mac that is a second choice of microphone path for private recordings, and the first for others.
- **Transcribing still opens a temporary copy.** Every engine reads a file, and hours of sound don't fit in an iPhone's memory. The copy is in the section's own folder, which is deleted as it locks. Rewriting four engines to read from memory wasn't worth what that closes.
- **The share sheet seals to a public key.** Giving the extension the Private key, or its Keychain group, would let a second program open the section without asking who is there. Leaving shares in the clear until the next unlock would be worse. HPKE is in CryptoKit.
- **A note's versions are one small file beside it.** Whole texts, thinned by age, instead of a chain of differences: one damaged link would lose everything after it, and 1 MB of prose is a lot of prose. They travel with the note's own record, so there is no fifth zone and no new record to keep in step.
- **Dropped:** a version per save (thousands, all alike); versions of topics and fields; recording calls into Private (two more plaintext paths to close for a case nobody has asked for).

## 49. A Voiceprint Says Who Is Me, Only When It Is Sure (CBT-199 / DEC-153, 2026-12-30)

**Tag My Voice as Me** (Settings, Audio Enhancement & Speakers) is off until it is turned on, per device.

- **The models that tell speakers apart also tell who is Me.** Diarizing already leaves each speaker's average WeSpeaker embedding (256 numbers, compared at length 1), so a match costs no model and no second pass.
- **Three conditions, all of them:** a similarity of at least 0.45, a lead of at least 0.10 over the next speaker, and at least 3 turns. A recording of one speaker has no lead to measure. Anything else stays "Speaker 1" for the user. CBT-191 measured 96.5% recall against 1.5% false matches at 0.45.
- **An ordinary name, dated 1970.** Me goes into `speakerNames` over the raw label, so the chips edit it, exports show it and older builds understand it. Its time in `speakerNamesModifiedAt` is older than any edit, so a name or reset by the user wins every sync merge. It is never given where the user has named that speaker or Me or fixed up segments, and identifying speakers again drops it.
- **Calls are left alone.** The left channel is Me. The voiceprint isn't even compared there.
- **Learned on the device, from what is known to be the owner:** their channel of calls and speakers they named Me themselves (never one the voiceprint named), and in personal builds the dictations Training Capture keeps, as many from each device. Clips that sound like someone else are left out. Never from Private, though a recording in there can be tagged while the section is open.
- **`OwnerVoiceprint.json` stays here:** out of backups, never synced, no audio in it. Turning the setting off deletes it.
- **Dropped:** syncing the voiceprint (each device can learn it), a "read this aloud" screen (the voice is already there), and tagging older transcripts in bulk (Identify Speakers does one).

---

## 50. Cohere 2B Leans Towards the Owner's Words in Dictations, Not in Recordings (CBT-202 / DEC-156, 2026-12-30)

- **A search over the text, not a prompt.** Cohere takes no vocabulary. `VocabularyBiasTrie` holds the personal dictionary's words and, in personal builds, the hub's learned ones as the tokens Cohere writes them with. Each token that goes on with a term earns β; a term that isn't finished gives it all back. It takes four hypotheses (`VocabularyBeamSearch`), because the first token of "Bibigon" is an unlikely one: by itself, greedy decoding never gets to the second.
- **The plain text always stays in the race.** One of the four is what the greedy decoder would write, and another wins only with more of a term in it. Without that rule the search also reworded clips with no term in them: 5 of 121 clean dictations got worse, 2 with it. The beam that §14's shootout dropped had no terms.
- **β is 2.5, never above 3.** Measured on an M5 Max with the installed Q8/Q4 weights and the owner's 60 words plus the hub's 80:

| | Greedy | β 2.5 | β 3.0 |
| --- | --- | --- | --- |
| CBT-189's dictations with a missed term: recovered | 0/35 | **28/35** | 28/35 |
| their word error rate | 16.47% | **13.72%** | 14.17% |
| CBT-189's clean dictations made worse | – | 0/35 | 0/35 |
| 121 other clean dictations made worse | – | 2 | 2 |
| Decoding, p50 / p95, clean dictations | 28 / 44 ms | 55 / 92 ms | 55 / 90 ms |
| the same, dictations with a missed term (longer) | 60 / 120 ms | 147 / 310 ms | 147 / 307 ms |

  At 3.0 a spelled-out "B-I-B-I-G-O-N" became "Bibigon, Bibigon". The two made worse are "DGE" → "DJI" and "WNBA" → "W NBA".
- **Ordinary dictations gain too.** 300 at random with checked transcripts: 34 terms recovered and none lost, 31 clips better and 3 worse, word errors 10.66% → 10.02%, decoding 42 / 107 → 75 / 208 ms (p50 / p95).
- **Not in recordings.** In 160 minutes from 14 library recordings it recovered nothing and put in 7 terms nobody said ("host" → "Hogwarts", "we made" → "emails"). Other people's talk, further from the microphone, leaves the model unsure enough for the bonus to decide. The library queue, live transcripts and the nightly reference transcripts stay greedy, and so does Nano, which wasn't measured.
- **Private hears nothing of the hub's.** A dictation into the Private section leans towards the personal dictionary only, also when the section comes up halfway.
- **The rows share their caches.** Each hypothesis writes its keys into its own slot, and a table names the slot that holds each earlier position. When hypotheses fork or change places only the table changes, so nothing is copied or overwritten.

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
