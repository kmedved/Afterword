# Training Capture (Personal Builds Only)

Afterword can keep the user's own dictations for a rolling window so a Mac Studio can measure
and tune cleanup, keyboard typing, and engine routing. This is **Phase 1** of the loop the
design panel agreed on (CBT-01, approved as DEC-08): capture, outcomes, a single privacy check,
hard expiry, Settings, and a `devicectl` pull. Phase 2 (nightly attribution and the Sunday
report) builds on the files described here.

## Who gets it

- **Personal builds only.** `App/Config/Signing.xcconfig` adds the Swift condition
  `AFTERWORD_OWNER_BUILD` to every app target (Debug and the daily Release builds signed with
  Apple Development). `App/Config/Distribution.xcconfig`, which every TestFlight, App Store and
  Developer ID archive passes on the command line, swaps it for `AFTERWORD_DISTRIBUTION`.
  - Every call site that captures, the enrollment screen, the Settings rows, and the keyboard
    hooks are inside `#if AFTERWORD_OWNER_BUILD`.
  - The shared storage (`AfterwordCore/Training/`) is inside `#if !AFTERWORD_DISTRIBUTION`, which
    `Distribution.xcconfig` also reaches because command-line build settings apply to Swift
    package targets.
  - Distribution builds delete any leftover `Training/` folder (iPhone) or `TrainingVault/`
    (Mac) at launch. Personal builds never wipe at launch: they only delete what has expired.
- **Explicit enrollment.** Nothing is kept until the user turns on **Keep Dictations for Training**
  and accepts a one-time consent sheet (per device). It stays on until turned off or paused.

## What is kept

