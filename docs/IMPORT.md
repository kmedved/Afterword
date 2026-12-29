# Imported recordings

Two kinds of recording come from outside Afterword:

- **Single files**, brought in one at a time. This is how anything is imported today.
- **The bulk import of December 2026**: 126 recordings from Just Press Record, Voice Memos and MacWhisper. It is
  finished, and the tool that did it, `afterword-import`, is gone. The recordings, and what the app needs to handle
  them, stay.

## Importing a file

`AudioImportService` takes an audio or video file from Import on the Mac or iPhone, the iPhone's Share Sheet, or a note
from the [handheld microphone](HANDHELD_MICROPHONE.md).

- `.aac`, `.m4a` and `.caf` are kept byte for byte, once they have decoded to the end. Anything else becomes 24 kHz mono
  ADTS `.aac`.
- The recording is dated by the creation time inside an MP4 or QuickTime file (`MediaInspector`), then by what the
  caller knows, then by today.
- Its origin is **Other files**, with no import batch, so it is transcribed and uploaded like any new recording.

A second copy of the app, open beside the one that owns the library, touches `Imports/library-changed` when it records
or imports (`ImportLibraryChangeSignal`). The owner watches that file and reconciles and syncs at once; a relaunch does
the same.

## What the bulk import left

Its recordings use **manifest v3**. Every field is optional, and older builds ignore the ones they don't know:

| Field | What it holds |
| --- | --- |
| `createdAt` | The best original recording time |
| `origin` | App, app it came through (`via`), source ID, original filename and SHA-256, `importBatchID`, import time, capture device, and the grow-only `alsoIn` and `alternateTitles` |
| `recordedAt` | How the time was found (`mvhd`, `jprFolder`, `voiceMemos`, `macWhisperSession`, `fileDate`), its confidence, and the other candidates |
| `tags`, `testing` | Last writer wins |
| `captureGroupID` | Links two devices' recordings of the same event; the library shows one row, "Paired" |

A recording with an `importBatchID` (`isBulkImport`) is treated differently in three ways:

- **Transcription.** It never enters the automatic queue. An opt-in backfill on the hub takes these newest first, always
  after new recordings: `defaults write com.kmedved.afterword.mac afterword.mac.importBackfillEnabled -bool YES`. Pause
  it with `afterword.mac.importBackfillPaused` or `touch <library>/Imports/backfill.pause`.
- **Upload.** CloudKit gets nothing of a batch, its transcripts included, until the batch is in
  `Imports/upload-approvals.json` on the hub (`ImportUploadPolicy`). Without that file nothing is approved, so keep it.
  Approved audio is paced at one file a minute and 1.5 GB an hour, and a held upload resumes by itself. Pacing is kept in
  memory, so a relaunch may let one go early. Edits to a recording already in iCloud, and deletions, always go out.
- **Audio containers.** AIFF, MP3 and WAV originals are allowed as they are (`archivalImportExtensions`).

Imported transcripts have engine IDs of their own (`imported.jpr.*`, `imported.macwhisper.*`) and are marked `silver`,
so they never stand in for one of Afterword's engines (Invariant 5).

Deleting works as for any recording: Trash, then a permanent tombstone that nothing overwrites (Invariant 4).

## Organization

Mac sidebar: **LIBRARY** (All Recordings, Use for testing), **SOURCES** (Afterword, Voice Memos, Just Press Record,
Other files, from each recording's origin), **TAGS** and Trash. The list is grouped by month of recording date, newest
first, with an origin line ("Voice Memos, via MacWhisper · Apple Watch", "Just Press Record · also in MacWhisper").
Select several for **Tag…** (⇧⌘T) and **Use for testing**. Search understands `source:jpr`, `source:macwhisper`,
`tag:meetings`, `tag:"team sync"`, `#meetings`, `is:testing` and `device:watch` alongside free text.

iPhone: month headers, and one filter sheet with Source and Tag chips and Use for testing. The iPhone fetches the
`Library` zone only, so organizing never downloads audio there (Invariant 3).

CLI: `afterword list|search --source X --tag Y --testing`; JSON includes `origin`, `tags` and `testing`.

## How the bulk import ended

- **2026-12-15:** 126 recordings (111.4 h, 3.54 GB) and 108 transcripts committed to the hub's library: 43 recordings
  from Just Press Record, 77 Voice Memos by way of MacWhisper and 6 MacWhisper files. All 126 uploads were confirmed in
  iCloud.
- **DEC-130:** a last `afterword-import verify` on the hub passed: all 126 audio files matched their SHA-256 and all 108
  transcripts were there. The staging folder (`ImportStaging`, 17.74 GB) was then deleted.
- **DEC-131:** the importer, its scripts and its tests were removed (CBT-173). They are in git history at `0e3850c`. Its
  ledger, `Imports/ledger.jsonl`, is no longer read. It is the only record of which source item became which recording,
  so a new bulk import would need it to keep deleted recordings from coming back.
