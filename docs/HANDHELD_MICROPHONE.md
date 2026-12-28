# Handheld microphone (personal builds)

A Rabbit R1 used as a wireless microphone for this Mac. Hold its side button and speak: the R1 records with its own
microphone and sends the audio over the tailnet, and the words go in at this Mac's cursor as if Right Option had been
held. Click the button instead and it records a note, until the next click, which lands in the library with its audio.

The R1 app, its button module, the pairing tool and the wire protocol are in the owner's `rabbit-r1-mic` project
(`docs/PROTOCOL.md` there). Everything here compiles only into personal builds (`AFTERWORD_OWNER_BUILD`).

## How it fits

```
R1 ── TCP 47611, tailnet ──► MacHandheldReceiver
                               ├─ held:    MacDictationController.startHandheld ─► the push-to-talk pipeline
                               │            (DictationForwardingSink is fed by the R1 instead of the Mac's microphone)
                               └─ clicked: Dictation/Handheld/incoming/<id>.pcm ─► AfterwordStore's import ─► library
```

| File | What |
| --- | --- |
| `Packages/AfterwordCore/.../Dictation/Handheld/HandheldMicrophone.swift` | Wire format, peer and token checks, when a late dictation may still be typed. Pure, unit-tested. |
| `App/Mac/Dictation/MacHandheldReceiver.swift` | The listener, one connection per recording, notes on disk |
| `App/Mac/Dictation/MacDictationController.swift` | `startHandheld`, `finishHandheld`, `cancelHandheld`: a second audio source for a dictation |

A handheld dictation uses the same engine, formatting, cleanup, secure-field and focus checks, insertion, history and
Paste Last as the hotkey's, and never presses Return.

## Rules

- **Nothing listens until a device is paired.** `Dictation/Handheld/devices.json` holds each device's name and the
  SHA-256 of its token, never the token. The project's `tools/pair.py` writes it; Afterword follows it within two seconds,
  so removing a device there locks it out.
- **Only the tailnet and this Mac may connect.** Any other address is reset before it can send a byte; then the token is
  checked. Only the copy of Afterword that owns the hotkey listens.
- **Never typed into the wrong place because it was late.** The R1 counts the release from this Mac's own `ready`, so a
  bad connection makes it look earlier, never later. Up to one second counts as on time, like the hotkey. Up to ten seconds it is typed only if nobody has pressed a key, clicked or
  switched apps on this Mac since the release. After that, if the Mac is locked, or if Afterword has restarted since, never. What isn't typed waits under
  Paste Last, or only in the history when something newer was dictated here meanwhile (`HandheldDelivery`).
- **A password field only stops what was on its way into it.** Then nothing is typed or kept, as with the hotkey. One that
  has the cursor when a late dictation arrives, or a locked Mac's, had nothing to do with it, so the words are kept.
- **Never lost.** The R1 deletes a recording only after a final answer, and `kept` is said only once the text is in the
  history file. A dropped dictation is discarded here and sent
  again whole; a dropped note resumes. A note is answered `saved` only after its SHA-256 matched and the library has it.
- **Never twice.** The last 100 results are remembered by recording ID, and a note keeps its ID in the library.
- **One dictation at a time, and this Mac's own comes first.** While the hotkey or T3 is dictating the R1 is told `busy`
  and tries again. Pressing the hotkey while the R1's audio is coming in does the same: the R1 sends it again.
- A held dictation's audio is ephemeral like the hotkey's (Training Capture keeps it under the same setting). A note's
  audio is kept as the R1's own 16 kHz samples, in `.caf`.

DEBUG builds take another port from `AFTERWORD_HANDHELD_PORT`, so a test copy can run beside the installed app.
