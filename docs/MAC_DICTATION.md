# Mac Dictation (v2.1 Push-to-Talk) — Architecture, Phases, and Gates

System-wide push-to-talk on the Mac: hold **Right Option** (default) in any text field, speak,
release, and the text is inserted where the cursor is. It is the Mac half of replacing Aqua Voice,
Hex, and Superwhisper ([V2_DICTATION_ROADMAP.md](V2_DICTATION_ROADMAP.md)).

## Invariants (dictation-specific, on top of the five in AGENTS.md)

- **Dictation audio is ephemeral.** It lives in memory only: never written to disk, never in the
  recordings library, never in CloudKit. The history is local, text-only, and pruned.
- **No silent engine fallback.** An explicitly chosen engine whose model isn't installed is an
  error in the HUD, never a different engine. The dictation model store never downloads and never
  deletes; Settings → Transcription manages models, and Remove unloads dictation's copy first.
- **Never into a secure field.** Text bound for a password field is not inserted and not recorded.
- **Never into the wrong place.** If focus changes between release and insertion, the text is kept
  for **Paste Last** (⌃⌥⌘V) instead of being typed elsewhere.
- **One hotkey owner per Mac.** `flock` on `~/Library/Application Support/Afterword/Dictation/hotkey.lock`;
  a second running Afterword (e.g. a Debug build beside `/Applications/Afterword.app`) shows
  "Dictation is owned by another running Afterword" instead of double-pasting.
- **Never presses Return, never appends a newline.** Terminals get newlines flattened to spaces —
  a safety rule that holds even with per-app styles off, and for Paste Last into a terminal too.
- **Only the owner writes.** History and latency stats are written only by the copy holding the
  hotkey lock; a copy that takes over re-reads them first, and the old owner hands over only after
  its pending writes land. Turning dictation off (or losing ownership) voids every dictation still
  finishing: it can no longer insert or save.
- **Models are released, not yanked.** Settings → Remove asks dictation to release the model first
  and is refused while a dictation session is using it.

## Pipeline

```
Right Option down ─► PushToTalkMachine ─► startCapture
                                           ├─ MacDictationAudioCapture.begin(sink:)   (mic → 16 kHz mono Float32, in memory)
                                           ├─ MacDictationTranscriber.beginSession()  (dedicated warm engine; sink buffers until it attaches)
                                           └─ MacTextInserter.currentTarget()          (key-down target: app, element, text around the cursor)
   …speaking… Parakeet sessions decode closed phrases in the background (partials → HUD)
Right Option up ───► finishCapture
                      ├─ adaptive tail (0–250 ms), mic stops (engine stops unless Keep Warm)
                      ├─ session.finish()          (Parakeet: decode only the open phrase, join)
                      ├─ DictationPipeline.process  (per-app profile → DictationFormatter → cleanup slot (no-op in v2.1) → newline flattening → insertionText)
                      ├─ focus re-check             (same app + same AX element as at release, not secure)
                      └─ MacTextInserter.insert     (verified AX insertion, else pasteboard → ⌘V → restore)
                    ─► history (text only) + DictationStageTimings + rolling p50/p95
```

All stage times are `ProcessInfo.systemUptime` in `DictationStageTimings` (key-down, key-up,
capture end, ASR start/end, format end, cleanup end, insert end), stored on each history entry and
logged as a one-line summary (never the text).

## Code Map

