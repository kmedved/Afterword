# Recording calls on a Mac

Afterword notices a call in Zoom, Microsoft Teams, a browser (Google Meet), FaceTime, Slack or Webex, or an iPhone call
taken on the Mac, and records both sides. Why it works this way is in [DECISIONS.md](DECISIONS.md), section 39. An
iPhone app can't record another app's call: take it on the Mac, or use iOS call recording and share the audio to
Afterword.

| Part | Where |
| --- | --- |
| The audio: tap and microphone as one device | `App/Mac/Calls/MacCallCapture.swift` |
| Which apps use the microphone | `App/Mac/Calls/MacCallMonitor.swift`, `CallDetector`, `CallSource` |
| Offers, Auto, stopping | `App/Mac/Calls/MacCallRecorder.swift`, `MacCallViews.swift` |
| The file, crash recovery, health checks | `AudioCaptureService` (`callTapADTS`) |
| Who spoke | `TranscriptionCoordinator.runPipeline`, `CallChannels`, `CallTranscript` |

## The recording

- **One stereo ADTS `.aac`** at 24 kHz and 96 kbps, about 43 MB an hour: left is Me, right is Others. It is written by the
  same writer, recovered by the same launch check and synced the same way as any other recording.
- **Others** is everything the Mac plays except Afterword and `com.kmedved.darko-display.viewer`. The call app still
  sounds as before.
- **Me** is the microphone the call app uses, else the default input. An app that cancels echo uses an aggregate device
  around the real microphone; then it is the microphone inside.
- **When the microphone changes**, goes away or changes its sample rate, the device is built again and the recording goes
  on in the same file. The gap is filled with silence, so times stay right. With no microphone left the others are still
  recorded. After five failed tries, a second apart, what there is so far is saved as interrupted, and Follow-up records a call
  again.
- **System Audio Recording** is the only permission it adds. Without it macOS gives silence instead of an error, so after
  15 seconds of the call app playing and nothing heard, the menu bar and the library window say so.

## Noticing a call

- A call **begins** once an app on the list has used the microphone for 5 seconds, and **ends** after 30 seconds in which
  it neither used it nor played anything. In a browser only the microphone counts: another tab may be playing.
- Settings › Calls has Auto, Ask or Off for each app. Ask shows a pill for 20 seconds, and the menu bar goes on offering
  for as long as the call lasts. Auto starts by itself; Discard moves the recording to Trash.
- **Record a Call** in the menu bar works without a noticed call. It runs until it is stopped by hand.
- Found on macOS 27.3 (Phase 0, branch `feat/mac-meeting-capture`): the list of processes with audio open tells its
  listeners about changes within about 20 ms, but the listeners for a process starting or stopping the microphone never
  fire. So that is read once a second while an app on the list has audio open. CoreSpeech opens the microphone whenever
  anything plays, and `replayd` during a screen capture, so only apps on the list count.
- FaceTime and iPhone calls can't be told apart: `avconferenced` does the audio for both.

## The transcript

- The recording's manifest says `audioLayout: stereo-me-others-v1`, and `callApp` names the app. Any Mac or iPhone then
  transcribes each channel on its own, both in one attempt with the engine that was asked for, and labels the segments
  `Me` and `Others`. With speaker identification on, or later with Identify Speakers, only the others are told apart.
  Names, fix-ups, summaries, titles and exports see ordinary speakers.
- A side with nothing in it isn't given to the engine, which could make up words.
- **Live transcription while recording** hears both sides mixed. It is saved right away as a preview without speakers
  (`Transcript.isLivePreview`, and `audioLayout` is nil), and the hub still transcribes the channels and replaces it.

## Checks

```bash
scripts/verify-mac-aac-crash.sh <Debug Afterword-Mac binary> --call   # SIGKILL, half a frame, both sides apart
cd Packages/AfterwordCore && swift test --filter CallRecordingTests
```

### To check in a live call

Nothing without a person on the other end shows these. A silent or wrong side can be seen in the two level meters while
recording.

| Check | State |
| --- | --- |
| The first call: macOS asks for System Audio Recording, and the others are heard after Allow without starting over | Open |
| Zoom, Teams, Meet in Chrome, FaceTime and an iPhone call: each is noticed, both sides are recorded, and it stops by itself | Open |
| Muting for a minute doesn't end the call in any of them | Open |
| Changing between AirPods and the built-in microphone in the middle: Me goes on after a short gap | Open |
| On speakers: the others' words don't come back as Me | Open |
| On the Mac Studio with no microphone connected: the others are still recorded | Open |
