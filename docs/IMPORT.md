# Importing recording history (Just Press Record, MacWhisper, Voice Memos)

Goal: **one canonical, verified copy of every recording**, organized in the Afterword library, so the
Just Press Record iCloud ZIP and MacWhisper can be retired — but only after the
[post-import verification checklist](#post-import-verification--cleanup-checklist) passes on a live import.

Design: DEC-33 option 1, *hub-staged import into one Library* (CBT-27 → CBT-30). The hub Mac stages, plans,
and commits; everything else syncs through the existing two-zone CloudKit library.

## Sources

| Source | What is read | Becomes |
| --- | --- | --- |
| **Just Press Record** archive (`Just Press Record.zip` or the same folders unpacked) | `YYYY-MM-DD/HH-MM-SS.m4a` only (`__MACOSX/` forks, `.index` and anything else are not imported). Audio files under any other name (a renamed recording or day folder, an iCloud conflict copy) are counted, never named: the plan summary prints how many, and `verify` fails while there are any. Each file's `mvhd` creation time (UTC, stamped when JPR finalizes the file — the *end* of the recording, so the start is `mvhd − duration`), the folder's wall-clock start (which reveals the device's UTC offset), and the `JPR2` user-data box: `srcwatch` (Apple Watch vs iPhone) and, when present, `txscriptv2` (Apple Speech words). | origin `justPressRecord`, capture device from `srcwatch`, transcript `imported.jpr.apple-speech` (silver). The original bytes are kept. |
| **MacWhisper** (another Mac, default `ssh air`) | A read-only snapshot: `sqlite3 'file:…/main.sqlite?mode=ro' .backup` into `/tmp` on that Mac, pulled to the hub, then that temp copy is deleted; all referenced audio (session audio *and* MacWhisper's own copy of each Voice Memo) is pulled with `rsync` (read-only on the sender). Sessions, Voice Memos, transcript lines with speakers. | Voice Memo sessions → origin `voiceMemos` *via* `macWhisper`; imported files → origin `macWhisper` (m4a/aiff bytes kept). Downloaded **podcast episodes (MP3 with show/episode ID3 tags) are skipped** unless `--include-podcasts`. Transcripts become `imported.macwhisper.parakeet-v3` / `imported.macwhisper.whisper-large-v3` (silver) with speakers ("Speaker N", named speakers become speaker names). MacWhisper's own copy of a Voice Memo is skipped only when a live session holds byte-identical audio (SHA-256); a memo whose session was deleted, lost its media, or holds different bytes is imported from its own copy. |
| **Apple Voice Memos** | The library folder (`~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings`, database copied to staging first) or a folder of exported `.m4a`. macOS privacy protection blocks the shell: the importer reports **"Voice Memos: needs Full Disk Access or an export folder"** and moves on (10 s timeout, never hangs). | origin `voiceMemos`. |
| **This Afterword library** (read-only) | Live recordings with local audio. | Never re-imported; it wins every duplicate cluster it is in and receives donated titles/transcripts. |

Nothing is ever written, moved, renamed, or deleted in any source.

## Running an import

All commands print **counts only**. The private plan (`ImportStaging/<batch>/plan.json`, mode `0600`, outside
`Recordings/`, excluded from backup) holds titles for a future review UI and is never printed.

```bash
# 1. Snapshot MacWhisper from the Air (read-only there).
scripts/import-macwhisper-snapshot.sh            # prints SNAPSHOT=…/ImportStaging/sources/macwhisper-air-<stamp>

# 2. Dry run against a TEMPORARY copy of the live library (live library only read; nothing committed or uploaded).
scripts/import-dry-run.sh \
  --jpr "$HOME/Library/Mobile Documents/com~apple~CloudDocs/Just Press Record Archive/Just Press Record.zip" \
  --macwhisper "$SNAPSHOT" --voice-memos default

# 3. Review possible duplicates (fingerprint matches are never merged automatically).
afterword-import summary --plan ImportStaging/<batch>/plan.json
afterword-import decide  --plan ImportStaging/<batch>/plan.json review-3 merge      # or keep-both, or `all keep-both`

# 4. Commit. Rehearse into a scratch library first; the live library needs --allow-live-library.
afterword-import commit --plan ImportStaging/<batch>/plan.json --library-root /tmp/scratch-library
afterword-import commit --plan ImportStaging/<batch>/plan.json \
  --library-root "$HOME/Library/Application Support/Afterword" --allow-live-library   # live import (done 2026-12-15)

# 5. Verify (re-hashes every imported file; exit 1 on any failure).
afterword-import verify --plan ImportStaging/<batch>/plan.json --library-root "$HOME/Library/Application Support/Afterword"

# 6. Only after the checklist below passes on the hub: let the batch go to iCloud (paced).
afterword-import approve-upload --library-root "$HOME/Library/Application Support/Afterword" <batch>
```

`afterword-import` is the SwiftPM product in `Packages/AfterwordCore` (`swift build -c release --product
afterword-import`); `scripts/import-dry-run.sh` builds it. The Mac app needs no import mode: committed
recordings appear in the library on next refresh.

An interrupted commit is resumed by running the same `commit` again (or re-planning): every step is idempotent.

## What a commit does

For each planned recording: **reserve** its identity in the ledger → **stage** a private copy → **verify** the copy is
byte-identical (SHA-256) to the analyzed original, which was **fully decoded** during planning (a damaged file fails
analysis and is listed as unreadable) → **commit** with `saveNewImportedRecording`, which refuses any ID already in the
library (live, trashed or tombstoned) → attach transcripts → append ledger entries.

Imported recordings use **manifest v3**: `createdAt` = best original recording time; `origin` {app, via, source ID,
original filename, original SHA-256, import batch, imported at, capture device, grow-only `alsoIn` and attributed
`alternateTitles`}; `recordedAt` evidence (source `mvhd` / `jprFolder` / `voiceMemos` / `macWhisperSession` /
`fileDate`, inferred UTC offset, confidence, alternatives kept); `tags` (LWW); `testing` (LWW, imports start unmarked);
`captureGroupID` for paired captures. Every field is optional; older builds decode v3 manifests (unknown keys
ignored) and `SourceDevice` is unchanged. AIFF/MP3 originals are kept byte-for-byte (`archivalImportExtensions`),
which builds older than v3 refuse — update every device before approving uploads.

## Dedupe rules

1. **Ledger.** The permanent, append-only ledger (`Imports/ledger.jsonl`, `flock` + `fsync`) maps each source item
   (`jpr:YYYY-MM-DD/HH-MM-SS`, `macwhisper:session:<id>`, `voicememos:<id>`) and its audio hashes to a recording.
   Already imported and live → *alreadyImported*. Trashed, purged or missing → *suppressed* forever. Any new item whose
   bytes, coded payload or decoded audio match a deleted import → *suppressed*. (Recording tombstones blank
   `audioSHA256`, so the library alone can't stop a resurrection — the ledger can.)
2. **Identical bytes** (SHA-256) → merged automatically.
3. **Same audio payload** (MP4 `mdat` hash) or **same decoded audio** (16-bit PCM hash) → merged automatically, but
   only when the decoded durations (and, for MP4, the playable `mvhd` durations, which honor edit lists) agree
   within 100 ms — otherwise it's a trim and goes to steps 4–5 — and never for near-silent audio, where different
   captures decode identically.
4. **Acoustic fingerprint** (32-bit energy-band bits every 50 ms) for candidates with |Δduration| ≤ max(3 s, 2 %) and
   |Δdate| ≤ 26 h → **Possible duplicates** review (Merge / Keep both). **Never merged automatically.**
5. **Trims, joins, partial overlaps** (same audio covering only part of either) → both kept, overlap recorded.
6. **Simultaneous captures** (originals from two different devices, overlapping in time, hearing the same event) →
   both kept and linked by `captureGroupID`; the library shows one row with a "Paired" affordance.
7. **Silence / near-silence** never takes part in steps 3–6.

**Precedence** (closest to the microphone wins): Afterword capture > Just Press Record / Voice Memos original >
MacWhisper copy > re-encoded file. An existing library recording only wins when its audio file is on the hub and
hashes to its manifest; otherwise a byte-identical incoming copy restores that file first, and failing that the
incoming copy is imported as its own recording. A reviewed **Merge** into an existing recording is carried out (or
the commit stops with the reason) — never silently kept as two. The winner supplies audio and date; the others donate a missing title, transcripts
and speakers; conflicting titles stay as attributed alternatives and every transcript is kept under its own
`imported.*` engine ID (a second one from the same engine gets `-2`).

## Commit-time checks

Commit never trusts the plan's proposed IDs: before each recording it re-reads the ledger and refuses (suppresses)
anything whose source item or audio hashes belong to an import that was since trashed or deleted — so a stale plan,
or one made by a dry run, can't bring a deleted recording back. `scripts/import-dry-run.sh` plans against a copy of
the real ledger for the same reason. An interrupted batch resumes: a reserved identity whose recording was already
saved is completed (transcripts, sources, ledger) instead of being treated as done or as deleted. Any failure makes
`commit` exit non-zero with a summary. After `commit` and `approve-upload`, the CLI touches
`Imports/library-changed`; a running Mac app watches it and reconciles and syncs at once (a relaunch does the same).

Donor titles and sources (`alsoIn`, alternate titles) merged into an **existing** (native) recording sync with that
recording's metadata right away, before any upload approval: they are text in the owner's private iCloud, and the
approval gate is about imported recordings and audio.

## Safety rules (release gates)

- **Nothing lost, doubled or resurrected** — every source item ends up as exactly one recording or an explained skip,
  across interrupted and repeated runs, including trashed and purged replays (`ImportPipelineTests`, gate 1).
- **No destructive false merges** — re-wrapped files merge; trims, re-encodes, silence and simultaneous captures do
  not (gate 2).
- **No unapproved side effects** — imports never enter automatic transcription (an opt-in hub **backfill** lane
  transcribes them newest-first, always after new recordings: `defaults write com.kmedved.afterword.mac
  afterword.mac.importBackfillEnabled -bool YES` on the hub; pause it with `afterword.mac.importBackfillPaused` or
  `touch <library>/Imports/backfill.pause`, e.g. during bench speed runs). CloudKit sends **nothing** for a batch — record, audio, or imported transcripts
  donated to native recordings — until `approve-upload`; approved imported audio is then paced (one file a minute,
  ≤ 1.5 GB an hour) and the quota backoff still pauses cleanly. The iPhone fetches the `Library` zone only, so
  imports and organization never download audio there (gate 3).
- Imported transcripts never satisfy a native engine slot (Invariant 5) and are flagged `silver`.

## Organization

Mac sidebar: **LIBRARY** (All Recordings, ⚗ Use for testing) / **SOURCES** (Afterword, Voice Memos, Just Press
Record, Other files — automatic from origin) / **TAGS** (+) / Trash. The list is grouped by month of recording date
(newest first) with an origin line ("Voice Memos, via MacWhisper · Apple Watch", "Just Press Record · also in
MacWhisper"). Multi-select → **Tag…** (⇧⌘T) and **Use for testing**. Search understands `source:jpr`,
`source:macwhisper`, `tag:meetings`, `tag:"team sync"`, `#meetings`, `is:testing`, `device:watch` alongside free text. iPhone: month
headers and one filter sheet (Source and Tag chips, Use for testing). CLI: `afterword list|search --source X --tag Y
--testing`; JSON includes `origin`, `tags`, `testing`.

Recordings marked **Use for testing** feed the hub-only private gold set: `scripts/asr-bench/vault.py` samples
3-minute excerpts into `BenchVault/`, drafts and blind-labels them, and builds the private bench suite
`private-gold-v1`; unmarking, deleting, or leaving a recording in Trash 30 days deletes everything derived from it
([ASR_BENCH.md, Private gold set](ASR_BENCH.md#private-gold-set-p4)).

MCP (`afterword mcp`): `list_recordings` and `search` take the same `source` / `tag` / `testing` filters through the
shared `LibrarySearch`, and report `origin` (imported recordings only, without filenames or IDs), `tags` and
`testing` ([docs/MCP.md](MCP.md)).

## Privacy

Logs, summaries and reports contain counts, durations, sizes, months, truncated hashes and booleans only — never
titles, filenames, transcript text or speaker names. Tests use generated audio only.

## Post-import verification & cleanup checklist

Do **not** delete the Just Press Record ZIP or retire MacWhisper until every box is checked for a **live** import.
`afterword-import verify` checks the first five mechanically (and prints `PASSED`); the rest need a person. Verify
re-hashes the audio of every target recording (new and existing), compares each attached transcript's engine,
segment count, speaker labels and named speakers with the plan, cross-checks every date source (e.g. a JPR folder
time no whole UTC offset explains fails), and fails when a source item's audio was never captured (`missingAudio`)
or the Just Press Record archive holds audio files the plan never listed. A plan made before those were counted
doesn't say; verify then tells you to plan the same archive again, whose summary has the count. It also names, without
failing, sources the plan couldn't read, and counts imports permanently deleted since and transcripts left out because
their audio couldn't be read.

- [ ] `afterword-import ledger` shows a final state for every planned item; re-planning the same sources yields only
      *alreadyImported*, *suppressed* or *skip* (no *createRecording*).
- [ ] Every source item maps to **exactly one** recording or an explained skip (podcast episode, deleted in source,
      MacWhisper's duplicate Voice Memo copy, unreadable): candidates = created + merged copies + skips + suppressed.
- [ ] Audio matches: each recording's `audioSHA256` equals its winner's `originalSHA256`; merged copies matched by
      bytes, payload hash or decoded-audio hash (plan evidence), or were merged by an explicit review decision.
- [ ] Duration within 1 s of the source's decoded duration; recording date within tolerance of the evidence (JPR
      `mvhd` vs folder time agree up to the inferred UTC offset; Voice Memo `mvhd` vs MacWhisper date ≤ 6 h).
- [ ] Transcripts attached: imported transcripts per source equal the plan's counts; speakers and named speakers
      present for MacWhisper sessions that had them.
- [ ] Possible-duplicate reviews all decided; paired captures show as one paired row; no podcast imported unless
      intended.
- [ ] Present on the hub (`afterword list --source jpr|voicememos|files --json`) **and** in CloudKit after
      `approve-upload` (Audio zone confirmed on the hub; iPhone shows them with "In iCloud").
- [ ] Spot-check playback and a transcript for a handful of recordings from each source and each year.

## First dry run (hub, 2026-12-14; counts only)

Sources: the Just Press Record ZIP (read in place), a read-only MacWhisper snapshot from the Air (232 media files,
7.4 GB), the hub library (6 recordings, read-only copy), Voice Memos (blocked: needs Full Disk Access or an export).
Analysis of 136 files (full decode) took ~70 s; planning is cached by SHA-256 afterwards.

| | |
| --- | --- |
| Items | JPR 43 · MacWhisper Voice Memos 155 (78 sessions + 77 memo rows) · MacWhisper files 77 · library 6 |
| New recordings | **126** (JPR 43, Voice Memos via MacWhisper 77, MacWhisper files 6) — 111.4 h, **3.54 GB** new iCloud Audio-zone upload |
| Merged automatically | 2 byte-identical copies (MacWhisper sessions sharing one Voice Memo); 0 payload/decoded-audio matches |
| Possible duplicates to review | **0** (no JPR ↔ MacWhisper duplicates found) |
| Paired captures | 2 (a JPR iPhone and a JPR Watch recording each captured the same meeting as a Voice Memo) |
| Partial overlaps kept | 2 |
| Skipped | 69 podcast episodes · 76 MacWhisper second copies of Voice Memos · 2 AIFF files with no audio frames (4 KB each) |
| Capture device | Apple Watch 34 · iPhone 9 · unknown 83 (Voice Memos and files) |
| Dates | high confidence 120 · medium 5 · low 1; 2024-09 → 2026-11 |
| Imported transcripts | JPR Apple Speech 24 · MacWhisper 84 (74 with speakers) |

A rehearsal commit of that plan into a **temporary** library created 126 recordings, merged 2 copies, attached 108
transcripts, and `afterword-import verify` passed (126 files re-hashed); re-planning against it proposed nothing new
(128 already imported, 147 skips). The temporary library was deleted; nothing touched the live library or iCloud.

## Live import (hub, 2026-12-15; counts only)

126 recordings and 108 transcripts committed and verified, and all 126 uploads confirmed in iCloud. Retiring the
sources waits on the last checklist item, the owner's spot check, and on the count of Just Press Record audio files
under other names: that plan predates it, so plan the same archive again first.

## Known gaps

- Voice Memos needs Full Disk Access for the shell (or an export folder); the library reader is written to the known
  `CloudRecordings.db` layout and is tested only on synthetic data.
- The review UI (Merge / Keep both per item) is CLI-only for now; the private plan already carries what a UI needs.
- Paired captures that include an already-existing library recording are recorded in the plan but not linked
  (existing manifests are never rewritten by import).
- Pacing state is in memory: a relaunch may allow one imported audio upload early.