| Area | File | Notes |
| --- | --- | --- |
| State machine | `Packages/AfterwordCore/.../Dictation/PushToTalk/PushToTalkMachine.swift` | Hold vs tap-latch, chords, Escape, Hold Space to Mute. Pure, unit-tested. |
| Preferences | `.../PushToTalk/MacDictationPreferences.swift` | One tolerant JSON blob in `UserDefaults` (`afterword.mac.dictation.preferences`). |
| Pipeline + profiles | `.../PushToTalk/DictationPipeline.swift` | `DictationAppProfile` options (style, period, newline flattening) — never new `DictationStyle` cases (the iPhone keyboard persists and cycles those). |
| Timings + stats | `.../PushToTalk/DictationLatency.swift` | Proof gate: p95 release→insert < 300 ms (utterances ≤ 30 s, ≥ 20 samples). |
| History | `.../PushToTalk/DictationHistory.swift` | `Dictation/History.json`, 0600, excluded from backup, pruned by age/count. |
| Sample buffer | `.../PushToTalk/DictationSampleBuffer.swift` | In-memory accumulator, level metering, short-clip padding. |
| Controller | `App/Mac/Dictation/MacDictationController.swift` | Orchestration, ownership lock, permissions polling, Paste Last, history/latency persistence. |
| Microphone | `App/Mac/Dictation/MacDictationAudioCapture.swift` | Start-on-press (prepared engine); Keep Warm option; built-in mic when output is Bluetooth; DEBUG fixture source (`AFTERWORD_DICTATION_FIXTURE`). |
| Engine | `App/Mac/Dictation/MacDictationTranscriber.swift` | Own `ParakeetModelStore`/`AsrManager` and `CohereModelStore` (never queued behind library jobs); Parakeet phrase decoding; live Metal 4 GPU (or Core ML fallback) Cohere 2B / Nano with key-down GPU clock wake; Apple Speech streaming `SpeechAnalyzer`. |
| Hotkey | `App/Mac/Dictation/MacHotkeyMonitor.swift` | Active session `CGEventTap`; swallows only Space/Escape while dictating; re-enables on tap timeout. |
| Insertion | `App/Mac/Dictation/MacTextInserter.swift` | Off-main AX with messaging timeouts; verified AX insert outside a deny list; transient/concealed pasteboard with full restore. |
| Permissions | `App/Mac/Dictation/MacDictationPermissions.swift` | Accessibility (one prompt), Secure Event Input detection, Settings deep links. |
| Paste Last | `App/Mac/Dictation/MacGlobalShortcut.swift` | Carbon hot key ⌃⌥⌘V. |
| UI | `App/Mac/Dictation/MacDictationHUD.swift`, `MacDictationSettingsView.swift`, `App/Mac/MacSettingsView.swift`, `App/Mac/MacMenuBarView.swift` | Non-activating HUD pill; Settings → Dictation; menu bar status + Start/Stop + Paste Last. |

## Decisions

- **Start-on-press, not always-on.** The engine is built and `prepare()`d ahead of time and started
  on the key press; samples captured before the recognition session attaches are buffered, so the
  first word isn't lost. An always-running microphone would keep the menu-bar mic indicator on and
  hold Bluetooth headsets in their low-quality hands-free profile. **Keep microphone warm** is an
  option (with a ~200 ms pre-roll) for users who prefer instant start.
- **Built-in mic with Bluetooth output (default on).** Recording from AirPods drops their playback to
  the hands-free profile and costs most of a second; when the output is Bluetooth, dictation records
  from the built-in microphone.
- **Phrase decoding for Parakeet.** FluidAudio pads any clip up to 15 s to a full window, and longer
  clips run several windows. Decoding closed phrases while the user is still talking bounds the work
  after release to one window regardless of utterance length, and gives the HUD a live preview.
- **Adaptive tail.** At release, stop immediately if the last ~100 ms are already quiet, otherwise
  record until ~120 ms of quiet, capped at the preference (250 ms default).
- **Accessibility is the only prompt.** The active event tap (needed to swallow Space while muting),
  synthetic ⌘V, and AX insertion all need Accessibility. macOS ties the grant to the code signature:
  the unsigned `CODE_SIGNING_ALLOWED=NO` build type-checks but can't hold it, and re-signing with a
  different identity resets it. End-to-end checks run the signed app.