| | Where it comes from | Kept |
| --- | --- | --- |
| Keyboard dictation | `KeyboardLocalDictation` (in-keyboard engines), typed into the field it started in | WAV (moved, never copied), raw → formatted → cleaned → **actually inserted** text, engine and cleanup details, non-PII field traits |
| Dictation outcome | `DictationOutcomeTracker` (`AfterwordKeyboardKit`) | `unchanged`, `edited` (the dictation's final text only), `undone`, `redictated`, `unknown` |
| Keyboard typing | `TypingLogger`'s word decisions and corrections | autocorrect / close-call / decoder-disagreement word decisions with that word's taps, autocorrect undos and suggestion picks, plus a 5 % sample of ordinary words; **never** the previous word, the surrounding text, or a keystroke stream |
| Mac push-to-talk | `MacDictationController`, inserted into the target it started in | 16 kHz WAV, raw → formatted → cleaned → inserted text, engine, app bundle ID (no outcome: the Mac can't see later edits) |

**Never kept** (checked before anything is written, and again when a record is finalized —
`KeyboardCapturePolicy`): secure fields; every literal field (`KeyboardFieldPolicy`); every content
type `TypingJournal` refuses to learn from (passwords, codes, usernames, emails, URLs, phone
numbers, postal addresses, every payment-card field); search fields (`.webSearch`, Return = Search,
Go, Google, Yahoo or Route); number and phone pads; terminal-like fields; unknown traits; a field or
document that changed while dictating; dictations held for Paste (not typed into their field); and
recordings retried in a later keyboard (their field is unknown). On the Mac: secure inputs, a
target that changed between key-down and release, Afterword itself, and every app on
`DictationPrivacyDenyList`.

Outcomes are tracked in memory only while the dictation's field is the active one. The tracker
keeps short anchors from the text either side of the dictation **in memory**; they are never
written. Anything ambiguous is `unknown` — a dictation nobody touched is never treated as approval
unless the keyboard saw it still in place.

## Retention

- **Keep For** is configurable per device: 7, 14, 21, 30, 60 or 90 days. **Default: 21 days.**
- The clock starts at **capture** and covers every copy and everything derived from it: the
  phone's files, the Studio's vault, re-transcriptions, attribution rows and report excerpts.
  Only numeric trends outlive it.
- The Studio applies the shorter of its own setting and the phone's (`device.json`).
- Expired items are barred from transfer and processing at once; they are physically deleted the
  next time anything runs: every keyboard open and app launch on the iPhone, hourly and before
  every pull on the Mac.
- iPhone storage is capped at **500 MB** (oldest audio first, then oldest days).
- The iPhone deletes a clip's audio as soon as the Studio's receipt says it was collected.
- **Approved text-only test cases** (Phase 2 review) may outlive the window. Their cap is
  configurable on the Mac: 0 (off), 100, 250, 500, 1,000 or 2,000. **Default: 500.** Audio is never
  kept past the window.
- Everything is excluded from iCloud backup and Time Machine, and the iPhone's files use
  `completeUntilFirstUserAuthentication` protection.

## Controls

- **iPhone · Settings › Keyboard › Training Capture:** Keep Dictations for Training (consent on
  first use), Pause, Keep For, Include Typing Corrections, counts and size, oldest capture and the
  next deletion, "Collected by Mac Studio …", Forget Last Dictation, Delete Everything.
- **Keyboard:** a tray in the recording panel while this dictation will be kept; **tap it** to
  keep this one out (it turns into an empty tray). Settings › Forget Last Dictation removes one
  already kept.
- **Mac · Settings › Dictation › Training:** Keep Push-to-Talk Dictations (consent on first use),
  Pause, Keep For, Approved Test Cases cap, vault size per device, last pull per device, Reveal in
  Finder, Delete Everything.

Forget Last and Delete Everything delete locally at once and leave a content-free tombstone that
the next pull applies to the Studio's copy.

## On-disk format (version 1)

All files are UTF-8; JSONL files hold one JSON object per line, each ending in `\n`. Timestamps
are Unix seconds (`Double`). Day folders are named by the **UTC** date of capture.

### iPhone: `<App Group>/Library/Application Support/Training/`

```
Training/
  .lock                     flock(2) shared by the keyboard and the app
  device.json               written by the app and the keyboard
  tombstones.jsonl          forget markers (no content)
  collected.json            written ONLY by the Studio (devicectl copy to); read-only on the phone
  2026-12-12/
    dictations.jsonl
    outcomes.jsonl          written into the dictation's capture-day folder
    typing.jsonl
    audio/<dictation id>.wav
```

The Mac's own push-to-talk capture uses the same layout under
`~/Library/Application Support/Afterword/TrainingVault/devices/<mac device id>/`.

#### `device.json`

```json
{"schema":"afterword.training.device","v":1,"deviceID":"<uuid>","platform":"ios","name":"iPhone",
 "generation":3,"retentionDays":21,"enrolled":true,"paused":false,"updatedAt":1765560000.0}
```

`generation` increases on every Delete Everything; records carry the generation they were captured
in, and the Studio drops every record from an older generation once it sees a newer one.

#### `dictations.jsonl`

```json
{"schema":"afterword.training.dictation","v":1,"id":"<uuid>","capturedAt":1765560000.0,
 "generation":3,"source":"ios-keyboard","selectedEngine":"Cohere Nano","actualEngine":"cohere-nano",
 "fallbackReason":null,"promptMode":"clean","style":"clean","audioSeconds":4.2,"sampleRate":48000,
 "chunks":42,"droppedChunks":0,"captureComplete":true,
 "levels":{"peakDBFS":-3.1,"rmsDBFS":-24.0,"activeP90DBFS":-18.2,"noiseFloorDBFS":-61.0},
 "rawText":"…","formattedText":"…","cleanedText":"…","insertedText":"…",
 "cleanupTier":"localTagger","cleanupEngine":"fast-local","cleanupStatus":"cleaned","cleanupMs":21,
 "cleanupReason":null,"delivery":"typed","fieldTraits":"kb=0,ret=0,ac=0,cap=2,ct=none",
 "appBundleID":null,"typingModelState":"loaded","totalMs":410,"audioFile":"audio/<uuid>.wav"}
```

`delivery`: `typed` (went into the field) on the iPhone, `accessibility` or `paste` on the Mac.
`insertedText` is what actually went into the field after contextual spacing and casing.
`audioFile` is null when no audio was kept.

#### `outcomes.jsonl`

```json
{"schema":"afterword.training.outcome","v":1,"id":"<dictation id>","capturedAt":1765560000.0,
 "observedAt":1765560042.0,"outcome":"edited","finalText":"…","method":null,
 "trigger":"return","keyboardEdits":3,"redictatedBy":null}
```

`outcome` is one of `unchanged`, `edited`, `undone`, `redictated`, `unknown`. `finalText` is set
only for `edited` and holds just the dictation's span as it now reads. `method` is `undo` (the
Undo dictation chip) or `deleted` (the span was erased by the keys). `trigger` is what ended
tracking: `next-dictation`, `return`, `document` (another field), `hide`, or `cleared` (the app
emptied the field, as sending a message does: the last reading stands). A dictation with no outcome
line is `unknown`; Mac dictations never have one.

How it's read (`DictationOutcomeClassifier`): the keyboard holds up to 24 characters either side
of the dictation **in memory** and finds the span between them in the field's text. The span still
containing the dictation is `unchanged` (more typed next to it isn't an edit); an empty span is
`undone`; a different span is `edited` only after the keys edited the field and only when it's
close in length; a selection, or a bracket not found exactly once, is `unknown`.

#### `typing.jsonl`

```json
{"schema":"afterword.training.typing","v":1,"id":"<uuid>","capturedAt":1765560000.0,"generation":3,
 "kind":"decision","reason":"autocorrect","typed":"bepow","replacement":"below",
 "taps":[[12.5,30.1],[80.2,28.9]],"literalCost":9.1,
 "readings":[{"text":"below","cost":1.2},{"text":"bepow","cost":9.1}],
 "nearMisses":[],"neuralDelta":null,"source":"space","typingLM":"loaded",
 "posture":"portrait","isSplit":false}
```

`kind` is `decision` (`reason`: `autocorrect`, `close`, `decoder`, `nearMiss`, `sample`) or
`correction` (`op`: `autocorrect`, `autocorrect_undo`, `suggestion`, with `from`, `to`,
`deleted`, `inserted`, `src`, and the correction's layout features).

#### `tombstones.jsonl`

```json
{"schema":"afterword.training.tombstone","v":1,"at":1765560100.0,"id":"<dictation id>","generation":3}
{"schema":"afterword.training.tombstone","v":1,"at":1765560200.0,"all":true,"generation":3}
```

`all: true` forgets every record of that generation and older. Tombstones carry no content and are
kept for 90 days.

#### `collected.json` (Studio → iPhone)

```json
{"schema":"afterword.training.receipt","v":1,"collectedAt":1765561000.0,"deviceID":"<uuid>",
 "generation":3,"audioIDs":["<dictation id>"],"studioRetentionDays":21,"purgeBefore":null}
```

The phone deletes the listed clips' audio (same generation only) on its next sweep and shows
"Collected by Mac Studio …". It also applies `studioRetentionDays` if it is shorter than its own
setting, and deletes every record captured at or before `purgeBefore` (set by Delete Everything on
the Mac), so a deletion on the Studio reaches the phone.

### Mac Studio: `~/Library/Application Support/Afterword/TrainingVault/`

```
TrainingVault/
  settings.json             retentionDays, fixtureCap (written by the Mac app)
  ledger.jsonl              hash-only ingest ledger: deviceID, id, sha256, capturedAt, ingestedAt, purgedAt
  pulls.jsonl               one line per pull attempt (spike evidence)
  devices/<deviceID>/       device.json + the same day folders as the phone
  fixtures/fixtures.json    approved text-only test cases (capped)
```

- `settings.json`: `{"schema":"afterword.training.vault-settings","v":1,"retentionDays":21,
  "fixtureCap":500,"purgeBefore":null,"updatedAt":…}`. A missing file means the defaults.
- `ledger.jsonl`: `{"deviceID","kind":"dictation|outcome|typing","id","sha256","capturedAt",
  "ingestedAt"}` plus `{"deviceID","kind","id","purgedAt"}` lines for tombstoned records. It never
  holds text or audio: `sha256` hashes the record's JSONL line. It lets a pull refuse a record it
  already ingested or purged, so a stale copy on the phone can't bring it back. Lines are dropped
  once their capture time is past the retention window (an expired record is refused anyway).
- `fixtures/fixtures.json`: `{"schema":"afterword.training.fixtures","v":1,"fixtures":[{"id",
  "approvedAt","source","style","rawText","expectedText","note"}]}`, newest kept when over the cap.
- Anything derived from a capture (Phase 2 re-transcriptions, attribution rows) is written inside
  that capture's day folder (`devices/<id>/<day>/derived/`), so it expires with it; report excerpts
  under `reports/` are deleted once older than the window.
- Every store root (the phone's `Training/`, each `devices/<id>/`) has a `.lock` taken with
  `flock(2)` by whoever writes it: the keyboard, the app, the Mac app, or the pull tool.
- **Delete Everything on the Mac** deletes every device folder and the fixtures, then sets
  `purgeBefore` to now: pulls refuse anything captured before it, and each phone's next receipt
  tells it to delete the same.

## Mac Studio pull (`scripts/training-pull.py`)

```bash
# One pull now (USB or Wi-Fi; the phone must have been unlocked once since it booted)
python3 scripts/training-pull.py pull --device <devicectl identifier or name>

# Install the hourly LaunchAgent on the Mac Studio, and remove it
python3 scripts/training-pull.py install-agent --device <identifier> [--interval 3600]
python3 scripts/training-pull.py uninstall-agent

# Expire the vault now; show pulls and spike progress; run the tool's own tests
python3 scripts/training-pull.py sweep
python3 scripts/training-pull.py status
python3 scripts/training-pull.py self-test
```

Each pull:
1. sweeps the vault, then copies `Library/Application Support/Training` off the phone
   (`devicectl device copy from --domain-type appGroupDataContainer`; the App Group comes from
   `App/Config/Signing.xcconfig`, honoring `Signing.local.xcconfig`);
2. applies tombstones and generation bumps to the vault first;
3. ingests every record still inside the window, skipping any WAV whose RIFF size doesn't match
   its file size (still being written) and any JSONL line without a trailing newline;
4. writes the hash-only ledger and the device's `collected.json` back
   (`devicectl device copy to`);
5. sweeps the vault and appends one line to `pulls.jsonl`.

The tool runs only against development-signed installs: `devicectl` can't read the App Group of
an App Store or TestFlight build. A phone with no `Training` folder (never enrolled) is a clean
no-op. A WAV that still looks mid-write holds its dictation back for the next pull during its first
hour, then the text goes in without it. A phone whose `generation` went backwards fails the pull
rather than risk bringing back deleted records.

### Spike: is an unattended wireless pull reliable? (pass bar)

Setup on the Mac Studio: pair the iPhone once in Xcode (Devices and Simulators, "Connect via
network"), install a personal Debug or Release build on it, enroll in Settings › Keyboard › Training
Capture, dictate a few times, then:

```bash
python3 scripts/training-pull.py pull --device <name or identifier>   # once by hand: expect ingested > 0
python3 scripts/training-pull.py install-agent --device <identifier>  # hourly from now on
```

Run the LaunchAgent for **5 consecutive days**, use the phone normally (lock it, reboot it at least
once, keep it off the cable), and then run `training-pull.py status`. It passes when:

- every one of the 5 days has **at least one successful unattended pull** (run by the LaunchAgent,
  not by hand);
- with **Xcode closed** and over the network (not `wired`);
- with at least one such success while the phone was **locked** (`devicectl` lock state);
- and at least one such success **after a reboot**, once the phone was unlocked once (seen as a
  pull that reported `unlockedSinceBoot: false`, followed by a success).

`status` prints PASS, FAIL (a past day had no qualifying pull) or INCOMPLETE. Every attempt is a
line in `TrainingVault/pulls.jsonl`, and the agent's output is in `TrainingVault/logs/agent.log`.

If it fails, the approved fallback is an isolated private CloudKit `TrainingSpool` zone (compile
gated, with its own tombstones and expiry). It is not built in Phase 1.
