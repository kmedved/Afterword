# Training Capture (Personal Builds Only)

Afterword can keep the user's own dictations for a rolling window so the hub Mac can measure
and tune cleanup, keyboard typing, and engine routing. **Phase 1** of the loop the design panel
agreed on (CBT-01, approved as DEC-08) is capture, outcomes, a single privacy check, hard expiry,
Settings, and a `devicectl` pull. **Phase 2** is the hub's nightly analysis: re-transcription
with the hub's engines, attribution of every miss to a pipeline stage, daily and weekly
reports, and proposed fixes scored "fixes N / breaks M". Nothing it proposes is applied
automatically ([Nightly analysis](#nightly-analysis-phase-2)). **DEC-15** makes one Mac the
**hub** for every device: it pulls the iPhones over `devicectl` as before, and every other Mac
hands its own push-to-talk dictations to it over a restricted SSH key
([Macs hand off to the hub](#macs-hand-off-to-the-hub-dec-15)). **DEC-44** lets an iPhone away
from home send to the hub too, over HTTPS on the tailnet, with the home pull kept as the backstop
([iPhones send over the tailnet](#iphones-send-over-the-tailnet-dec-44)). The hub is whichever Mac runs
`training-pull.py`'s agents: today M5 Hub, the M5 Max MacBook Pro. The Mac Studio, the owner's daily Mac, hands off to it.

## Who gets it

- **Personal builds only.** `App/Config/Signing.xcconfig` adds the Swift condition
  `AFTERWORD_OWNER_BUILD` to every app target (Debug and the daily Release builds signed with
  Apple Development). `App/Config/Distribution.xcconfig`, which every TestFlight, App Store and
  Developer ID archive passes on the command line, swaps it for `AFTERWORD_DISTRIBUTION`.
  - Every call site that captures, the default enrollment, the Settings rows, and the keyboard
    hooks are inside `#if AFTERWORD_OWNER_BUILD`.
  - The shared storage (`AfterwordCore/Training/`) is inside `#if !AFTERWORD_DISTRIBUTION`, which
    `Distribution.xcconfig` also reaches because command-line build settings apply to Swift
    package targets.
  - Distribution builds delete any leftover `Training/` folder (iPhone) or `TrainingVault/`
    (Mac) at launch. Personal builds never wipe at launch: they only delete what has expired.
- **On by default in personal builds** (DEC-13, [DECISIONS.md §18](DECISIONS.md)). A device that
  has never had Training Capture set (no `device.json`) is enrolled the first time the app
  launches, or the keyboard opens, with the default window and typing included; there is no
  consent sheet. The owner's choice is never overridden. Turning **Keep Dictations for Training**
  off, Pause, Forget Last Dictation and Delete Everything all keep `device.json` and stick, and an
  unreadable `device.json` is never replaced. Distribution builds have none of this code and
  still delete any leftovers at launch, settings included: a distribution build installed over a
  personal one is a full reset, and a personal build installed afterwards starts again from the
  default (on).

## What is kept

| | Where it comes from | Kept |
| --- | --- | --- |
| Keyboard dictation | `KeyboardLocalDictation` (in-keyboard engines): typed into the field it started in, held for Paste, or [transcribed again by a later keyboard](#held-retried-and-translated-dictations-dec-125) | WAV (moved, never copied), raw → formatted → cleaned → **actually inserted** text, engine and cleanup details, non-PII field traits |
| Warm Session dictation | `PhoneDictationSessionService`, typed by the keyboard into the field it started in, or offered for Paste (`source: "ios-warm-session"`, DEC-44) | the app's WAV (moved at the microphone's rate), raw → formatted → cleaned → **actually inserted** text, engine, cleanup outcome and non-PII field traits. Older records can still carry `promptMode: "whisper"`. |
| Dictation outcome | `DictationOutcomeTracker` (`AfterwordKeyboardKit`), for `delivery: "typed"` only | `unchanged`, `edited` (the dictation's final text only), `undone`, `redictated`, `unknown` |
| Keyboard typing | `TypingLogger`'s word decisions and corrections (`typing.jsonl`) | **every** word's decision with its taps, the word before it, the text before the cursor (what the typing model read, up to 400 characters) and what the strip showed; every autocorrection, undo (strip, Backspace, retroactive, erase-and-retype), hand fix, retype, strip pick and kept-typed pick; and `autocorrect_kept` for each autocorrection still in the field when it was sent, left or hidden (DEC-22) |
| Keyboard keystrokes | `TypingKeystrokeRecorder` (`keystrokes.jsonl`) | every event the typing log sees, in stretches of one field's typing: the key map, each touch (position, time, radius, key, the key under it), every edit, what the strip showed, each word's decision with the text before the cursor, the field's text when the stretch began, whenever it changed, and as it was left, and the field's traits; in **every** field the keys type in, passwords and keys included (DEC-22) |
| Mac push-to-talk | `MacDictationController`, inserted into the target it started in | 16 kHz WAV, raw → formatted → cleaned → inserted text, engine, app bundle ID (no outcome: the Mac can't see later edits) |

Rabbit R1 insertions use this same Mac path and privacy checks with `source: "mac-ptt"` and `micReason: "rabbit-r1"`.
The inserted text contains the dictated addition only, even when the composer already had pasted material.
Earlier R1 records did not have this microphone label. Library notes, clipboard-only copies and held-back dictations
do not count as inserted dictations.

With Tag My Voice as Me on, the device that holds these clips learns the owner's voiceprint from them
([DECISIONS.md §49](DECISIONS.md)). It only reads them, and the voiceprint isn't part of the capture.

**Typing is never filtered** (owner builds, DEC-22): the keyboard keeps everything typed with its
keys in every field it types in, including literal, search and code fields, and passwords or API
keys typed into ordinary fields. (iOS hands secure text entry to the system keyboard, so the keys
never see those.) The opt-in diagnostics files keep their own check below. The one exception is Afterword's own
Private section (`KeyboardBridge.isPrivateField`), where nothing typed or dictated is captured, learned or sent.

**Dictations are never kept** (checked before anything is written, and again when a record is
finalized — `KeyboardCapturePolicy`): the Private section; secure fields; every literal field (`KeyboardFieldPolicy`); every content
type `TypingJournal` refuses to learn from (passwords, codes, usernames, emails, URLs, phone
numbers, postal addresses, every payment-card field); number and phone pads; unknown traits; a dictation
typed into a field whose traits changed while it was spoken; one held while the keyboard shows one of
these fields; and one kept out with the tray. Search boxes and terminal-like fields (autocorrection and
capitals off) are kept since DEC-125. On the Mac: secure inputs, a
target that changed between key-down and release, Afterword itself, and every app on
`DictationPrivacyDenyList`.

Outcomes are tracked in memory only while the dictation's field is the active one. The tracker
keeps short anchors from the text either side of the dictation **in memory**; they are never
written. Anything ambiguous is `unknown` — a dictation nobody touched is never treated as approval
unless the keyboard saw it still in place.

### Held, retried and translated dictations (DEC-125)

`delivery` says how the text left the keyboard, and only `typed` gets an outcome, so nothing else is
ever counted as kept or edited:

| `delivery` | What happened | `insertedText` |
| --- | --- | --- |
| `typed` | Typed as it finished, into the field it was said in | what went in |
| `translated` | The same, for a hold on 中, whose Mandarin then replaces it | the English that went in |
| `held` | The keyboard hid or the field changed: held for the next keyboard, or offered for Paste. What became of it isn't recorded | none |
| `retried` | A later keyboard transcribed the recording again (without cleanup), then held the text | none |

A retried recording's field is long gone, so its saved record carries the answer from when it was said
(`KeyboardPendingRecording.keepsForTraining`: the field allowed it, and the tray wasn't tapped); one that
doesn't say isn't kept. Never kept: a hold that couldn't be saved, a Voice Edit Mode rewrite that found its
selection changed, and what Afterword's own Try Again hears, which is only shown to copy.

## Retention

- **Keep For** is configurable per device: 7, 14, 21, 30, 60 or 90 days. **Default: 21 days.**
- The clock starts at **capture** and covers every copy and everything derived from it: the
  phone's files, the hub's vault, re-transcriptions, attribution rows and report excerpts.
  Only numeric trends outlive it, and, with [the permanent archive](#the-permanent-archive-dec-122) on,
  the dictations themselves on the hub.
- **One setting on the hub caps every device.** The hub applies the shorter of its own setting
  and the device's (`device.json`), and every receipt carries the hub's (`studioRetentionDays`),
  which each phone and each Mac that hands off applies to its own copy when it is shorter
  (`min(hub, device)`, counted from capture, across every copy). Shortening
  **Keep For on the Mac** is final for what it deletes: it also sets `purgeBefore` to the new
  cutoff, so widening the window later brings nothing back from a phone that hadn't swept yet.
- Expired items are barred from transfer and processing at once; they are physically deleted the
  next time anything runs: every keyboard open and app launch on the iPhone, hourly and before
  every pull on the Mac.
- iPhone storage is capped at **500 MB** (oldest audio first, then oldest days).
- The iPhone, and a Mac that hands off, delete a clip's audio as soon as the hub's receipt says it
  was collected (same device and generation; the hub's copy is the one kept). The hub's sweep
  never reclaims the copies it collected, and never its own capture.
- A typed dictation is kept only if it passes `KeyboardCapturePolicy` when it starts **and** when it
  finishes (same field, same allowed traits); the opt-in diagnostics follow the same rule. A held one
  needs both fields allowed, not the same one.
- **Approved text-only test cases** (`training-pull.py promote`) may outlive the window. Their cap
  is configurable on the Mac: 0 (off), 100, 250, 500, 1,000 or 2,000. **Default: 500.** Audio is
  never promoted and never kept past the window.
- Everything in the vault is excluded from iCloud backup and Time Machine (the pull tool adds its
  exclusion with `tmutil addexclusion` before it copies anything; the permanent archive isn't excluded), and the iPhone's files use
  `completeUntilFirstUserAuthentication` protection.

## Controls

- **iPhone · Settings › Keyboard › Training Capture:** Keep Dictations for Training (on by
  default), Pause, Keep For, Include Everything I Type, counts and size, oldest capture and the
  next deletion, when the hub last collected ("Collected by Mac"), **Away From Home** (the hub it's paired with, when
  it last sent, the last error, **Send to Hub Now**; DEC-44), Forget Last Dictation, Delete
  Everything.
- **Keyboard:** a tray in the recording panel while this dictation will be kept; **tap it** to
  keep this one out (it turns into an empty tray). Settings › Forget Last Dictation removes one
  already kept.
- **Mac · Settings › Dictation › Training:** Keep Push-to-Talk Dictations (on by default), Pause,
  Keep For, vault size and "collected …" per device, the latest report (Open) and its proposals
  with their scores, Reveal in Finder, Forget Last Dictation, and **Delete…**:
  - **On the hub** (no hub set): Hand Off To Hub (a host field and Connect), the Approved Test
    Cases cap and list, **Delete This Mac's Dictations…** (its own push-to-talk capture only) and
    **Delete Everything on This Mac…** (every device's copies, the reports and the test cases).
  - **On a Mac that hands off:** "Collected by M5 Hub · 2 hours ago" (orange once it is more than
    48 hours old), the last error, Hand Off Now, **Hub Report…** (the hub's devices, daily and
    weekly reports with proposals, and test cases to approve, read live over SSH and never saved
    on this Mac; Approve runs on the hub), Disconnect, **Delete This Mac's Dictations…** (here at
    once, on the hub at the next handoff) and **Delete Everything on the Hub…** (fleet-wide).

Forget Last and Delete Everything write a content-free tombstone first (if it can't be written,
nothing is deleted and Settings says so), then delete locally at once; the next pull applies the
tombstone to the hub's copy (a Mac that hands off does so a few seconds later, and a paired
iPhone sends it over the tailnet at once). After Delete
Everything, nothing captured at or before it is kept, even if it was still buffered in the
keyboard (typing is written in batches) when it ran.

## On-disk format (version 1)

All files are UTF-8; JSONL files hold one JSON object per line, each ending in `\n`. Timestamps
are Unix seconds (`Double`). Day folders are named by the **UTC** date of capture.

### iPhone: `<App Group>/Library/Application Support/Training/`

```
Training/
  .lock                     flock(2) shared by the keyboard and the app
  device.json               written by the app and the keyboard
  tombstones.jsonl          forget markers (no content)
  collected.json            the hub's receipt: from the home pull (devicectl copy to) or a tailnet upload's answer
  hub.json                  where to send over the tailnet, and this phone's token: written ONLY by the hub's home pull (DEC-44)
  upload.json               how the last tailnet upload went (Settings; what changed since)
  .upload/                  deflated archives on their way to the hub; deleted once answered, or after 7 hours
  .warm/<job id>.wav|.json  a Warm Session clip until the keyboard says where its text went; 1 hour at most
  2026-12-12/
    dictations.jsonl
    outcomes.jsonl          written into the dictation's capture-day folder
    typing.jsonl
    keystrokes.jsonl        stretches of every keystroke with the field's text (DEC-22)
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
in, and the hub drops every record from an older generation once it sees a newer one.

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
`cleanupRejectedText` (optional; CBT-163) is the reply the cleanup guard turned down, with why in
`cleanupReason`; what went in is `formattedText`. With `cleanupStatus` `applied` (CBT-174), the guard put back only the
sentences it turned down, and what went in is `cleanedText`.
`audioFile` is null when no audio was kept.
`zeroSeconds` and `missingSeconds` (absent when the capture didn't measure them) are the audio the
capture lost to an interruption, such as another app taking the audio session: seconds of exact-zero
samples written inside the clip (runs of 100 ms or more), and seconds of capture time that never
reached the file (estimated from the clock against the audio written). Either one at 0.1 s or more
makes `captureComplete` false. `missingAtStopSeconds` (CBT-97; absent from older builds, when all of
`missingSeconds` reads as mid-clip) is the part of `missingSeconds` still open at Stop: audio that
stopped coming before the end, often after the speaker had finished. The keyboard's diagnostics line
also logs it (`missingAtStopSec`) and the page's own `interrupted` flag (a track muted or ended, a
context that stopped running, or a capture started over).
`calibration` appears only on Mic Calibration dictations (Settings › Keyboard & Dictation › Mic
Calibration, CBT-75) and is optional: records without it read as before, and readers that don't know
it ignore it.

```json
"calibration":{"run":"<uuid>","place":"home","round":2,"mode":"iphone-mic","sentence":3,
 "reference":"Please pick up milk, eggs, and a loaf of bread.","startDelayMs":420,
 "lowBandDB":6.8,"micBySound":"iphone","hqBluetooth":null}
```

The two rounds use `airpods` for the connected headset and `iphone-mic` for the phone. The
keyboard uses the headset's mic unless the phone wins a complete comparison. It looks up
the result by headset name. The place only labels the test. An exact-zero stretch of 40 ms
on the headset switches to the phone mic until a new comparison, even below the separate 100 ms
interruption threshold. Older records can include a third `whisper` round over high-quality
Bluetooth. `startDelayMs` runs from touch-down to the first chunk's arrival less its length,
or from tap to the start of recording for historical warm sessions. `lowBandDB` is the
80–150 Hz band over the 300–3,000 Hz band. The AirPods' call mic lifts the low end (+12 to +21 dB,
against +5 to +8 on the iPhone), so `micBySound` judges the mic from the sound rather than WebKit's
device label. The nightly analysis skips these clips. On the hub, `training-pull.py calibration`
scores them per round against `reference`, both the phone's text and a Cohere 2B re-transcription,
in `reports/calibration-<run>.{json,md}`. Every pull does this for new runs (asking Cohere 2B for a
clip it hasn't heard at most 3 times, then leaving it to the nightly), and calibration clips never
raise an alert or go to blind listening.

#### `outcomes.jsonl`

```json
{"schema":"afterword.training.outcome","v":1,"id":"<dictation id>","capturedAt":1765560000.0,
 "observedAt":1765560042.0,"outcome":"edited","finalText":"…","method":null,
 "trigger":"return","keyboardEdits":3,"redictatedBy":null}
```

`outcome` is one of `unchanged`, `edited`, `undone`, `redictated`, `unknown`. `finalText` is set
only for `edited` and holds just the dictation's span as it now reads. `method` is `undo` (the
Undo dictation chip) or `deleted` (the span was erased by the keys). `trigger` is what ended
tracking: `next-dictation`, `return`, `document` (another field), `hide`, `cleared` (the app
emptied the field, as sending a message does: the last reading stands), or `field-changed` (the
field's traits changed and no longer pass the privacy check: reported `unknown`, nothing read). A
dictation with no outcome line is `unknown`; Mac dictations never have one.

Its reading starts as `unknown` and is set only once the field has been read with the dictation in
it. When another dictation goes in (kept or not), the earlier one's reading is final: nothing of
the later one can show up in it.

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

`kind` is `decision` (`reason`: `autocorrect`, `close`, `decoder`, `nearMiss`, `plain`; older
records `sample`) with `previous`, `context` (the text before the cursor) and `strip`, or
`correction` (`op`: `autocorrect`, `autocorrect_undo`, `autocorrect_kept`,
`autocorrect_handfix`, `retyped`, `kept_typed`, `suggestion`, with `from`, `to`, `original` (what
was typed before an erased autocorrection), `src`, and the correction's layout features). Records
from builds with DEC-22 carry `build` and `segment` (the `keystrokes.jsonl` stretch they were
typed in); the nightly "stop correcting X to Y" score counts only their `autocorrect_kept` as
keeps, and older records' unconfirmed autocorrections as before.

#### `keystrokes.jsonl`

```json
{"schema":"afterword.training.keystrokes","v":1,"id":"<uuid>","capturedAt":1765560000.0,
 "endedAt":1765560012.4,"generation":3,"session":"<uuid>","segment":4,"endedBy":"return",
 "build":"1.0 (42)","document":"<uuid>","uptime":81234.512,
 "field":{"kind":"text","keyboardType":0,"returnKey":9,"autocorrection":0,"autocapitalization":2},
 "start":{"before":"Lunch? ","after":""},"end":{"before":"Lunch? the autocorrect is subpar","after":""},
 "events":[{"kind":"layout","repeated":true,"dt":0,"width":466,"keys":[{"k":"q","r":0,"f":[..],"h":[..]}]},
           {"kind":"touch","phase":"began","id":12,"t":81234.53,"x":201.5,"y":88.25,"key":"t","dt":18},
           {"kind":"edit","op":"insert","inserted":"t","src":"key","dt":64},
           {"kind":"word_decision","typed":"thenautocror","ctx":"Lunch? thenautocror","dt":2510},
           {"kind":"text","before":"…","after":"","dt":3001}]}
```

One stretch of one field's typing, ending at Return (`end` is the text as sent, read before the
app clears it), another field, the keyboard hiding, 30 s without an event, or 1,500 events or
3 minutes. Each stretch repeats the latest key map and geometry first (`repeated`), so it replays
on its own. `dt` is milliseconds after the stretch's first event; touch `t` is the same uptime
clock as `uptime`. A `word_decision` also lists the decoder's best 20 `candidates` (`text`, `cost`)
in builds with CBT-177, past its three `readings` and two `nearMisses`. The text kept at
`start`/`end` is up to 4,000 characters each side of the cursor (what iOS hands the keyboard), and
600 with each `text` change and word decision.

#### `tombstones.jsonl`

```json
{"schema":"afterword.training.tombstone","v":1,"at":1765560100.0,"id":"<dictation id>","generation":3}
{"schema":"afterword.training.tombstone","v":1,"at":1765560200.0,"all":true,"generation":3}
```

`all: true` forgets every record of that generation and older. Tombstones carry no content and are
kept for 90 days.

#### `collected.json` (hub → iPhone or Mac)

```json
{"schema":"afterword.training.receipt","v":1,"collectedAt":1765561000.0,"deviceID":"<uuid>",
 "generation":3,"audioIDs":["<dictation id>"],"studioRetentionDays":21,"purgeBefore":null,
 "collectorID":"<the hub's own device id>","collectorName":"M5 Hub"}
```

Written only by the hub: `devicectl` copies it onto a phone after each pull, and a Mac that
hands off saves the one the hub answers with (refused unless `deviceID` is its own).
`collectorID` and `collectorName` are new in DEC-15 and optional (older receipts lack them). The
phone deletes the listed clips' audio (same generation only) on its next sweep and shows
"Collected by Mac"; a Mac shows "Collected by <collectorName> …". It also applies
`studioRetentionDays` (the hub's window; the field kept its first name) if it is shorter than its own
setting, and deletes every record captured at or before `purgeBefore` (set by Delete Everything on
the hub), so a deletion on the hub reaches the phone.

### The hub, and each Mac: `~/Library/Application Support/Afterword/TrainingVault/`

```
TrainingVault/
  settings.json             retentionDays, fixtureCap, localDeviceID, hubHost (written by the Mac app);
                            archiveDictationsPermanently, archiveVault (`archive-policy`)
  archive-policy.json       the same two, kept because the app rewrites settings.json without them
  ledger.jsonl              what was forgotten: deviceID, kind, id, purgedAt
  pulls.jsonl               one line per pull or handoff: counts and errors, no text
  nightly.jsonl             one line per nightly run: counts and errors, no text
  devices/<deviceID>/       device.json + the same day folders as the phone, plus per day:
    <day>/derived/<id>.asr.json    the hub's transcripts of that clip (Phase 2)
    <day>/derived/<id>.attr.json   its attribution (Phase 2)
  fixtures/fixtures.json    approved text-only test cases (capped)
  reports/<daily|weekly>-<UTC day>.json + .md   reports (quote dictations; expire with them)
  reports/trends.jsonl      one line of counts per UTC capture day (no text)
  bin/, logs/               the installed agents' copy of this tool and the G2 corpus; their logs
  .staging/, .handoff/      a pull's scratch copy; a handoff being received (or, on a Mac that
                            hands off, its outgoing snapshot); swept once stale
  hub/id_ed25519(.pub)      on a Mac that hands off: its restricted training key
  hub/gemini-api-key        optional, 0600: `bench_vault.py --listener gemini`'s key
```

On every Mac the vault's `devices/` also holds the Mac's own push-to-talk folder, named for the
`deviceID` in its `device.json` (the folder the hub files it under). Builds before DEC-15 could
name it differently; the app renames it at launch (`TrainingVault.alignLocalStore`), unless a
pull holds the vault's lock at that moment (then at a later launch: launch never waits for one).

- `settings.json`: `{"schema":"afterword.training.vault-settings","v":1,"retentionDays":21,
  "fixtureCap":500,"purgeBefore":null,"localDeviceID":"<uuid>","hubHost":null,"updatedAt":…}`.
  A missing file means the defaults. `hubHost` is set only on a Mac that hands off.
- `ledger.jsonl`: `{"deviceID","kind":"dictation|outcome|typing|keystrokes","id","purgedAt"}`, one
  line per record forgotten, never its text or audio, kept 90 days. It lets a pull refuse a record
  that was purged, so a stale copy on the phone can't bring it back. What is filed needs no line: a
  record already in its day file is skipped, and one that has expired is refused by its time.
  (Until December 2026 it also held a line per record ingested; a sweep drops those.)
- `fixtures/fixtures.json`: `{"schema":"afterword.training.fixtures","v":1,"fixtures":[{"id",
  "approvedAt","source","style","rawText","producedText","expectedText","note"}]}`, newest kept when
  over the cap. `id` is the dictation's id; `producedText` is what went into the field.
- Anything derived from one capture (re-transcriptions, attribution rows) is written inside that
  capture's day folder (`devices/<id>/<day>/derived/<id>.*`), only while the dictation is still kept
  and inside its window (checked under the device's lock as it is written), so it expires, and is
  forgotten, with it; a derived file whose dictation is gone is deleted by every sweep.
- A report quotes dictations, so it carries a manifest (`<stem>.json`: `expiresAt`, the earliest
  expiry of anything it quotes, and `sources`, every dictation or typing record it quotes). Every
  sweep (hourly in the Mac app, after every pull) deletes a report (both files) once it
  has expired, once **any** of its sources is forgotten, purged or expired, once it is older than
  the window, or when its manifest is missing or unreadable. A report is written only while all its
  sources are kept (checked again after writing). `trends.jsonl` holds counts only (no text) and
  is the one thing that may outlive the window (kept two years, deleted by Delete Everything).
- Every store root (the phone's `Training/`, each `devices/<id>/`) has a `.lock` taken with
  `flock(2)` by whoever writes it: the keyboard, the app, the Mac app, or the pull tool. The vault
  itself has a `.lock` the pull tool holds for a whole pull; the Mac's hourly sweep, Delete
  Everything and the nightly run's derived and report writes wait for it. `.fixtures.lock` is
  held only briefly around test-case changes (always taken after `.lock`, never before), so
  Settings can change them while a pull runs.
- **Delete Everything on the Mac** first sets `purgeBefore` to now, then deletes every phone's
  device folder, the fixtures, the reports and any pull's leftover `.staging` copy: pulls refuse
  anything captured before it, and each phone's next receipt tells it to delete the same. The
  Mac's own capture is deleted in place (every day folder, a new generation) and keeps its
  `device.json`, so its on, off or pause setting is never missing, even if the deletion is cut short.

## The hub's pull (`scripts/training-pull.py`)

```bash
# One pull now (USB or Wi-Fi; the phone must have been unlocked once since it booted)
python3 scripts/training-pull.py pull --device <devicectl identifier or name>

# Install the hourly LaunchAgent on the hub, and remove it
python3 scripts/training-pull.py install-agent --device <identifier> [--interval 3600]
python3 scripts/training-pull.py uninstall-agent

# Expire the vault now; list the devices and when each was last collected; run the tool's own tests
python3 scripts/training-pull.py sweep
python3 scripts/training-pull.py status
# Keep dictations for good, or only for the window again; forget one dictation on the hub, archived or not
python3 scripts/training-pull.py archive-policy --permanent | --rolling | --status
python3 scripts/training-pull.py forget --id <dictation id>
python3 scripts/training-pull.py self-test
```

Each pull:
1. copies `Library/Application Support/Training` off the phone
   (`devicectl device copy from --domain-type appGroupDataContainer`; the App Group comes from
   `App/Config/Signing.xcconfig`, honoring `Signing.local.xcconfig`);
2. applies tombstones and generation bumps to the vault first (in the ledger too);
3. ingests every record still inside the window that isn't filed yet, skipping any WAV whose RIFF
   size doesn't match its file size (still being written) and any JSONL line without a trailing newline;
4. writes the device's `collected.json` back (`devicectl device copy to`);
5. sweeps the vault (a failed pull too) and appends one line to `pulls.jsonl`.

The tool runs only against development-signed installs: `devicectl` can't read the App Group of
an App Store or TestFlight build. A phone with no `Training` folder (a personal build not yet
launched, or a distribution build) is a clean no-op. A WAV that still looks mid-write, or hasn't arrived yet, holds its dictation back for the next
pull during its first hour, then the text goes in without it. Expiry is judged after the copy
finishes, so a long transfer can't carry a record past its window. A pull cut short between
copying a WAV and writing its line leaves no audio behind: tombstones and sweeps delete audio with
no dictation. A phone whose `generation` went backwards fails the pull
rather than risk bringing back deleted records.

### The permanent archive (DEC-122)

Off by default. `archive-policy --permanent` makes every sweep, and so every pull, first copy each dictation still in the
vault to `<BenchVault>/dictation-archive/<deviceID>/<UTC day>/<id>.wav` and `.json`, even one already past the window that
hadn't been deleted yet. A day with a dictation that couldn't be copied waits for the next sweep. The record holds what
describes the capture, the outcome with the text of an edit, and what the blind listener heard, and never what speech
recognition or cleanup wrote. `--rolling` goes back to the window: later dictations expire as before, and what is archived
stays. `--archive-vault` puts the archive elsewhere. Run `install-agent` again after updating the tool, or the hourly pull
keeps running the version without it. [`bench_vault.py`](ASR_BENCH.md#benchvault-the-owners-own-speech-cbt-162-cbt-167--dec-108-dec-121-dec-122)
turns the archive into labeled clips.

**Deletions reach it.** Forget Last Dictation, a device's Delete Everything (a new `generation`) and Delete Everything on the
hub, from this tool or the Mac app, also delete the archived copy, every clip and label made from it, and the suite and
reports that quote it, at the next sweep at the latest. `forget --id` does it for one dictation at once, however old. The
corpus's `forgotten.jsonl` (ids and times, kept 90 days) keeps a `bench_vault.py` running at that moment from writing it
back. A shorter **Keep For** also sets `purgeBefore`, but to the window's new start instead of now:
that ends the window's copies, not the archive.

**Held-out days (DEC-121).** 15% of UTC days, picked by a hash of the date (`is_eval_dictation_day`), are the bench's exam. The
hub learns nothing from them by itself: their dictations, and T3 Code messages sent on them (many are dictated), stay out of
`autoDomainTerms` and `domainPhrases`. Everything else about those days is as before, and the nightly report and its proposals,
which the owner approves, still use them.

### Setting up a phone

Pair the iPhone once in Xcode (Devices and Simulators, "Connect via network"), install a personal
Debug or Release build on it, open the app or the keyboard once (capture is on by default; check
Settings › Keyboard › Training Capture), dictate a few times, then:

```bash
python3 scripts/training-pull.py pull --device <name or identifier>   # once by hand: expect ingested > 0
python3 scripts/training-pull.py install-agent --device <identifier>  # hourly from now on
```

Every attempt is a line in `TrainingVault/pulls.jsonl`, and the agent's output is in
`TrainingVault/logs/agent.log`.

The 5-day trial of these unattended pulls, which was to decide whether to build an isolated CloudKit
`TrainingSpool` zone instead, is closed without a verdict. The hourly pulls worked on the home
network and nowhere else, so the iPhones were given their own way in, over the tailnet (DEC-44), and
a CloudKit zone was turned down ([DECISIONS.md §24](DECISIONS.md)). Its scoring is gone from `status`.

## Macs hand off to the hub (DEC-15)

The owner's input happens on the iPhone, the Mac Studio and the MacBook Air; everything else is
back-end compute. One Mac, the **hub** (today M5 Hub), keeps every device's captures and runs the
nightly analysis. iPhones are pulled over `devicectl` as before. Every other Mac **hands off**
its own push-to-talk dictations to the hub over SSH (Tailscale, so it works away from home), and
then deletes the audio the hub's receipt lists. The hub's own push-to-talk dictations stay in its
vault where they are. Client Macs keep no reports, proposals or test cases: they read them live
from the hub.

### Setup

On the hub, once (and again after updating the repo, so the agents, the SSH key and the tailnet
listener run the new tool): `python3 scripts/training-pull.py install-agent --device <iPhone identifier>
--nightly-at 03:30`. It copies the tool to `TrainingVault/bin/training-pull.py` and restarts what runs
it, an installed listener included (it keeps the code it started with until then).

On each other Mac, with a personal build installed: **Settings › Dictation › Training › Hand Off
To Hub**, type the hub's SSH host (an `~/.ssh/config` alias such as `m5max`, or its Tailscale
name) and press **Connect**. The Mac:

1. makes its own key, `TrainingVault/hub/id_ed25519`, with the comment
   `afterword-training:<this Mac's device id>`;
2. sends the public key over the owner's **normal** SSH login (non-interactive: an SSH key or
   agent that already works with `ssh -o BatchMode=yes <host>`) to
   `training-pull.py authorize-mac` on the hub, which adds one line to `~/.ssh/authorized_keys`:

   ```
   command="/usr/bin/python3 -I '<vault>/bin/training-pull.py' serve --vault '<vault>' --device <id>",restrict ssh-ed25519 <key> afterword-training:<id>
   ```

   `restrict` turns off forwarding, PTYs and user rc files; the forced command pins the vault and
   the device id. Connecting again replaces that Mac's line and leaves every other line byte for
   byte. `authorize-mac` refuses a symlinked `authorized_keys`, and `--dry-run` prints the line
   without writing (to add it by hand);
3. checks the key with `status`, then saves the host as `hubHost`.

**Disconnect** deletes the key, the host and the hub's last receipt (so the hub's window and
purge stop applying here); the hub keeps what it collected until it expires.
Remove the Mac's line from the hub's `authorized_keys` to revoke the key.

### What the key can do

`training-pull.py serve` reads `SSH_ORIGINAL_COMMAND` and answers one JSON line:

| Request | Does | Reply |
| --- | --- | --- |
| `handoff` (a tar on stdin) | receives the Mac's store, files it with the same `pull` as a phone | `{"ok","receipt","ingested","reasons"}`, and `hubURL` when the tailnet listener is installed: a Mac whose `hub.json` has another address asks for it again |
| `status` | read-only: the hub's settings, every device's counts and last collection, the latest daily and weekly reports (with proposals), up to 50 test cases to approve | `{"ok","hub","devices","daily","weekly","cases"}` |
| `promote <dictation id>` | approves one test case (text only), like `training-pull.py promote` | `{"ok","fixture"}` |
| `delete-hub` | Delete Everything on the hub (below) | `{"ok","purgeBefore"}` |

Anything else exits 2. Errors never carry a record's text or a file path.

A handoff is received **before** the vault's lock is taken, into `TrainingVault/.handoff/`, under
limits (2 minutes idle, 30 minutes in all, 2 GB, 512 MB per file, 100,000 entries). The tar is
read entry by entry and never extracted with `tarfile.extract`: only regular files and folders
are accepted, and only the store's own paths (`device.json`, `tombstones.jsonl`, `<UTC
day>/<dictations|outcomes|typing|keystrokes>.jsonl` and `<UTC day>/audio/<id>.wav`); absolute paths, `..`,
links, devices and anything else are refused, and files are created with `O_EXCL | O_NOFOLLOW`. An
upload that stops before the archive's end marker (a connection dropped between two entries) is
refused whole. The upload's `device.json` must name the key's device id exactly (the ledger keys
records by it) and must not be the hub's own. It is then
filed by `pull` under the vault's lock: tombstones and generations first, the ledger of what was
forgotten, the hub's window and `purgeBefore`, a receipt naming the hub (`collectorID`,
`collectorName`). `pulls.jsonl` records it as `mac:<device id>`. The temporary folder is always
removed; a sweep removes one left more than an hour.

### When a Mac hands off

At launch (after 20 s), on wake (30 s), when the network comes back (15 s), a minute after each
kept dictation, a few seconds after Forget Last Dictation or Delete This Mac's Dictations, every
hour, and on **Hand Off Now**. One runs at a time; another request while it runs queues exactly
one more. Each handoff:

1. sweeps (the last receipt's window and purge apply first, so nothing already expired is sent),
   then copies (APFS clone) the store under its lock into `TrainingVault/.handoff/<uuid>/` — the
   device file, tombstones, and the JSONL and audio of each day that changed since the last handoff
   the hub filed or still holds audio (every day on the first handoff after launch or a failure, and
   on the hourly one); never `derived/`, the receipt or the lock;
2. tars it (`COPYFILE_DISABLE=1 /usr/bin/tar --no-mac-metadata`) and sends it on stdin to
   `ssh -i hub/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes <host> handoff`;
3. saves the receipt the hub answers with, then sweeps: the audio the receipt lists is deleted
   here (same device and generation), and the hub's window and `purgeBefore` apply here too.

If the hub can't be reached nothing is deleted and Settings shows why; the next trigger tries
again. "Collected by …" turns orange after **48 hours** without a successful handoff, and the
hub's reports list every device with its last collection, flagging any older than 48 hours.

### Deleting

- **Forget Last Dictation / Delete This Mac's Dictations** (on a Mac that hands off): deleted
  here at once (a content-free tombstone or a new generation first), then at the next handoff
  the hub applies the same to its copy. If the tombstone can't be written, nothing is deleted or
  handed off, and Settings says so. A record whose tombstone arrives first is never filed.
  A device whose `generation` goes backwards is refused, so an old copy can't bring back
  anything deleted.
- **Delete Everything on the Hub** (from a Mac that hands off, `serve delete-hub`) or **Delete
  Everything on This Mac** (on the hub): sets the hub's `purgeBefore` to now first (if it can't,
  nothing is deleted), then deletes every device's copies, the reports and the test cases; the
  hub's own capture is deleted in place and keeps its setting (if even its tombstone can't be
  written, everything in its folder but `device.json` goes). Every later receipt carries
  `purgeBefore`, so each iPhone and Mac deletes everything captured before it the next time it
  is collected.

## iPhones send over the tailnet (DEC-44)

The home `devicectl` pull reaches an iPhone only on the home network. Away from home, an iPhone
with Tailscale on sends its store to the hub itself, over HTTPS inside the tailnet: the keyboard
and the app each upload in a background `URLSession`, so an upload outlives the keyboard closing
and waits out a lift or a tunnel. The hub files it with the same `handoff` as a Mac (tombstones and
generations first, the ledger, the window and `purgeBefore`) and answers with the
receipt, which the phone saves; the phone then deletes the audio the receipt lists, exactly as
after a home pull. The hourly home pull stays: it is the backstop, and it is how a phone is paired.

### Setup (once, on the hub)

```bash
python3 scripts/training-pull.py install-listener [--port 8765] [--https-port 10000] [--dry-run]
python3 scripts/training-pull.py uninstall-listener [--https-port 10000]
```

`install-listener` copies the tool to `TrainingVault/bin/`, writes `TrainingVault/hub/http.json`
(`https://<the hub's Tailscale name>:<https port>`), installs a KeepAlive LaunchAgent
(`com.kmedved.afterword.training-listener`, `serve-http` on `127.0.0.1:<port>`, logs in
`TrainingVault/logs/listener.log`), and runs `tailscale serve --bg --https=<https port>
http://127.0.0.1:<port>`: reachable only inside the tailnet, never Funnel. It refuses ports 443
and 8443 (in use on the hub) and an HTTPS port `tailscale serve` already sends elsewhere.
`--dry-run` prints every file and command and changes nothing.

**Update the hub's Mac app before the iPhones.** A Mac build from before DEC-44 can't read
`ios-warm-session` dictations, so its sweep would take their clips for orphans and delete them
after the phone, trusting the receipt, has deleted its own copy.

### Pairing (nothing to do on the phone)

At the next home pull after `install-listener`, the hub mints a token for that phone
(`secrets.token_urlsafe(32)`), keeps only its SHA-256 in `TrainingVault/hub/tokens.json`
(0600), and copies `hub.json` onto the phone next to `collected.json`:

```json
{"schema":"afterword.training.hub-endpoint","v":1,"url":"https://<hub>.ts.net:10000",
 "token":"<secret>","deviceID":"<this phone's device id>","hubName":"M5 Hub","updatedAt":1765560000.0}
```

A token is bound to one device id: an upload whose `device.json` names another device is refused,
and the phone ignores a `hub.json` that names another device. Each later home pull checks the
phone's copy and writes a new token only when it is missing, stale or for another address. Only
home pulls (`devicectl`) provision; an upload never does. The token never appears in a log or a
reply.

### What goes, and when

| Endpoint | Body | Answer |
| --- | --- | --- |
| `POST /v1/handoff` | the store as a ustar archive, raw-DEFLATE compressed (`X-Afterword-Encoding: deflate`) | `{"ok","receipt","ingested","reasons"}`, the same as a Mac's SSH handoff |
| `POST /v1/diagnostics` | `keyboard.log`, `keyboard.prev.log`, `afterword.log`, `afterword.prev.log`, `last-dictation.json` (timings and engines, never text), flat | `{"ok","files"}` |
| `POST /v1/transcribe` | raw 16 kHz mono little-endian Int16 PCM (`X-Afterword-Sample-Rate: 16000`, optional `X-Afterword-Locale`, optional `X-Afterword-Encoding: deflate`); never written to disk | `{"ok","text","engine","asrMs","audioMs"}` from the hub's Cohere 2.0 (2B) via same-UID `shared-speech/hub-transcribe.sock` (or `503` `busy`/`unavailable`) |
| `POST /v1/transcribe/chunk` | the next piece of a dictation still being spoken: the same PCM, with `X-Afterword-Stream-ID` (`[A-Za-z0-9_-]{8,64}`) and `X-Afterword-Seq` (0, 1, 2, …) | `{"ok","nextSeq"}`; `409` `out-of-order` drops the stream, `503` `busy` when the hub holds too many |
| `POST /v1/transcribe/finish` | `application/vnd.afterword.finish`: a 4-byte big-endian length, that much JSON (`{"locale","cleanup":{…}}`, at most 64 KiB), then the last PCM. `X-Afterword-Seq` is the number of chunks sent, 0 for a dictation too short to have sent one | what `/v1/transcribe` answers, plus `formattedText`, `cleanedText` and `cleanupStatus`, `cleanupEngine`, `cleanupMs`, `cleanupReason`, `cleanupProvider`, `cleanupHTTPStatus`, `cleanupPaused`, `cleanupFailure` (why, for the device to show) when `cleanup` asked for it |
| `POST /v1/transcribe/abort` | `X-Afterword-Stream-ID` (or `{"streamId"}`) | `{"ok"}` |
| `GET /v1/ping` | — | `{"ok","hub","deviceID"}` (also sends a best-effort warm nudge to `hub-transcribe.sock`) |
| `GET /v1/context` | — | `{"ok","activeT3":[{"project","title","updatedAt"}],"activeT3Snippet","recentDictations":[{"text","at","source"}],"domainPhrases":[…],"autoDomainTerms":[…]}` (below) |
| `POST /v1/context` | `{"text","dictationId"}`: a dictation this device just finished, and its stream's id (a new one when nothing was streamed) | `{"ok"}` |

Connected Macs receive their own `hub.json` token over their existing restricted SSH key (`training-pull.py serve http-endpoint`).

**Dictations stream to the hub while they are spoken (CBT-119, [DECISIONS.md §33](DECISIONS.md)).** The iPhone keyboard, the iPhone's Warm Session and Macs not running Cohere 2.0 (2B) locally ping the hub at the press, then send what they hear about every 150 ms (`HubStreamingSession`). Stop only has the last fraction of a second left to send, and races the hub's answer against the local model, which has the whole recording (`HubTranscriptionRacer`):

| The device waits for the hub at most | Text and cleanup | Text only |
| --- | --- | --- |
| iPhone | 1.4 s plus 5 ms per second of audio, up to 2 s | 1 s plus 15 ms per second, up to 2 s |
| Mac | 1.2 s | 350 ms |

- **The hub also cleans up**, when the device's cleanup is a cloud model's: `cleanup` carries the device's settings, dictionary and what is around the cursor, and the hub adds `/v1/context`'s answer as `hubContext`. `Afterword-Mac` lets go of the GPU, formats the text and asks the provider over its own warm connection and with its own keys, stopping 300 ms before the device's deadline so the raw text still arrives. The first chunk already woke the model and opened that connection.
- **The device uses `cleanedText` as it is.** When the hub's provider failed, was late or is paused, Automatic runs Fast Local on the raw text. When the hub has no key, or its keys are all paused and the device has one, the device asks its own cloud model.
- **On `409`, `503`, a network that falls 8 s behind, or no hub**, the upload ends and the local model has the dictation at once. A device waits for a hub only if it answered when last asked. Verbatim, a dictation with an engine chosen by name, and Edit Mode's cleanup stay on the device.
- **The listener holds streams in memory only:** 8 at once, 10 MiB each and 24 MiB together, dropped after 30 s without a chunk or 330 s in all. It needs both `install-listener` run again and the hub's Mac app updated; until then a chunk gets `404` and the local model has the dictation.

**What the owner is doing now (`/v1/context`, DEC-101)** is background for cleanup's prompt ([DECISIONS.md §31](DECISIONS.md)). Devices fetch it as a dictation starts, keep it in memory and never wait for it, and post each finished dictation that didn't go into a secure field or a denied app. `activeT3` is T3 Code's five most recently active top-level threads, read from `~/.t3/userdata/statev2.sqlite` strictly read-only (`mode=ro`, at most 250 ms on a lock; empty when it can't be read). `recentDictations` holds five dictations for five minutes, 240 characters each, in memory only; a device's finished text replaces what the hub heard under the same `dictationId`, and a device doesn't post text the hub's answer already had. `domainPhrases` is up to 40 phrases and names that come up in at least three of the last 21 days' dictations (undone and re-dictated ones left out; four for a phrase with no name in it), worked out in the background every 15 minutes at most. It leaves out whatever the personal dictionary or `autoDomainTerms` already says, however it is spaced, capitalized or pluralized.

`activeT3Snippet` is what is being said in the thread the owner last wrote in, at most 800 characters: their newest message and the two newest others, without code blocks, link addresses, ids or Markdown. Agents write to each other's threads with the role `user` too and keep most threads busy, so only messages with `createdBy = 'user'` count as the owner's, and they pick the thread. `autoDomainTerms` is up to 80 names, words no dictionary has and phrases speech recognition keeps mishearing, each in at least two of the last 30 days' dictations, most misheard first. One dictation is enough for a word that was misheard as something that sounds like it ("call she" for "Kalshi"), or that the owner has also typed in T3 Code. Both lists leave out held-out days (DEC-121) and come from what was really said: the owner's edit, else the blind listen, else the words speech recognition heard and the owner kept (and, for `autoDomainTerms`, the approved fixtures). A word only cleanup wrote doesn't count, since it may have come from these lists. `autoDomainTerms` never repeats the personal dictionary either. **Learned from your dictations** in each app's dictionary settings lists them; one ignored there is left out of cleanup on that device.

After pulling a new `scripts/training-pull.py`, run `install-listener` again: the listener runs the copy in `TrainingVault/bin/`.

Every request carries `Authorization: Bearer <token>`. An upload holds `device.json`,
`tombstones.jsonl`, every day folder still holding audio (not yet collected), and every day whose
records changed since the last snapshot the hub accepted (two minutes' slack). **Send to Hub
Now** and the first upload to a hub send every day. The hub never deletes a record because an
upload left it out, so a partial upload is always safe, and one arriving late can't bring back
anything deleted (the ledger refuses purged ids, and a `generation` going backwards is refused).

- **Keyboard:** a minute after it keeps a dictation (Warm Session ones too), or as it closes if
  sooner; as it closes, typing alone when nothing went for an hour. It sends the keyboard's logs
  and `last-dictation.json` with it, at most every 15 minutes.
- **App:** when it opens, ten seconds after a Warm Session dictation, at once after **Forget Last
  Dictation** or **Delete Everything**, and on **Send to Hub Now** (Settings › Keyboard ›
  Training Capture › Away From Home, which also shows the hub, when it last sent, and why the
  last one failed). It sends the app's log too. When iOS ends the keyboard before an answer
  comes back, iOS wakes the app for it and the app files the receipt.
- One upload at a time: another isn't started while an earlier one from the same process isn't
  answered yet (with the hub out of reach that can be hours), or while one the other process sent in
  the last 10 minutes is still out, except by Forget, Delete Everything and Send to Hub Now. The
  same goes for diagnostics.
- Uploads use Wi-Fi or cellular, including in Low Data Mode (about 2–10 MB a day for the day's
  keystrokes and dictation audio). An upload gives up after 6 hours, and the next trigger sends again.
- **Receipt-gated:** the phone deletes a clip only when the hub's receipt for this exact device and
  generation lists it, the same rule as the home pull. Expired records are swept before every
  snapshot and never leave.

The hub keeps diagnostics apart from training data, in `TrainingVault/diagnostics/<device id>/`,
the latest copy of each file, for **7 days**; Delete Everything on the hub (from its Settings or
`serve delete-hub`) removes them.
`pulls.jsonl` records each upload as `tailnet:<device id>` (transport `https`).

### Warm Session clips

Whisper Mode is retired. When capture is on in a personal build, the app moves eligible Warm
Session audio to `.warm/<job id>.wav` with a draft record before publishing the text: only when the
keyboard's command said the field allows it, and its tray wasn't tapped by Stop. The keyboard keeps it
(`source: "ios-warm-session"`, through `appendDictation`, so the WAV is moved again, never copied) as
`typed` or `translated` when the text went in by itself, into the field it started in, which still passes
`KeyboardCapturePolicy`, and tracks a typed one's outcome like any keyboard dictation. Only the keyboard
that started it can say that much. Text offered for Paste is kept as `held`, whichever keyboard started it. Otherwise the clip is dropped at once, and
anything left in `.warm/` (no keyboard came up while the text was on offer) is deleted after an hour.

### T3 Tabs clips (DEC-72)

T3 Tabs on the iPhone hands its own dictations to Training Capture through an inbox in the narrow
shared-speech App Group (`group.com.kmedved.afterword.shared-speech`), since it can't reach
Afterword's private group (`SharedSpeechTrainingInbox` in AfterwordCore):

- `Library/Application Support/training-inbox/status.json`, written by the Afterword app at every
  send to the hub and whenever capture is turned on or off, paused or its window changes:
  `enabled` (capturing now) and `retentionDays`. T3 writes clips only while `enabled` is true; a
  Distribution build deletes the whole folder.
- One clip: `<id>.wav` (16 kHz mono 16-bit), then `<id>.json` written last by an atomic rename
  (`SharedSpeechTrainingInbox.deliver`): engine, raw, formatted and inserted text, T3's bundle id
  (`local.t3tabs.mobile`).
- The Afterword app files every complete clip before each send to the hub (on open, after a Warm
  Session dictation, after Forget or Delete Everything, from Send to Hub Now): `appendDictation`
  with `source: "ios-t3"`, `delivery: "t3-inbox"`, the WAV moved. It deletes clips captured
  outside the window, clips that arrived while capture was off or paused, unreadable ones, and
  WAVs whose JSON never came after a day. Clips wait in the inbox until Afterword runs, so none is
  lost inside the window.

The hub must run a build that knows `ios-t3`: an older one skips those lines when it reads, and
drops them when it rewrites a day's file for an expiry or a Forget.

## Nightly analysis (Phase 2)

Once a night the hub pulls each phone, then the Afterword Mac app (a personal build) runs
headless over the vault. The code is `AfterwordCore/Training/` (`TrainingNightly`,
`TrainingAttributor`, `TrainingCandidates`, `TrainingReportBuilder`) and
`App/Mac/Dictation/MacTrainingNightly.swift`; distribution builds compile all of it out.

### Set up and use

```bash
# On the hub, once: the hourly pull plus the nightly pull + analysis at 03:30 local time
python3 scripts/training-pull.py install-agent --device <identifier> [--nightly-at 03:30] [--app /Applications/Afterword.app]

# By hand, any time (add --device to pull first; --weekly for the weekly report, written on Sundays)
python3 scripts/training-pull.py nightly [--device <identifier>] [--weekly] [--max-clips N] [--no-retranscribe]

# Read the newest daily (or weekly) report
python3 scripts/training-pull.py report [--weekly]

# Approve test cases: list candidates, promote one (text only), list or remove approved ones
python3 scripts/training-pull.py cases [--days 7] [--all]
python3 scripts/training-pull.py promote --id <dictation id> [--expected "what it should have been"] [--note …]
python3 scripts/training-pull.py fixtures [--remove <id>]
```

`nightly` runs `Afterword.app/Contents/MacOS/Afterword-Mac --training-nightly --vault <vault>
[--weekly] [--propose [--g2-corpus scripts/dictation-g2-corpus.tsv]]`, which starts no window, menu bar item,
hotkey or sync, prints one JSON line and exits. Only a personal build has the flag; the app must be
one built from this branch or later. Each run appends a line of counts to `nightly.jsonl`; the
agent's output goes to `TrainingVault/logs/nightly.log`. Mac Settings shows the latest report.

### What a run does

1. **Sweep** the vault (expiry, purges, generations, orphaned derived files, reports).
2. **Re-transcribe** every kept clip that has no hub transcript yet (newest first across every
   device, at most `--max-clips` a run) with **Cohere 2.0 (2B)** on Metal 4 and **Parakeet** (the
   installed Mac default) as a second reference. Only installed models are used: never a download
   or a model upgrade, at any clip length. Each clip is re-checked as kept and
   inside its window right before each engine. The result is written only if it still is, under
   the vault's lock, so Delete Everything can't run in between: an expired or forgotten clip is
   never processed. An engine that can't load is reported once in the report's notes, not retried
   per clip. A named `--parakeet-variant` that isn't installed fails the run at start, even when
   every clip already has a Parakeet transcript; it is never swapped for another. The hub's
   transcripts are kept per engine, so switching the variant applies to clips not yet transcribed.
3. **Attribute** each dictation against its outcome and the hub's transcripts
   (`derived/<id>.attr.json`):
   - **edited**: every change from what went in to what the user left is put in one bucket:
     - **ASR miss**: the engine misheard (a hub engine heard it right, or nothing else explains it);
     - **formatting**: only case or punctuation changed, or formatting changed words the engine had right;
     - **sound-alike**: a name or term heard as something that sounds like it (a dictionary entry would fix it);
     - **cleanup over-edit**: cleanup removed words the user put back;
     - **cleanup under-edit**: the user deleted hesitations (um, uh…) or a stutter;
     - **reworded**: the user changed what they said. It is listed but excluded from error rates.
   - **unchanged / undone / re-dictated / unknown** (every Mac dictation): no edit to go by.
     Kept as typed is not proof it was right: on the street the owner sends what came out. Only
     the hub's engines *independent* of the one that made the text count; Cohere 2B doesn't
     check Cohere 2B. It is **probably misheard** when:
     - with two or more, they agree with each other (within 15 %) and miss what went in by 20 % or more;
     - with two or more, they all heard a short span (up to four words, with the same
       neighbours) the same way and the engine used heard it differently ("Passing, does this"
       where both heard "Testing, does this"); a hesitation one writes and another drops never counts;
     - with only one (a Mac dictation made by Cohere 2B has only Parakeet), it misses what went in by a third or more.

     Its evidence says which (`references-agree` or `reference:<engine>`). Probable misses never
     feed proposals. A dictation kept as typed that is probably misheard counts its misheard
     words in the error rate and is no longer a "must not change" case or the yardstick for
     engine comparisons (it used to be both, so the engine that ran could never lose).
4. **Propose** *(off by default per DEC-139; opt-in with `--propose`)*: Hub `/v1/context` `autoDomainTerms`
   and manual synced dictionary replacements handle vocabulary learning, while historical nightly rule
   proposals generated noisy unused candidates (`0` applied). When explicitly enabled with `--propose`,
   fixes from the window's misses and typing are scored **fixes N / breaks M**: the
   number of cases it moves closer to, and further from, what was wanted, on
   - your edits (what you changed them to),
   - the dictations you kept as typed (must not change, unless probably misheard),
   - the approved test cases,
   - the G2 bench's 40 reference sentences (`scripts/dictation-g2-corpus.tsv`; must not change),
   - and, for typing, the autocorrections you undid against the ones you kept.

   Proposal kinds:
   - dictionary replacements (`DictationReplacement`), applied through `DictationVocabulary`;
   - dictionary terms, applied through `SoundAlikeSpelling` (only capitalized words of letters,
     the ones it applies in prose; anything else stays a replacement);
   - cleanup filler rules;
   - "leave this cleanup engine's text as formatted" (its rules or prompt over-edit);
   - typing "stop correcting X to Y" (decoder allowlist);
   - engine comparisons per source (only engines other than the one that ran).

   A ⚠ marks a replacement made only of ordinary words. **Nothing is applied**: try a proposal in
   Settings (dictionary, cleanup) or code (typing), then watch the next reports.
5. **Report**: trends updated for days wholly inside the window (`reports/trends.jsonl`; a day's
   counts are only ever raised, so a device's shorter window or a forgotten dictation never
   erases them), and
   the daily report (captures from the last 24 hours) plus, on Sundays, the weekly one (7 days).
   Each has a summary by source (iPhone keyboard, Mac push-to-talk), error words by bucket, the
   no-outcome and probably-misheard counts, how far each engine's text is from the hub's
   transcripts, typing corrections and the autocorrect undo rate, the trend lines, the worst
   misses (quoted, each with its `promote` command), and the proposals.

### Expiry

The window from capture applies to everything a run makes: re-transcriptions and attributions sit
beside their dictation and go with it; reports carry their sources and go when the first of them
does (see the vault format above). Mac Settings and `report` check a report's sources again when
reading it, so a report whose dictation was just forgotten is hidden even before the next sweep
deletes it. Only the counts in `trends.jsonl` outlive the window. Test cases are text only and
leave the window only by explicit `promote`. `promote` checks the window once it holds the vault's
lock. Every change to the test cases, from the Mac or the pull tool, holds `.fixtures.lock`: a
removal or a lower cap is never undone by a promotion running at the same moment.

A run whose report can't be written exits non-zero, and `nightly.jsonl` records it as a failure.

## Clip health, alerts and blind listening (DEC-51)

The owner learned the Duo keyboard was transcribing badly only by noticing it: four street
dictations had run on Apple Speech because Cohere Nano was set aside, and the reports had no line
for it. The process below needs no labelling from him.

**Runs by itself:**

- **At every ingest** (each `devicectl` pull, Mac SSH handoff and tailnet upload, and every hourly
  run, which also covers the hub's own captures), `training-pull.py` checks the last 48 hours of
  captures per device and posts a Mac notification (`osascript`, so it shows as Script Editor's;
  allow it in System Settings › Notifications the first time) for:
  - **fallback**: 2 or more dictations within an hour that the chosen engine didn't take
    (`fallbackReason` set: "set aside after the keyboard closed while loading", "still loading",
    "short of memory"…), so an install that wipes Nano's compiled cache is caught too;
  - **rejected**: 3 or more within an hour undone or re-dictated;
  - **gap**: a clip with 100 ms or more of exact-zero samples inside it (a live microphone never
    gives that: the mic was suspended upstream), whatever `droppedChunks` and `captureComplete` say,
    or one whose capture measured audio lost to an interruption (`zeroSeconds`, `missingSeconds`;
    only the capture can know about time that never reached the file). Time still missing at Stop
    (`missingAtStopSeconds`) is reported as lost "at the end", not "mid-clip"; the nightly report
    counts such a clip as captured short;
  - **cleanup** (CBT-109): cloud cleanup refused with HTTP 401, 402 or 403 (a revoked or wrong key, credits out) on 3
    or more dictations since the last cleanup that worked. The text still goes in, without cleanup, so nothing on the
    phone shows it. Read from the kept records (`cleanupHTTPStatus`, or `http_402` in `cleanupReason` or
    `cleanupError`) and from the dictation lines of the phone's uploaded `keyboard.log` (every dictation, kept or not;
    a line and a record within 30 s are one dictation). It names the provider, the status, the count and the fix
    (credits, or the key, or another provider in Settings › Keyboard › Cleanup). One alert per run of failures; a
    cleanup that works again ends the run, and the next run alerts again.

  At most one alert per device and kind per 6 hours of captures; a phone catching up with
  several bursts at once gets one alert covering them all. Each goes to `alerts.jsonl` (counts,
  capture times, engine names and the capture's own reasons, never the words), kept only while
  the captures it counts are inside the window and removed by Delete Everything.
  `training-pull.py check [--now <unix time>] [--dry-run]` runs it by hand or replays a past moment.
- **In T3 Code too (CBT-72, DEC-61):** the owner is never at the hub, so each alert is also sent,
  word for word, as a message to the PM thread in T3 Code (`t3 thread send`, which queues behind a
  busy turn), and the PM relays it. `hub/t3.json` names the thread. An alert T3 has taken is
  marked `"t3": true` in `alerts.jsonl` and never sent again; one T3 didn't take (server down) is
  tried again at every check for a day. Turning it on sends the last day's alerts it hasn't had. An
  alert either one took is never raised again.

  ```bash
  python3 scripts/training-pull.py alerts-to-t3 --thread <T3 thread id> [--t3 ~/.local/bin/t3]
  python3 scripts/training-pull.py alerts-to-t3 --off   # back to the hub's notifications only
  ```
- **Nightly**: the report gains a one-line summary, which is also posted as the night's notification
  ("7 dictations · 4 fell back to another engine (…) · 4 undone or re-dictated · 1 probably misheard ·
  5 noisy · 1 with audio lost mid-clip · 7 on a Bluetooth headset mic"), and a **Clip Health**
  section per source: fallbacks by reason and the engines that ran, kept-but-probably-misheard,
  noisy (noise floor above −50 dBFS), captured short (dropped chunks or incomplete), audio lost
  mid-clip, and the microphone each clip sounds like. The microphone is read from the audio, not
  from the keyboard's label (WebKit calls AirPods "iPhone Microphone"): a headset's Bluetooth call
  link cuts the sound off near 10.7 kHz, so 11–11.9 kHz sits 15 dB or more below 9.3–10.3 kHz
  (measured: phone mic −7 to +2 dB, AirPods −28 to −51 dB). The hub's transcripts resample
  each clip to 16 kHz with `AVAudioConverter` (`MacDictationAudioFile.read16kMono`); another
  resampler can shift Nano's output slightly.

**Hourly, by itself (CBT-69, DEC-56).** The hub's scheduled blind listening runs with `--all`.
An audio-capable model hears all eligible unheard clips from the last 7 days before it sees
any engine's text, the owner's edits or what he remembers. A manual run without `--all` listens
only to flagged clips (fallback, undone or re-dictated, a gap, noisy, captured short, engines
disagree). Unflagged clips are tagged `"selection": "unflagged"` and scored separately. Listening
transcripts stay in the vault and expire with their clip.

```bash
# On the hub, once: run `listen-auto` hourly and at login (LaunchAgent com.kmedved.afterword.training-listen,
# log TrainingVault/logs/listen.log: one line per run, counts and the listener used, never the words)
# With 240 dictations a day, 20 an hour one at a time falls behind: --workers 4 --max 60
python3 scripts/training-pull.py install-listen-agent --all [--workers 1] [--max 20] [--interval 3600] [--codex ~/.local/bin/codex]
# The off switch: no clip is sent any more (what was heard stays, and expires with its clip)
python3 "$HOME/Library/Application Support/Afterword/TrainingVault/bin/training-pull.py" uninstall-listen-agent
# By hand: what would go now, or send it now
python3 scripts/training-pull.py listen-auto [--all] [--days 7] [--max 20] [--workers 1] [--dry-run]
```

Each clip goes alone, as a 24 kHz copy named `clip.wav` in a scratch folder under `.replay/`
(removed as soon as it's heard, else by the next sweep or Delete Everything), to `codex exec -m
gpt-6.3-astra` (read-only sandbox, stdin closed, a JSON schema for the answer). `LISTENERS` in
`training-pull.py` is the order models are tried in: a listener out of usage (its error says
usage limit, rate limit, quota or 429) rests until the time it gives, else an hour, recorded in
`listen-state.json`, and the next one takes over; with none left the clips wait for a later run.
Today there is only one: asked the same way, `gpt-6.2-sol` and `gpt-6.1-terra` answer that they
can't hear audio, there is one Codex account, and no Gemini CLI on the hub. An answer that says it
didn't hear the audio, or that doesn't parse, is a failed try; a clip is tried at most 3 times. Codex
failing outright (signed out, offline, no answer in 5 minutes) is one only in a run where it answered
for another clip; two such failures in a row end the run, and those clips go last in the next.
Clips over 3 minutes aren't sent. An empty queue calls no model.

The same steps by hand, for another listener:

```bash
# Flagged clips nobody has heard yet: id, device, time, the WAV's path, flags. No text.
python3 scripts/training-pull.py listen [--days 2]
# What the listener heard, kept beside the dictation (expires and is forgotten with it)
python3 scripts/training-pull.py listen --record <id> --listener <model> <<< '{"transcript": "…", "defects": ["…"], "notes": "…"}'
```

Give the listener only the audio (copies under neutral names keep it blind) and ask for a verbatim
transcript with restarts and hesitations, `[word]` for anything not certain, `[...]` for speech it
can't make out, and the audio's own defects with times. The next nightly scores each engine on the
words heard for certain only (uncertain words and inaudible stretches count for nothing), reports
how much was unscorable, and sorts each clip's trouble into **capture** (audio measurably lost: a
gap or a short capture; the noise the listener describes is shown beside the clip, not counted as
lost audio), **fallback**, **recognition** (what ran, before cleanup) and **cleanup** (what went in
is worse than what ran), in a **Listened (Blind)** section (separate **Flagged clips** and
**Unflagged clips** tables when both exist) showing each engine's pooled Verbatim WER, Wrong+Extra
(`Sub+Ins`) rate, and No-filler WER on audible words. `derived/<id>.listen.json` holds the transcript, so
it follows the dictation's window, Forget and Delete Everything like every derived file; nothing is
kept longer on the hub. The clip itself does leave it: the scheduled listener sends it to the model's
provider (OpenAI, for Codex).