- **Per-app profiles.** Built-in defaults: AI prompt boxes (T3 Code, Claude, Codex) and terminals
  get Clean with no forced final period (terminals also on one line); chat apps Casual; Mail
  Polished. User overrides win.

## Phases and Gates

### Phase 1 — v2.1 push-to-talk (this build). Done when **G1** passes; every line must be rerunnable.

- **Latency.** Fixture bench (`--verify-dictation`, DEBUG; *component* latency: release → adaptive
  tail → recognition → pipeline → paste payload written and ⌘V built, transcripts never logged,
  an empty result fails) over 2 s, 8 s, 15 s and 30 s clips
  generated with `say` in a few voices, ≥ 30 runs each, idle and with a library transcription
  running on the same Mac (this M5 Max is the daily machine; contention is normal). Report key-up →
  paste-posted and capture-end → paste-posted. **Pass:** p95 key-up → paste-posted < 300 ms for all
  four clips when idle. Under contention, report; if it misses, first try loading the dictation
  instance on CPU+GPU compute units so it doesn't share the Neural Engine with the library job.
- **Insertion matrix.** T3 Code, Claude desktop, ChatGPT/Codex, Chrome (a textarea, Google Docs, and
  Chrome Remote Desktop until `Darko Viewer` replaces it), Safari, Terminal (local + SSH) with a TUI
  agent, Xcode, Notes, Mail, Messages: text lands exactly once, no stray space or newline, every
  pasteboard type restored, nothing inserted into (or recorded for) a secure field.
- **Robustness.** Works with the library window closed; after sleep/wake; after a tap timeout;
  after an input device appears or disappears mid-session; Secure Input is reported, not silent;
  two running copies yield one hotkey owner; Right Option still types its normal chords; 100 rapid
  press/cancel cycles leave no stuck microphone; with Keep Warm off the mic indicator clears after
  each dictation.
- **Invariants.** No audio file is created anywhere during the bench; nothing reaches CloudKit; an
  explicitly chosen engine that isn't installed is an error in the HUD, never a different engine.
- **Tests and builds.** Core tests green; the four builds warning-free.

### Phase 2 — coding accuracy (what actually replaces Aqua Voice for prompts)

1. Mac dictionary editor on `DictationVocabulary`, plus additive Codable options on
   `DictationFormatter.Options` for prompt targets: code symbols ("dash dash verbose", "main dot
   swift", "docs slash decisions dot md", underscore, casing commands like "camel case foo bar"),
   keep-lowercase terms, single line, no forced final period. Watch pass ordering against
   replacements (`wordRegex` refuses matches inside tokens containing `@ . / + - _`), that
   `restoringTermSpellings` skips all-lowercase terms (so `kubectl` gets capitalized at a sentence
   start unless a profile opts out), that `insertionText`'s `isWord` path can lowercase a
   code-shaped first token (protect dictionary terms, camelCase, snake_case, flags), and that
   `maxHints` is 100 (project symbols need their own budget).
2. FluidAudio `VocabularyBoostingSession` fed from the recognition context's terms (dictation
   thresholds per its doc comment: cbw 0, minSimilarity 0.7), skipped when the dictionary is empty;
   the CTC model is a separate explicit download.
3. Pinned project folders producing a bounded, gitignore-aware list of file and type names with its
   own cap; only multi-part identifiers apply automatically.
4. CloudKit sync of dictionary and profiles as per-entry records with tombstones, in the `Library`
   zone only, written into the iPhone App Group preferences through the existing targeted mutations.

**G2:** on a fixed fixture set of coding prompts, dictionary and project terms come out exact at a
stated rate against the Phase 1 baseline, zero wrong replacements on a prose control set, and G1
latency still holds.

### Phase 3 — context

Read text near the cursor and on-screen names during capture (never after release), behind its own
opt-in, blocked for secure fields and deny-listed apps.

### Phase 4 — cleanup and Edit Mode

Fill the cleanup slot (Foundation Models, then MLX, then opt-in text-only cloud) and Select-to-Rewrite
Edit Mode. Cleanup stays off by default for prompt targets.

