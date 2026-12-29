# Handheld microphone (personal builds)

A paired Rabbit R1 records through its own microphone. Roll up for Dictate or down for Notes. You can tap either mode or choose Copy by touch.

- **Dictate** starts and stops a draft with two short clicks. Hold the side button and release to submit in T3 Tabs.
- **Notes** saves the recording in the library. Click to start and click again to save, or hold and release.
- **Copy** puts the words on the Studio clipboard so they can be pasted on a nearby Apple device.
- **T3 PMs** opens a project picker on paired Wi-Fi. Hold to speak, release to review, then click once to confirm.

The R1 app, its button module, the pairing tool and the wire protocol are in the owner's `rabbit-r1-mic` project
(`docs/PROTOCOL.md` there). Everything here compiles only into personal builds (`AFTERWORD_OWNER_BUILD`).

## How it fits

```
R1 ── TLS 47613, local Wi-Fi ┐
   ── TLS 47614, Tailscale ──┤
   ── TCP 47611, legacy ─────┴► MacHandheldReceiver
                               ├─ words: MacDictationController.startHandheld → push-to-talk, T3 or Copy
                               └─ note:  Dictation/Handheld/incoming/<id>.pcm → AfterwordStore → library
```

| File | What |
| --- | --- |
| `Packages/AfterwordCore/.../Dictation/Handheld/HandheldMicrophone.swift` | Wire format, peer and token checks, when a late dictation may still be typed. Pure, unit-tested. |
| `App/Mac/Dictation/MacHandheldReceiver.swift` | The listener, one connection per recording, notes on disk |
| `App/Mac/Dictation/MacDictationController.swift` | `startHandheld`, `finishHandheld`, `cancelHandheld`: a second audio source for a dictation |

A handheld dictation uses the same engine, formatting, cleanup, secure-field and focus checks, insertion, history and
Paste Last as the hotkey. For speed, ordinary handheld holds on Automatic use Afterword's local formatting rules,
dictionary and replacements. Explicit cleanup choices, custom modes, edits and the Mac hotkey keep their usual behavior.

**Copy** sends the dictation to the Studio's general pasteboard only. It replaces the previous clipboard as
a normal Copy would. Paste on a nearby iPhone using the same Apple Account with Handoff, Bluetooth and Wi-Fi on.
The acknowledgment confirms the Mac write. The iPhone does not report whether you pasted.
An offline recording can go to history but never overwrites a later clipboard.

R1 Mic 1.10 remembers the last home address that passed the Studio's TLS checks. A miss while a VPN is active can try the Studio's paired Tailscale address before a fresh local lookup. Both TLS routes verify the same local hostname and paired certificate before transmitting the token. Only a verified home lookup changes the saved home address. Recordings whose first connection takes over 1.5 seconds go to history.

**Dictate** is the default. Tapping it checks the current editor and sends no audio or text. A hold of 300 ms or longer requests a single submission only
on the initial live connection and only in T3 Tabs. You may paste first. Put the caret where you want to dictate and leave
the selection collapsed. The same named composer, window, thread route, text and caret must remain in place through release.
Afterword reads the editor text and caret together and uses that same snapshot to choose spaces and verify the insertion.
When a paired live hold starts in the T3 conversation outside the editor, Afterword can ask the front T3 window
to focus its only visible message editor. T3 restores its own cursor. Another text input, a dialog, a selection in
the editor or multiple visible editors prevents automatic focus. The request expires after 400 ms and carries
no prompt. Afterword verifies the window, editor and draft after focus and again before sending. Normal taps
stay with the original cursor. When T3 cannot restore focus, Afterword can only reread the same field.
It checks for input on the Mac and inserts the dictated words once. T3 can briefly show an intermediate value, so Afterword
can reread the editor over 300 ms. An empty editor can show Stop or Resume in place of the submit button. Afterword never presses those controls. It activates Submit, Queue, Steer or the configured Compact and send action only when the whole draft matches the original with
the exact insertion and the same chat still has focus. A failed verification leaves a draft and logs the reason without the text.
The button is pressed at most once. If T3 does not clear the draft, the R1 says to check T3. It never presses Return.

