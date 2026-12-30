# Mac Dictation (v2.1 Push-to-Talk) — Architecture, Phases, and Gates

**Status:** Phases 1, 2, 4, and 5 are shipped and hardware-verified on Mac Studio (`Mac17,14`) and M5 Hub (`Mac17,7`); see [Mac Studio Hardware Verification](#mac-studio-hardware-verification-2026-12-08) below.

System-wide push-to-talk on the Mac: hold **Right Option** (default) in any text field, speak,
release, and the text is inserted where the cursor is. It is the Mac half of replacing Aqua Voice,
Hex, and Superwhisper; the iPhone half is `Afterword-Keyboard`
([UPSTREAM.md](../Packages/AfterwordKeyboardKit/UPSTREAM.md), [DECISIONS.md](DECISIONS.md) sections 10 to 15).

### DJI Mic Mini on USB (personal Mac build)

Tap the clip-on’s link button once, pause for a second and speak. Tap once to stop and
leave a draft, or double-tap to stop and send to the same T3 chat. The first stop tap ends
recording immediately. Space the presses about half a second apart. The receiver sometimes
drops rapid clicks. After a pause, double-tap to send a visible T3 draft or triple-tap
for the focused editor's Undo. Undo cannot recall a sent message.

The first-generation Mic Mini reports clicks over USB. Holding its link button for two seconds
starts pairing. For hold-to-send with any microphone, **Settings → Dictation → Shortcut → Hold
Hotkey to Send in T3 Tabs** is on by default in personal builds. With Hold or Tap selected, hold
the keyboard hotkey in a focused T3 Tabs chat composer and release to send. A quick tap starts
hands-free dictation and the next tap leaves a draft. Search boxes, terminals, embedded browsers,
and apps outside T3 stay ordinary dictation.

A send after dictating requires the original T3 editor, chat, draft and caret, then the
exact dictated insertion. Afterword never presses Return. The clip-on uses paste in other
apps so one Undo can remove the phrase. No separate button helper or remapping is needed.

## Invariants (dictation-specific, on top of the five in AGENTS.md)

- **Dictation audio is ephemeral.** It lives in memory only: never written to disk, never in the
  recordings library, never in CloudKit. The history is local, text-only, and pruned.
  *Personal-build exceptions* (compiled out of every distributed build,
  [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md)): with Settings › Dictation › Training on, as it is by
  default, push-to-talk dictations are kept in the local `TrainingVault` for the chosen window
  (default 21 days) and then deleted. A Mac using an engine other than Cohere 2B streams eligible Automatic
  dictations, T3 Tabs' over the shared-speech socket included, to the paired hub, which transcribes them in memory.
  A paired Rabbit R1 can speak instead of the Mac's microphone ([HANDHELD_MICROPHONE.md](HANDHELD_MICROPHONE.md)).
- **No silent engine fallback.** An explicitly chosen engine whose model isn't installed is an
  error in the HUD, never a different engine. The dictation model store never downloads and never
  deletes; Settings → Transcription manages models, and Remove unloads dictation's copy first.
  Cleanup is different by design: if its engine fails or is late, the formatter's text goes in.
- **CloudKit gets small records only:** the dictionary, replacements, app profiles, project
  symbols and the shared cleanup settings, in the `Library` zone. Nothing that makes an iPhone download audio.
- **Never into a secure field.** Text bound for a password field is not inserted and not recorded.
- **Never into the wrong place.** If focus changes between release and insertion, the text is kept
  for **Paste Last** (⌃⌥⌘V) instead of being typed elsewhere.
- **Of Afterword's own windows, only the note being edited.** Its title or text takes the dictation directly
  ([NOTES.md](NOTES.md#dictating-on-the-mac)); settings, search and every other field keep it for Paste Last.
- **Private stays on this Mac.** A dictation started, or let go, on a page of the Private section is private for good
  (`Dictation.isPrivate`, `MacDictationPreferences.onThisDeviceOnly`): on-device engine and cleanup only, no hub, no
  context read or passed on, and nothing in the history, Training Capture or diagnostics. Edit Mode over a selection and
  a custom mode set to a cloud model say "Not available in Private". Paste Last has it until the section locks
  (`forgetPrivateDictation`). One started elsewhere is no longer sent to the hub once the section comes to the front, and is
  private too, wherever it is let go.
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
- **The Keychain never blocks the app (CBT-92).** BYOK cleanup keys are read and written only on
  `MacKeychainKeyCache`'s own queue and kept in memory. A Keychain prompt (an item another tool
  created, a locked keychain) waits there, never on the main thread: push-to-talk, the T3 mic
  socket and the menu bar keep working, and until the prompt is answered dictations use the local
  cleanup fallback. iCloud Keychain's keys never prompt: they have a queue of their own and are read
  again as each dictation starts, so a key replaced on another device is used at once (CBT-136).

## Pipeline

```
Right Option down ─► PushToTalkMachine ─► startCapture
                                           ├─ MacDictationAudioCapture.start(sink:)   (first: mic → 16 kHz mono Float32, in memory)
                                           ├─ MacDictationTranscriber.beginSession()  (dedicated warm engine; sink buffers until it attaches)
                                           ├─ MacTextInserter.currentTarget()          (key-down target: app, element, text around the cursor)
                                           └─ HubStreamingSession                     (stream eligible dictations as 16 kHz PCM while you speak in personal builds)
   …speaking… full windows are decoded as they fill (DictationWindowSession); a separate live preview feeds the HUD only.
Right Option up ───► finishCapture
                      ├─ adaptive tail (0–250 ms), mic stops (unless Keep Warm)
                      ├─ session.finish() races hub finish  (join the local decode windows while the hub receives the last PCM and optional cleanup request)
                      ├─ DictationPipeline.process           (use the hub's prepared text or apply the per-app formatter and remaining cleanup, then flatten newlines as required)
                      ├─ focus re-check             (same app + same AX element as at release, not secure)
                      └─ MacTextInserter.insert     (verified AX insertion, else pasteboard → ⌘V → restore)
                    ─► history (text only) + DictationStageTimings + rolling p50/p95
```

The hub wait is up to 350 ms for transcription alone and 1.2 s when the hub can also run cloud
cleanup. The local recognizer has the whole clip and takes over when the stream fails or the
hub misses its deadline. Verbatim and explicitly selected engines stay on-device, and Edit Mode
cleanup runs on the Mac. See [TRAINING_CAPTURE.md](TRAINING_CAPTURE.md) for the full routing rules.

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
| Recognition session | `.../PushToTalk/DictationWindowSession.swift`, `DictationRoomLevel.swift` | Decodes everything captured: complete windows as they fill, the open one at release. The HUD's preview is a separate `LiveTranscriptionSession`. The room's noise floor ends the release tail. Unit-tested. |
| Controller | `App/Mac/Dictation/MacDictationController.swift` | Orchestration, ownership lock, permissions polling, Paste Last, history/latency persistence. |
| Microphone | `App/Mac/Dictation/MacDictationAudioCapture.swift` | Start-on-press on one microphone opened by device (HAL unit, about 10 ms buffers); Keep Warm option; built-in mic when the default input is Bluetooth; DEBUG fixture source (`AFTERWORD_DICTATION_FIXTURE`). |
| Handheld microphone | `App/Mac/Dictation/MacHandheldReceiver.swift` | Personal builds: a paired Rabbit R1's audio over local TLS or the tailnet, as a dictation or a library note ([HANDHELD_MICROPHONE.md](HANDHELD_MICROPHONE.md)). |
| Engine | `App/Mac/Dictation/MacDictationTranscriber.swift` | Dedicated model stores for Parakeet and Cohere 2B / Nano. Both use complete windows for final text. Cohere runs on Metal 4 with a key-down GPU wake, and 2B leans towards the owner's words (below). Apple Speech streams through `SpeechAnalyzer`. |
| Hotkey | `App/Mac/Dictation/MacHotkeyMonitor.swift` | Active session `CGEventTap`; swallows only Space/Escape while dictating; re-enables on tap timeout. |
| Insertion | `App/Mac/Dictation/MacTextInserter.swift` | Off-main AX with messaging timeouts; verified AX insert outside a deny list; transient/concealed pasteboard with full restore. |
| Permissions | `App/Mac/Dictation/MacDictationPermissions.swift` | Accessibility (one prompt), Secure Event Input detection, Settings deep links. |
| Paste Last | `App/Mac/Dictation/MacGlobalShortcut.swift` | Carbon hot key ⌃⌥⌘V. |
| UI | `App/Mac/Dictation/MacDictationHUD.swift`, `MacDictationSettingsView.swift`, `App/Mac/MacSettingsView.swift`, `App/Mac/MacMenuBarView.swift` | Non-activating HUD pill; Settings → Dictation; menu bar status + Start/Stop + Paste Last. |

## Decisions

- **Start-on-press, not always-on.** The microphone is opened ahead of time and started by the key
  press before anything else happens (the permission's last known answer is used, and the pill is
  built at launch); samples captured before the recognition session attaches are buffered, so the
  first word isn't lost. An always-running microphone would keep the menu-bar mic indicator on and
  hold Bluetooth headsets in their low-quality hands-free profile. Keeping the microphone warm is
  automatic (CBT-86): only when its cold starts are slow (median press-to-first-audio over 300 ms
  across the last few dictations) and it isn't a Bluetooth headset.
- **Automatic microphone.** When the default input is a Bluetooth headset, push-to-talk prefers
  the Mac's built-in microphone. Otherwise it keeps the dedicated USB microphone policy (CBT-80),
  including on a Mac Studio without a built-in mic. Every microphone is opened directly
  (`MacDictationMicrophone`), never through `AVAudioEngine`: that opens the default input first and
  wakes the Bluetooth call profile, delivers 100 ms buffers, and crashed when freed (CBT-88). An
  unplugged microphone ends the dictation with what was said; a changed sample rate reopens it and
  recording goes on. Other apps keep their system default.
- **Complete dictations.** Cohere 2B and Nano decode 30-second windows and Parakeet decodes
  15-second windows. Adjacent windows overlap by two seconds. Each full window is decoded while
  the user speaks, leaving at most one incomplete window at release. Only the −60 dBFS peak
  check can discard a silent window.
- **Cohere 2B leans towards the owner's words** (CBT-202, [DECISIONS.md §50](DECISIONS.md)). Its final text is decoded with
  four hypotheses that earn a bonus for the personal dictionary's words and, in personal builds, what the hub has learned
  (never in the Private section). With no usable words it is the plain greedy decoder. The HUD's preview, Nano and library
  recordings always are.
- **The preview never becomes the text.** While the user speaks, the audio is also decoded every 0.3
  s of speech (0.8 s on Parakeet) for the HUD, only when nothing else is decoding. Using the newest
  preview as the text (key release → paste p50 87.5 → 43.5 ms) was withdrawn before it reached any
  device: with a quiet microphone it left out soft last words, and once made safe it was slower than
  decoding at release on 15 to 30 s dictations.
- **Adaptive tail.** The release threshold tracks the recording's noise floor plus 8 dB, capped
  at −30 dBFS. Stop if the last 100 ms are already quiet. Otherwise wait for about 120 ms of
  quiet, with a default cap of 250 ms and time to drain the last microphone buffer.
- **Accessibility is the only prompt.** The active event tap (needed to swallow Space while muting),
  synthetic ⌘V, and AX insertion all need Accessibility. macOS ties the grant to the code signature:
  the unsigned `CODE_SIGNING_ALLOWED=NO` build type-checks but can't hold it, and re-signing with a
  different identity resets it. End-to-end checks run the signed app.
- **Per-app profiles.** Built-in defaults: AI prompt boxes (T3 Code, Claude, Codex) and terminals
  get Clean with no forced final period (terminals also on one line); chat apps Casual; Mail
  Polished. User overrides win.

## Phases and Gates

### Phase 1 — v2.1 push-to-talk (shipped & G1-verified). Every line remains rerunnable.

- **Latency.** Fixture bench (`--verify-dictation`, DEBUG; *component* latency: release → adaptive
  tail → recognition → pipeline → paste payload written and ⌘V built, transcripts never logged,
  an empty result fails) over 2 s, 8 s, 15 s and 30 s clips
  generated with `say` in a few voices, idle (daily desktop: Mac Studio `Mac17,14` with
  `autoTranscribeOnThisMac = false`; the M5 Max MacBook Pro `Mac17,7` runs as the always-on
  background transcription hub with `autoTranscribeOnThisMac = true`) and optionally `--contend`.
  Report key-up → paste-posted and capture-end → paste-posted. **Pass:** p95 key-up → paste-posted
  < 300 ms for all four clips when idle. Under contention, report; if it misses, first try loading
  the dictation instance on CPU+GPU compute units so it doesn't share the Neural Engine with the
  library job.
- **Insertion matrix.** T3 Code, Claude desktop, ChatGPT/Codex, Chrome (textarea and Chrome Remote
  Desktop), `Darko Viewer` (`com.kmedved.darko-display.viewer`), Safari, Terminal (local + SSH) with
  a TUI agent, Xcode, Notes, Mail, Messages: text lands exactly once, no stray space or newline,
  every pasteboard type restored, nothing inserted into (or recorded for) a secure field.
  - **Remote desktop viewers** (`Darko Viewer`, Apple Screen Sharing, Windows App / VNC, and browser
    tabs titled `"Remote Desktop"`): `MacTextInserter` omits `org.nspasteboard.*` privacy markers
    (which remote clipboard sync engines such as `Darko Viewer`'s `ClipboardSync.mayShare` drop),
    waits `520 ms` so one remote clipboard poll transmits the dictated string before posting ⌘V,
    tolerates bidirectional/Universal Clipboard plain-text echo on `changeCount` while verifying no
    newer rich clipboard types (RTF/HTML/images/files) arrived before restoring after `600 ms`.
    Paste Last (`⌃⌥⌘V`) reads browser window titles so remote-desktop tabs use the same sync
    profile. Note: because remote viewers require omitting transient/concealed pasteboard markers,
    clipboard-history apps and Universal Clipboard will record dictations sent through remote
    viewers. Local apps keep all `org.nspasteboard.*` markers and pay zero pre-paste delay.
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
   keep-lowercase terms, single line, no forced final period, and shared `SoundAlikeSpelling`
   phonetic dictionary matching (names, products, and distinctive `>= 6`-letter lowercase technical
   terms in prompt mode with zero prose false positives). Watch pass ordering against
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

New profiles use Automatic, in every app ([DECISIONS.md §31](DECISIONS.md)): Gemini 3.5 Flash-Lite
with minimal thinking, or the next provider with a key (OpenAI, then Claude) when that one has none
or refuses. A cloud provider gets the dictation's text and up to 80 personal dictionary words, plus
the active custom mode's instructions and, in Edit Mode, the selection. Unless "Send context" is off
it also gets the app and window names, 1,000 characters on each side of the cursor, the last five
minutes' dictations, up to 80 project identifiers and, in personal builds, the hub's phrases, learned
terms, active T3 Code threads and the newest messages of the one the owner last wrote in; up to 600
characters on screen around a field that holds fewer than 200 itself; and up to 400 characters copied
in the last five minutes, unless they look like a password, key or code. Never audio. Offline, without a working key, or when the provider is down,
Automatic uses Apple Foundation Models when available and otherwise keeps the local formatter's
text. Password managers, secure fields and search fields are left alone, and a terminal's text goes
on one line after cleanup. Saved choices take precedence.

Select-to-Rewrite Edit Mode is **off by default** (`editModeEnabled = false`, opt-in in
Settings → Dictation) and blocked in terminals so
selecting text and speaking replaces it literally unless explicitly opted in. After an applied LLM
cleanup (outside Edit Mode and `.verbatim`), Personal Dictionary terms, synced project symbols, and
`SoundAlikeSpelling` are re-applied so the model cannot undo exact spellings.

### Phase 5 — polish & live transcription

Live preview & live recording transcription via a shared `AfterwordCore` adaptive-VAD state machine
(30 ms RMS VAD with cold-start floor guard, 500 ms pre-roll, serial `0.3 s` non-timestamped rolling
partials, `1.0 s` pause commits keeping trailing silence, forced word-boundary commits with `2.0 s`
holdback — `15 s` cap for `Cohere 2.0 Nano` and `20 s` for `Cohere 2.0 (2B)` / general engines — and
`continuing`-sentence decapitalization, driving Parakeet / Fluid Speech Pro or Metal 4 GPU
`Cohere 2.0 (2B)` / `Cohere 2.0 Nano`; full parameters in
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
AFTERWORD_DICTATION_FIXTURE=/tmp/dictation-8s.wav <Debug app>/Contents/MacOS/Afterword-Mac --seed-demo -ApplePersistenceIgnoreState YES --verify-dictation /tmp/dictation-8s.wav --runs 30
# The same over 2, 8, 15 and 30 s in three voices (gate G1)
scripts/dictation-fixtures.sh && scripts/dictation-bench.sh <Debug app>/Contents/MacOS/Afterword-Mac 10 [--contend]

# Phase 2 coding-accuracy gate (G2), Cohere on a suite with speakers (docs/ASR_BENCH.md), and Phase 4 cleanup
scripts/dictation-g2-bench.sh <Debug app>/Contents/MacOS/Afterword-Mac
python3 -I scripts/asr-bench/run.py --app <Debug -O app>/Contents/MacOS/Afterword-Mac --suite notsofar1-eval-sc --engine cohere-2b --diarize
<Debug app>/Contents/MacOS/Afterword-Mac --seed-demo -ApplePersistenceIgnoreState YES --verify-cleanup

# Insertion into another app (signed Debug build with Accessibility): the microphone reads a fixture, and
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

## Mac Studio Hardware Verification (2026-12-08)

Verified on the daily desktop **Mac Studio (`Mac17,14`, M5 Max, 36 GB, macOS 27.3 `26C60`, `autoTranscribeOnThisMac = false`)** paired with the **M5 Max MacBook Pro (`Mac17,7`, `autoTranscribeOnThisMac = true`, Cohere 2.0 2B hub)**:

### M4 — 160-Clip 4-Voice Engine Selection (`--verify-dictation-g2 --dictation-engine all`)
Corpus: 48 technical/coding/DARKO/Afterword clips + 80 sanitized real user prompts + 32 everyday prose controls across 4 voices (`Samantha`, `Daniel`, `Karen`, `Moira`), scored dictionary-off → dictionary-on (`54` terms, `29` replacements, `200` scanned `AfterwordCore` symbols; Parakeet also with CTC 110M boosting):

| Engine | Backend | Exact Tech Tokens (Off → On) | Corpus WER (Off → On) | Real Prompts WER | Forbidden Prose Leaks | Decode+Fmt p50 / p95 |
| --- | --- | --- | --- | --- | --- | --- |
| Parakeet (`fluid-speech-pro` + CTC 110M) | ANE + CPU | 21/104 (20.2%) → 70/104 (67.3%) | 11.82% → 7.39% | 6.76% | 0 | 75 ms / 179 ms |
| Cohere 2.0 Nano (`cohere-2.0-nano`) | Metal 4 GPU | 26/104 (25.0%) → 74/104 (71.2%) | 11.21% → 6.68% | 6.58% | 0 | 16 ms / 21 ms |
| **Cohere 2.0 (2B) (`cohere-2.0`)** | **Metal 4 GPU** | **29/104 (27.9%) → 77/104 (74.0%)** | **10.91% → 6.27%** | **6.12%** | **0** | **36 ms / 46 ms** |

**Decision:** **Cohere 2.0 (2B) Metal 4 GPU (`cohere2B`)** is the Mac Studio default dictation engine — highest exact technical token rate (+6.7 pts over Parakeet+CTC), lowest WER on both coding (`10.47%`) and real prompts (`6.12%`), zero forbidden prose leaks, and 46 ms p95 decode+format latency.

### M2 — Gate G1 Idle Component Latency (`cohere-2.0` live via-capture, 3 voices pooled)
- `02s` (`n=9`): key-up→paste **p50 66 ms, p95 85 ms** (max 85 ms) — **PASS**
- `08s` (`n=9`): key-up→paste **p50 75 ms, p95 86 ms** (max 86 ms) — **PASS**
- `15s` (`n=9`): key-up→paste **p50 84 ms, p95 111 ms** (max 111 ms) — **PASS**
- `30s` (`n=9`): key-up→paste **p50 100 ms, p95 110 ms** (max 110 ms) — **PASS**
- Empty runs: `0/36`.

### M3 — Automated Cross-App Insertion Matrix (signed `Afterword.app`)

Run by `scripts/dictation-matrix-run.py`, last in the repository at `e34bfcc`. By hand, use
`scripts/dictation-matrix.swift` as above.

| Target App | Method | Release → Insert | Exact 1× | Clipboard Restored | Notes |
| --- | --- | --- | --- | --- | --- |
| T3 Code (Nightly) (`com.t3tools.t3code`) | paste | 73 ms | PASS | PASS | Empty composer verified; never presses Return |
| Claude Desktop (`com.anthropic.claudefordesktop`) | paste | 71 ms | PASS | PASS | Exact 1× insertion; clipboard restored |
| Terminal (`com.apple.Terminal`) | paste | 106 ms | PASS | PASS | Raw TTY byte-for-byte capture |
| Terminal over SSH → M5 (`com.apple.Terminal`) | paste | 81 ms | PASS | PASS | Live `ssh -tt m5-max` TTY capture |
| Chrome textarea (`com.google.Chrome`) | paste | 88 ms | PASS | PASS | Scratch local HTML textarea |
| Notes (`com.apple.Notes`) | paste | 91 ms | PASS | PASS | Scratch note |
| Mail (`com.apple.mail`) | paste | 79 ms | PASS | PASS | Native Apple Mail draft |
| Messages (`com.apple.MobileSMS`) | paste | 86 ms | PASS | PASS | Empty no-recipient draft; never presses Return |
| Darko Viewer → M5 (`com.kmedved.darko-display.viewer`) | paste `[remote-viewer]` | 600 ms | PASS | plain text restored* | Live two-Mac session to `m5promax.local:4433` → M5 `NSTextView` sink; \*Darko Viewer + Universal Clipboard syncs plain text only across Macs |

### Robustness Gates (Mac Studio)
- Single-owner `flock`: secondary launch reported `owner=false` (`Dictation is owned by another running Afterword`) — **PASS**.
- Secure Event Input (`EnableSecureEventInput`): `secureInput=true` detected live — **PASS**.
- Missing model variant: reported missing-model error with zero silent fallback — **PASS**.
- 100× rapid start/cancel cycles on real Studio USB microphone + `dictation-mic-probe.swift`: `input: stopped; default input device running somewhere: false` — **PASS**.
- Cleanup safety guards: `DictationPrivacyDenyList.isDenied(bundleID: nil)` fails closed; `.verbatim` bypasses LLM cleanup unless Select-to-Rewrite Edit Mode is active; fresh-install `denoiseBeforeTranscription` defaults to `false`.
