# Handheld microphone (personal builds)

A Rabbit R1 used as a wireless microphone for this Mac. Hold its side button and speak: the R1 records with its own
microphone and streams audio to the paired Mac. The words go in at this Mac's cursor as if Right Option had been
held. Click the button instead and it records a note, until the next click, which lands in the library with its audio.

The R1 app, its button module, the pairing tool and the wire protocol are in the owner's `rabbit-r1-mic` project
(`docs/PROTOCOL.md` there). Everything here compiles only into personal builds (`AFTERWORD_OWNER_BUILD`).

## How it fits

```
R1 ── TLS 47613, local Wi-Fi ┐
   ── TCP 47611, tailnet ────┴► MacHandheldReceiver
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
Paste Last as the hotkey. For speed, ordinary handheld holds on Automatic use Afterword's local formatting rules,
dictionary and replacements. Explicit cleanup choices, custom modes, edits and the Mac hotkey keep their usual behavior.

**Copy** sends a held dictation to the Studio's general pasteboard only. It replaces the previous clipboard as
a normal Copy would. Paste on a nearby iPhone using the same Apple Account with Handoff, Bluetooth and Wi-Fi on.
The acknowledgment confirms the Mac write. The iPhone does not report whether you pasted.
An offline recording can go to history but never overwrites a later clipboard.

**Dictate** is the R1's default. **T3 Send** is an explicit choice on its screen. It requests a single submission only
on the initial live connection and only in T3 Tabs. The same empty named composer, window, thread route and field
must stay focused through release. Afterword checks for input on the Mac, inserts the words, verifies the exact draft
and activates that composer's Submit, Queue or Steer button. It never presses Return. A changed target keeps the
dictation for Paste Last. If T3 does not clear the draft after a press, the R1 says to check T3 and does not retry.

## Rules

- **Pair over USB.** Use `tools/r1 pair-wifi` on the Mac and select Studio Wi-Fi on the R1. On an already paired
  Studio, stop the old R1 Dictation helper and link `~/Library/Application Support/R1 Mic/wifi` as
  `~/Library/Application Support/Afterword/Dictation/Handheld/wifi`. The directory stays private to this Mac.
  It contains the paired certificate (`studio.pem`), local private key (`studio-key.pem`), and the 32-byte
  SHA-256 digest of the R1's random token (`r1.sha256`). Only the certificate and token go to the R1, by cable.
  The R1 checks the certificate and host name on every connection. This listener accepts local Wi-Fi over TLS only.
- **Optional tailnet pairing** uses `tools/pair.py` and a separate `Dictation/Handheld/devices.json` allowlist.
  The tailnet port accepts only tailnet addresses and this Mac. Tokens cannot cross between listeners.
- **Only the hotkey owner listens.** Each listener follows its pairing file within two seconds. Remove the Wi-Fi
  link or its token digest to stop Wi-Fi. Removing the link leaves the original pairing available to the old helper.
- **Offline audio stays out of the current app.** Dictations explicitly sent from the outbox, opened more than 1.5 s
  after the press, or released before the Mac was ready go to history. Live holds also require unchanged focus.
- **Never typed into the wrong place because it was late.** The R1 counts the release from this Mac's own `ready`, so a
  bad connection makes it look earlier, never later. Up to one second counts as on time, like the hotkey. Up to ten seconds it is typed only if nobody has pressed a key, clicked or
  switched apps on this Mac since the release. After that, if the Mac is locked, or if Afterword has restarted since, never. What isn't typed waits under
  Paste Last, or only in the history when something newer was dictated here meanwhile (`HandheldDelivery`).
- **A password field only stops what was on its way into it.** Then nothing is typed or kept, as with the hotkey. One that
  has the cursor when a late dictation arrives, or a locked Mac's, had nothing to do with it, so the words are kept.
- **Never lost.** The R1 deletes a recording only after a final answer, and `kept` is said only once the text is in the
  history file. Every completed transfer is checked against the SHA-256 of the raw audio. A dropped dictation is discarded here and sent
  again whole; a dropped note resumes. A note is answered `saved` only after its SHA-256 matched and the library has it.
- **Never twice.** The last 100 results are remembered by recording ID, and a note keeps its ID in the library.
- **One dictation at a time, and this Mac's own comes first.** While the hotkey or T3 is dictating the R1 is told `busy`
  and tries again. Pressing the hotkey while the R1's audio is coming in does the same: the R1 sends it again.
- A held dictation's audio is ephemeral like the hotkey's (Training Capture keeps it under the same setting). A note's
  audio is kept as the R1's own 16 kHz samples, in `.caf`.

`AFTERWORD_HANDHELD_PORT` overrides only the tailnet port in DEBUG builds. A demo app does not own live dictation.