### Phase 5 — polish & live transcription

Live preview & live recording transcription via a shared `AfterwordCore` adaptive-VAD state machine
(30 ms RMS VAD with cold-start floor guard, 500 ms pre-roll, serial `0.3 s` non-timestamped rolling
partials, `1.0 s` pause commits keeping trailing silence, forced word-boundary commits with `2.0 s`
holdback — `15 s` cap for `Cohere 2.0 Nano` and `20 s` for `Cohere 2.0 (2B)` / general engines — and
`continuing`-sentence decapitalization, driving Parakeet / Fluid Speech Pro or Metal 4 GPU
`Cohere 2.0 (2B)` / `Cohere 2.0 Nano` with automatic 8-bit Core ML fallback; full parameters in
[DECISIONS.md](DECISIONS.md#9-native-metal-4-gpu-backend-for-cohere-transcribe-2-2b--20-nano-evaluated--shipped-2026-12-08)),
`afterword dictation last` in the CLI, optional press-Return-after-insert per profile, and an inline
multi-engine transcript diff view in the Mac library (`tx-<uuid>-<engine>`).

**Out until decided otherwise:** any new `DictationStyle` case; iPhone or Watch changes beyond
dictionary sync; noise cleaning in the dictation path; auto-submit by default; any cloud call before
Phase 4.

## Running the Checks

```bash
# Core tests
cd Packages/AfterwordCore && swift test

# Debug Mac build, then the latency bench (no mic, no insertion, nothing in the library)
xcodebuild -project Afterword.xcodeproj -scheme Afterword-Mac -destination 'platform=macOS,arch=arm64' CODE_SIGNING_ALLOWED=NO build
say -v Samantha -o /tmp/dictation-8s.aiff "…" && afconvert -f WAVE -d LEI16@16000 -c 1 /tmp/dictation-8s.aiff /tmp/dictation-8s.wav
<Debug app>/Contents/MacOS/Afterword --verify-dictation /tmp/dictation-8s.wav --runs 30

# Phase 2 coding-accuracy gate (G2), Cohere 2 / Nano, and Phase 4 cleanup verifiers
scripts/dictation-g2-bench.sh <Debug app>/Contents/MacOS/Afterword-Mac
<Debug app>/Contents/MacOS/Afterword-Mac --seed-demo -ApplePersistenceIgnoreState YES --verify-cohere <audio> --cohere-variant both --with-diarize
<Debug app>/Contents/MacOS/Afterword-Mac --seed-demo -ApplePersistenceIgnoreState YES --verify-cleanup

# Cross-app matrix (signed Debug build with Accessibility): the microphone reads a fixture, and
# the helper makes Afterword press its own hotkey (real HID events through the event tap)
open -n --env AFTERWORD_DICTATION_FIXTURE=/tmp/afterword-dictation-fixtures/dictation-02s-samantha.wav <signed Debug>/Afterword-Mac.app
swift scripts/dictation-matrix.swift clipboard-set
swift scripts/dictation-matrix.swift trigger 2900
swift scripts/dictation-matrix.swift clipboard-check

# Robustness checks without Accessibility (signed Debug, AFTERWORD_DICTATION_DEBUG_HOOKS=1):
swift scripts/dictation-matrix.swift command cycle count=100 holdMs=40   # then:
swift scripts/dictation-mic-probe.swift <Afterword pid>                    # input must be stopped
swift scripts/dictation-matrix.swift command set parakeetVariant=parakeet-ultra   # not installed → HUD error
swift scripts/dictation-matrix.swift secure-input 6                       # logged on/off
swift scripts/dictation-matrix.swift lock-hold 20                         # Afterword waits, then takes over
```
Production end-to-end latency (focus check and real ⌘V post included) is recorded per dictation in
the app's stage timings and summarized in Settings → Dictation → Performance.
