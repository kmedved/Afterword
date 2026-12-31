# Handheld microphone (personal builds)

A paired Rabbit R1 records through its own microphone. In R1 Mic 1.24, tap a tab to open it. The wheel on Mic selects the receiving device. Tap Dictate, Notes or Copy to choose a Mac mode.

- **Dictate** starts and stops a draft with two short clicks. Hold the side button and release to submit in T3 Tabs.
- **Notes** saves the recording in the library. Click to start and click again to save, or hold and release.
- **Copy** puts the words on the selected Mac’s clipboard so they can be pasted on a nearby Apple device.
- **T3 PMs** opens a project picker on paired Wi-Fi. Hold to speak, release to review, then click once to confirm.

The R1 app, its button module, the pairing tool and the wire protocol are in the owner's `rabbit-r1-mic` project
(`docs/PROTOCOL.md` there). Everything here compiles only into personal builds (`AFTERWORD_OWNER_BUILD`).

## Choosing a receiver

On the Studio, the companion tool pairs additional Macs running personal Afterword with Enable Dictation turned on. Each Mac uses its own key and a token digest in its Tailscale receiver configuration. The R1 checks the pinned TLS identity over the tailnet. The Studio remains the destination for the other tabs.

For direct iPhone dictation, use the companion tool to provision the phone through its paired development Mac. The personal keyboard reads its own TLS identity, handheld address and token digest from the App Group. No key is bundled with the app. With Full Access on, the keyboard listens only while visible, only on its tailnet address and only for the paired handheld.

Open the Afterword keyboard in a text field and turn the wheel on **Mic** to **iPhone**. In a focused T3 Tabs chat, hold the gray button, speak and release to send. Tap, speak and tap again to leave a draft. Other apps receive text only. Keep the keyboard visible through delivery. Late or moved dictations are held for **Paste**.

Only an authenticated live hold asks T3 to reserve its composer. Afterword verifies the complete audio and uses its regular transcription, recovery and training path. After a physical release in the original unchanged field, the keyboard inserts the words. Only an armed T3 composer can receive a release request for the exact text inserted. T3 checks the draft and sends once. The R1 shows **Sent to T3** only after a matching confirmation. If it says **Check T3**, check the thread before trying again. The phone never simulates Return.

### Add a picture to T3 on the Studio

On **Mic**, choose **Studio**, tap **Photo** and press the gray button to take a picture. Review the shot on the handheld. Only **Attach to T3** transfers it. Keep the desired chat in front. Once attached, hold and speak to send the question with the photo, or use the normal draft controls.

The paired TLS receiver reserves the foreground composer before accepting the JPEG. It checks the length and digest, passes the picture through a temporary file in the private speech directory, and removes it when the request finishes. The normal T3 attachment rules apply. The photo has no dictation entry, automatic retry or Send action. Check the draft if confirmation is lost.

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
Paste Last as the hotkey.

**Copy** sends the dictation to the Studio's general pasteboard only. It replaces the previous clipboard as
a normal Copy would. Paste on a nearby iPhone using the same Apple Account with Handoff, Bluetooth and Wi-Fi on.
The acknowledgment confirms the Mac write. The iPhone does not report whether you pasted.
An offline recording can go to history but never overwrites a later clipboard.

R1 Mic 1.10 remembers the last home address that passed the Studio's TLS checks. A miss while a VPN is active can try the Studio's paired Tailscale address before a fresh local lookup. Both TLS routes verify the same local hostname and paired certificate before transmitting the token. Only a verified home lookup changes the saved home address. Recordings whose first connection takes over 1.5 seconds go to history.

**Mic → Dictate** is the default. In other Mac apps, focus an editable field, hold the gray button while
speaking and release to type. The paired R1 uses Afterword’s normal dictation insertion. It never presses
Return or offers a second click to submit. A successful hold returns `inserted` with `cursorOnly: true`.
A tap, speech and another tap also types a draft, including in T3.

In T3 Tabs, a hold of 300 ms or longer requests one submission on the initial live connection.
A different app cannot receive a failed T3 send. You may paste first. Put the caret where you want to dictate and leave
the selection collapsed. The same named composer, window, thread route, text and caret must remain in place through release.
A paired live R1 uses the existing private connection to T3 Tabs 466 or later. The foreground desktop checks
its chat editor at the press. Only a hold can restore the cursor in a single visible editor, and only when no
dialog, conflicting input or selection is active. The editor keeps the original chat, document and caret.
Afterword receives short snippets around that caret for spacing. It transcribes as usual, including the
non-activating live preview even if the library is hidden. On delivery, T3 compares the reservation, inserts the
plain text once and, for a hold, activates the ordinary submit control. It never activates Stop or Resume.
A lost acknowledgement means check T3. All R1 typing and sending in T3 require this direct
connection. If T3 cannot confirm the editor, Afterword keeps the words in dictation history when
enabled. It never tries to paste or press a key in T3. **Copy** is still a separate, explicit action.