If macOS Secure Input is already on, a paired R1 advertising `earlyBlock` gets a `blocked` reply to the Dictate check or a live cursor recording on an unlocked Mac. The recording gets this reply before `ready`, so no audio leaves the R1 and the owner gets the warning immediately. This leaves the release and insertion checks in place. Older clients keep the original behavior. The receiver logs device timing separately from its conservative release estimate. Timing reported by the R1 never relaxes any delivery check.

With Training Capture enabled, eligible R1 insertions follow the [Mac push-to-talk capture policy](TRAINING_CAPTURE.md).
The training record identifies the microphone with `micReason: "rabbit-r1"`. The record includes only the dictated addition
as inserted text. The original composer draft is used in memory to check the send. Notes go to the library.

### Changing a draft to a send

On paired Wi-Fi with R1 Mic 1.9, click to start, then double-click at the end to submit the focused T3 draft. Start the extra click within 400 ms of releasing the stop click. The first stop click types immediately. Only a live draft whose original editor and caret were verified can offer an extra click. The separate `sendDraft` command names that recording and carries no text. The offer is consumed once, expires after four seconds and is omitted from replayed receipts. Before pressing the T3 button Afterword rechecks the unlocked session, chat, entire draft and caret. When T3 exposes the empty paragraph as one line break, the first paste can replace it. Afterword accepts this only if the entire result equals the dictated insertion and the cursor is at its end. Existing text and line breaks in a nonempty draft are verified exactly. It never retypes the words or retries a button press.

For cable-free diagnosis, the Studio's `afterword.log` records `R1 Wi-Fi` and `R1 Tailscale` events with app build number, command, short recording identifier and PM state. A PM review can finish with a confirmation, Back, loss of focus or timeout. The log includes no PM transcript or pairing credential.

## T3 project managers

The Studio must be unlocked. R1 Mic sends PM audio as `pm`, which bypasses the cursor and clipboard. Both paired TLS listeners share a two-minute draft in memory and return a transcript to the R1. Late or recovered audio can reach history only. A separate `pmSend` must match the device, destination and recording ID. Afterword sends its own transcription. It never accepts message text from the handheld.

T3 Tabs connects to `shared-speech/r1-pm.sock` using the existing app identity checks. The separate connection carries project lists, confirmations and status checks. T3 resolves the current Hub PM and queues the confirmed words. An interrupted acknowledgment can be checked with **Last request**. Afterword saves only the latest request ID, device digest, destination key and state in `Dictation/Handheld/last-pm.json`. The regular microphone works independently of this connection.

T3 reads the runs from the destination Mac for each queue check and status lookup. Afterword rechecks stopped turns because they can resume. If a lookup fails, the R1 labels saved progress as **Last known status**. An uncertain send is never retried. Check the PM conversation before sending a new instruction.

For an eligible recording, Training Capture receives the dictated words after T3 acknowledges delivery. The training record uses `rabbit-r1` and delivery `t3-pm`. T3 adds its own project context separately.

## Rules

- **Pair over USB.** Use `tools/r1 pair-wifi` on the Mac and select Studio Wi-Fi on the R1. On an already paired
  Studio, stop the old R1 Dictation helper and link `~/Library/Application Support/R1 Mic/wifi` as
  `~/Library/Application Support/Afterword/Dictation/Handheld/wifi`. The directory stays private to this Mac.
  It contains the paired certificate (`studio.pem`), local private key (`studio-key.pem`), and the 32-byte
  SHA-256 digest of the R1's random token (`r1.sha256`). Only the certificate and token go to the R1, by cable.
  The R1 checks the certificate and host name on every connection. This listener accepts local Wi-Fi over TLS only.
- **Tailscale with TLS.** Use `tools/r1 add-tailscale` to extend the same pairing over USB. The Studio binds
  port 47614 to the Tailscale IPv4 `address` in `wifi/tailscale.json`. Only tailnet peers are accepted.
  Additional clients can have their own `devices` entries in that file (name and tokenSHA256). No public relay
  is needed. Removing that file stops the Tailscale TLS listener. Ordinary Dictate still uses the Studio's cursor.
- **Legacy tailnet pairing** uses `tools/pair.py` and a separate `Dictation/Handheld/devices.json` allowlist.
  Port 47611 accepts tailnet addresses and this Mac. Its tokens do not authorize PM access or TLS commands.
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
