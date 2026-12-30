# Afterword: agent handoff

Afterword records and transcribes audio on the owner's Apple Watch, iPhone and Macs, both sides of their calls on a
Mac included, and types what they dictate: Mac push-to-talk (hold Right Option) and an iPhone keyboard. Swift 6, one
owner, personal builds.
Speech is transcribed on the owner's own devices. What leaves them: the text of a dictation, for cleanup and
translation through the owner's API keys (a saved key turns on cloud cleanup in every app), with up to 80 personal
dictionary words, a custom mode's instructions and, in Edit Mode, the selection, and unless "Send context" is off, the
text around the cursor, the app and window names, the last five minutes' dictations and project identifiers and, in
personal builds, text on screen, what was just copied and the newest messages of a T3 Code thread, never the audio;
with a cloud summary model selected, a recording's transcript for a requested summary or question, or its opening text
for a generated title, including on new recordings when auto-title is on (Apple Intelligence on the device is the
default); and, in personal builds only, eligible clips the hub sends to a Codex audio model for scheduled blind
listening (`--all`) ([TRAINING_CAPTURE.md](docs/TRAINING_CAPTURE.md)).

## Where things are

| Path | What |
| --- | --- |
| `Packages/AfterwordCore` | Everything without UI: models, local store, queue, formatting, dictionary, cleanup, Training Capture, the `afterword` CLI |
| `Packages/AfterwordKeyboardKit` | The iPhone keyboard, adapted from Hex. Read `UPSTREAM.md` before touching `FullKeyboard/` |
| `App/Shared` | Capture, playback, CloudKit sync, engines, `AfterwordStore` |
| `App/Mac`, `App/Mac/Dictation`, `App/Mac/Calls` | Mac app, push-to-talk, and call recording ([CALL_RECORDING.md](docs/CALL_RECORDING.md)) |
| `App/iPhone`, `App/iPhoneWidgets`, `App/Keyboard`, `App/Watch`, `App/ShareExtension` | The other targets |
| `AfterwordCore/Notes`, `App/{Shared,Mac,iPhone}/Notes` | Notes: Markdown files, their sync, screens and `afterword notes` ([NOTES.md](docs/NOTES.md)) |
| `AfterwordCore/Private`, `App/{Shared,iPhone}/Private` | The Private section: sealed recordings and notes, their key, sync and screens ([PRIVATE.md](docs/PRIVATE.md)) |
| `scripts/training-pull.py` | The hub: collects devices' captures, nightly analysis, HTTPS listener |
| `scripts/asr-bench` | Speech-engine accuracy and latency bench |

Machines: the Mac Studio is the daily Mac. The M5 Max MacBook Pro is the always-on hub: it transcribes the
library in the background and runs the Training Capture agents. In personal builds the iPhone keyboard, and a Mac
without Cohere 2B, also stream each dictation to the hub as it's spoken and use whichever answer comes first
(`HubStreamingSession`, `HubTranscriptionRacer`). Agents usually run on the hub, beside the owner's live app.

## Personal builds have no privacy limits (DEC-101, the owner's standing rule, 2026-12-26)

- In personal builds (`AFTERWORD_OWNER_BUILD`), optimize only for accuracy, latency and everyday use. Never gate,
  throttle or warn about data leaving the device, and don't propose it.
- `AFTERWORD_DISTRIBUTION` stays clean: no Training Capture or hub code, strings included.
- The Private section is the exception: nothing in it leaves the device but sealed, into the owner's own iCloud.
- What protects the text stays: never into a password or secure field, never press Return, never change literal paths
  or CLI flags, never lose audio, never swap an engine asked for by name.

## Never break these

1. Never record only into a file whose index is written on close (`.m4a`, AAC in `.caf`): a kill loses it all.
2. The Watch deletes audio only after it has saved the iPhone's receipt; the iPhone sends one only after it has
   taken the file, checked its SHA-256 and saved the audio and the ledger entry.
3. Syncing metadata to the iPhone never downloads audio or attachments (CloudKit zones `Audio` and `PrivateAssets`,
   apart from `Library` and `Private`).
4. Deleted recordings never come back: `trashedAt`, then a permanent `deletedAt` tombstone, conditional saves,
   and the iPhone's ingest ledger.
5. An engine asked for by name is never silently replaced. Queue attempts are fenced by `attemptId`, with a
   two-crash guard.

Push-to-talk adds its own (never into a secure field, never into the wrong app, never presses Return):
[MAC_DICTATION.md](docs/MAC_DICTATION.md#invariants-dictation-specific-on-top-of-the-five-in-agentsmd).

## Working here

- The real library is `~/Library/Application Support/Afterword`. Any extra copy of the Mac app you launch needs
  `--seed-demo -ApplePersistenceIgnoreState YES`, or it opens that library.
- A LaunchAgent reopens the installed app after a crash or a kill (`LoginItemService`); only a normal Quit keeps it
  closed.
- `AFTERWORD_OWNER_BUILD` (personal) and `AFTERWORD_DISTRIBUTION` are the two build variants. Training Capture
  must not compile into the second; `verify-all.sh` checks.
- `THIRD_PARTY_NOTICES.md` (a link to the keyboard package's copy) ships in every app. Add an entry with any new
  model or ported code.
- Decisions and rejected ideas are in [DECISIONS.md](docs/DECISIONS.md). Search it before proposing an engine,
  a default or an architecture change.

```bash
./scripts/verify-all.sh                              # everything; run before merging
cd Packages/AfterwordCore && swift test              # core tests
cd Packages/AfterwordKeyboardKit && xcodebuild test -scheme AfterwordKeyboardKit \
  -destination 'platform=iOS Simulator,name=iPhone 17'
xcodebuild -project Afterword.xcodeproj -scheme Afterword-Mac -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO build                      # Mac; use Afterword-iPhone for iPhone + Watch
```

## More

[Mac dictation](docs/MAC_DICTATION.md) · [Handheld microphone](docs/HANDHELD_MICROPHONE.md) · [Call recording](docs/CALL_RECORDING.md) · [Notes](docs/NOTES.md) · [Private](docs/PRIVATE.md) · [Training Capture and the hub](docs/TRAINING_CAPTURE.md) ·
[Speech bench](docs/ASR_BENCH.md) · [Imported recordings](docs/IMPORT.md) ·
[Personal and release builds](docs/RELEASE_PIPELINE.md) · [Architecture and hardware checks still open](SPEC.md)