The desktop-wide Secure Input signal can be stale. The signed foreground chat takes an app message and
doesn't use system typing. Password fields and all system insertion paths retain their protection.
Without a confirmed chat, a paired R1 advertising `earlyBlock` gets a `blocked` reply when Secure Input is
already active on an unlocked Mac, before any audio leaves the handheld. Recording timing reported by the R1 never relaxes the delivery checks.

With Training Capture enabled, eligible R1 insertions follow the [Mac push-to-talk capture policy](TRAINING_CAPTURE.md).
The training record identifies the microphone with `micReason: "rabbit-r1"`. The record includes only the dictated addition
as inserted text. The original composer draft is used in memory to check the send. Notes go to the library.

### Changing a draft to a send

R1 Mic 1.11 accepts either a double-click to finish a tap recording, or a fresh double-click within eight seconds
of **Typed in T3**. Start the second click within 500 ms of releasing the first. The first stop click types
immediately. A new press starts capture at once, but a subsequent double-click discards the tentative audio
on the R1. Only an explicitly confirmed, unsent draft qualifies. The Mac allows one additional second for transit.
The separate `sendDraft` command names that recording and carries no text. The offer is consumed once, never
replayed, and requires the original unlocked session, device, chat, draft and caret. A hold that inserted text
without clicking Send can also offer the button. An unconfirmed submission never does.

For cable-free diagnosis, the Studio's `afterword.log` records `R1 Wi-Fi` and `R1 Tailscale` events with app build number, command, short recording identifier and PM state. A PM review can finish with a confirmation, Back, loss of focus or timeout. The log includes no PM transcript or pairing credential.

### Background R1 diagnostics

The Studio can flag repeated failures for one designated T3 lead. This is off until the owner places
`report-to.json` in `Dictation/Handheld` under Afterword’s Application Support folder.
It contains the lead’s `environmentId`, `projectId` and `threadId`. Only T3 Tabs reads the destination.
Remove that file to stop forwarding. No other Mac needs it.

Afterword records an incident for a failed paired R1 request, including a hold that left a draft.
The record contains a time, operation, fixed reason, elapsed milliseconds, build and random identifiers.
It contains no dictation, audio, clipboard contents, app or project names, or raw error strings.
R1 Mic 1.12 also sends a separate `incident` for device faults, including connection failures when
the network returns. It receives `saved` once that fault is on the Studio. This never replays a send.

Afterword keeps individual failures in the Studio log without posting each one in the conversation.
Three distinct failed attempts in five minutes produce one grouped alert. Duplicate recording IDs,
old device reports, readiness checks, status lookups and closing a PM review do not count toward it.
Device-only PM connection errors stay local because the R1 uses the same code for list lookups and sends.
Further failures stay in the same group until five quiet minutes have elapsed.

`r1-failures.json` retains the last 128 incidents and any pending grouped alerts. An incident with
`notice` set to `alert` and `delivered` set to false is waiting for T3. Older entries without a
`notice` never generate new posts. Afterword uses the same command ID across reconnects. The
alert gives the time of the cluster, and the lead can inspect the local log without replaying speech.

### Two microphones in T3 Tabs

A live hold can start while another T3 chat is using Mac voice input. The signed T3 client must first reserve the foreground editor and return `separateSpeech: true`. Each recording has its own audio sink and recognition session. The shared model still decodes one request at a time. The Mac voice session keeps its lock. Older T3 clients and other cursor destinations keep their existing busy behavior.

If the same chat is recording on the Mac, T3 leaves the handheld text in the draft and withholds Send. A hold with an existing text selection appends at the end of the draft without replacing the selection. A change to the draft, selection or chat during a hold still prevents delivery. A recovered recording can never trigger Send.

## T3 project managers

The Studio must be unlocked. R1 Mic sends PM audio as `pm`, which bypasses the cursor and clipboard. Both paired TLS listeners share a two-minute draft in memory and return a transcript to the R1. Late or recovered audio can reach history only. A separate `pmSend` must match the device, destination and recording ID. Afterword sends its own transcription. It never accepts message text from the handheld.

T3 Tabs connects to `shared-speech/r1-pm.sock` using the existing app identity checks. The separate connection carries project lists, confirmations and status checks. T3 resolves the current Hub PM and queues the confirmed words. An interrupted acknowledgment can be checked with **Last request**. Afterword saves only the latest request ID, device digest, destination key and state in `Dictation/Handheld/last-pm.json`. The regular microphone works independently of this connection.

T3 reads the runs from the destination Mac for each queue check and status lookup. Afterword rechecks stopped turns because they can resume. If a lookup fails, the R1 labels saved progress as **Last known status**. An uncertain send is never retried. Check the PM conversation before sending a new instruction.

For an eligible recording, Training Capture receives the dictated words after T3 acknowledges delivery. The training record uses `rabbit-r1` and delivery `t3-pm`. T3 adds its own project context separately.

### Personal Grok Bot on the Studio

Tap **Grok** on R1 Mic 1.15 and turn the wheel to choose a Bot. In R1 Mic 1.19 and later, hold the gray button to ask and release to send to that Bot. Earlier builds ask you to confirm by touch. **Say hello** offers a fixed greeting to check the connection without recording. **Last reply** is separate for each Bot on each Studio. On an answer, scroll with the wheel, tap **Listen**, hold for a follow-up or tap **Bots** to choose again. Eligible Training Capture uses `rabbit-r1` and delivery `grok-bot`. The greeting creates no voice sample.

The owner build uses the signed desktop Grok Bot app on the unlocked Studio. Leave the sidebar visible. The paired R1 requests `grok:list` over TLS. The Studio lists unique sidebar names, keeping `grok:main` for older handhelds. Wheel movements stay on the R1. Only sending a question or tapping **Last reply** can switch Mac chats. Finish any Mac draft before switching.

The Studio checks the sidebar entry, chat heading, personal Bot settings and empty prompt. It writes through the prompt’s own value, verifies the exact draft and presses the labeled Send control once. A visible R1 reference links the question to the chosen Bot’s reply. Refresh never sends or switches chats. A missing reference stays unconfirmed. Changes to desktop controls or Bot names may require reopening the picker. No clipboard, Return key, T3 socket or webhook is involved.

### Primary Dot and Skydive on the Studio

The personal Mac build uses the signed OpenAI desktop helpers on an unlocked Mac. The paired R1 can request these two destinations directly. Neither uses T3 or the clipboard. Dot uses its own Send button.

**Dot.** Enable the primary Dot’s menu bar panel in ChatGPT. Tap **Dot**, hold the gray button and release to send a question or follow-up. R1 Mic 1.19 sends spoken questions immediately. Earlier builds ask for a tap. The Studio checks the panel identity, empty editor and exact question before pressing its Send button. A short reference links a question and reply in the same transcript group. Once the answer arrives, Afterword dismisses the empty panel it opened so the Mac gets keyboard focus back. It leaves an existing panel or draft alone. The R1 can read the answer aloud or reopen it with **Last reply**. A confirmed **Say hello** checks the connection without recording. Eligible voice samples use delivery `chatgpt-dot`.

**Skydive.** Set up Skydive in typing mode once on the Studio. On R1 Mic 1.22 or later, selecting **Skydive** asks the unlocked Studio to open the signed typing panel if needed. Afterword checks the saved input mode first and never toggles the microphone. Refresh and automatic status checks leave the panel alone. Wait for **Ready to act** before each instruction. Hold the gray button and release to start a task without a review tap. Afterword checks the idle session and empty Instructions box, writes the transcription, then checks the same field and the full text again. On versions without a submit button or a Confirm action, the Skydive tab alone can bring the typing panel forward and send one Return directly to the signed Skydive process with its editor focused. If you are typing on the Mac, check for an unsent draft. If the hold brought Skydive forward, Afterword requests the previous app back unless focus has moved elsewhere. A start receipt requires the box to clear and the session to become active. Afterword never resubmits on a missing receipt. Check the Studio before repeating any uncertain request.

**Refresh** reads status. **Stop Skydive** requests the Mac’s Stop command for the active session. The **Mic** tab leaves the session running. An active session after submission permits eligible Training Capture under `skydive`. The home screen keeps its usual T3 hold.

### Reading replies, Pocket Hub and speech

With R1 Mic 1.13 and the Pocket Hub build of T3 Tabs, **Latest reply** requests the selected PM’s completed reply. **Last request** follows the original message ID through a handoff into a running turn or a resumed turn. An ordinary PM follow-up still requires a fresh review and Send. Neither a read nor a playback command touches the current editor.

**Pocket Hub** shows open PM and Chief of Staff decisions. Afterword keeps the last page available in memory for up to 15 minutes. A tap on a suggested answer selects its index on that page. A spoken answer uses the live PM transcription path. The owner must review and tap **Save answer** in either case. T3 checks the identity of the original question and rereads the board and its pending answers before recording a receipt. The receipt does not replace the last PM conversation.

**Listen** names a card on that page. The Studio generates short WAV segments locally with the macOS system voice, passes the words on standard input and deletes the temporary output after reading it. Only the R1 plays sound. Speech does not feed the microphone, editor, dictation history or training.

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
- **Offline audio stays out of the current app.** Dictations explicitly sent from the outbox or opened more than
  1.5 s after the press go to history. For a paired live T3 hold only, a physical release up to 250 ms before
  the first ready reply can still count if it reaches the Mac within one second and the original editor, chat,
  draft and caret still match. Forced stops, retries and other modes cannot use that allowance.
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
