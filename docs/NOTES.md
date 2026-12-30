# Notes

Notes sit beside the recordings: on the iPhone in a tab of their own, on the Mac in the same sidebar. They are plain
Markdown files, sync through the owner's iCloud, and coding agents read and write them with `afterword notes`. Why it is
built this way: [DECISIONS.md §46 and §48](DECISIONS.md).

## What it does

- **Topics**, nested as deep as wanted, each with an icon and a color. A note can be in several, or in none (Quick
  Notes). A topic can name the fields its notes usually have (a rating, a date, a price) and what is listed under them,
  such as dishes under a restaurant. Those are sub-notes: notes of their own, one level down.
- **Text** is Markdown, styled while it is typed. Checklists tick, `[[Title]]` opens that note or makes it, `#` files the
  note under a topic, `/` lists what can be added.
- **Attachments** of any kind. Photos and documents open in Quick Look. Audio plays through `AudioPlaybackService`, and
  neither it nor video plays while a recording or a dictation is being made.
- **Search** finds notes and recordings together, on either side. `#work`, `rating>=4` and the like narrow it down.
- **Save to Note**, on a recording and on each summary: a new note, or the end of one already there. A new note keeps a
  link to its recording. Saving a recording copies its audio onto the note, so the note is whole without it.
- **Sharing** from another iPhone app makes a note of text, links and files. Audio and video become a recording, or a note
  if that is chosen. It is there the next time Afterword is opened.
- **Versions**, in a note's menu, lists what it said before, and puts any of it back.
- **Recently Deleted** keeps a note for 30 days.
- **Move to Private** puts a note behind Face ID ([PRIVATE.md](PRIVATE.md)).

## Files

```
Notes/<uuid>/note.md            the text; its first line is the title
Notes/<uuid>/history.json       what it said before (`NoteHistory`)
Notes/<uuid>/manifest.json      topics, fields, dates, attachments (`NoteManifest`)
Notes/<uuid>/attachments/       <attachment uuid>.<ext>
NoteTopics/<uuid>.json
```

`NoteRepository` is the only code that writes them, under a lock per note, so the app, a second copy of it and the CLI
can work at once. An editor that saves over a newer text gets a three-way result: if both changed, the older words are
kept as a second note marked "(conflicting copy)". A deletion for good leaves the manifest with `deletedAt` and nothing
else.

## Versions

A text is kept when another replaces it, if it had stood for two minutes, if nothing was kept for ten, or if half of it goes
at once. An hour of typing adds a few versions, not thousands. A note keeps up to 50 of them and 1 MB of text. Beyond that
the ones closest together go first, so the oldest stays. Restoring one keeps the text it replaces as a version too. Topics,
fields and attachments aren't part of it, and neither is what `afterword notes` shows. Two devices' histories are joined.

## Sync

`NotesCloudSync.swift`, in the existing `CKSyncEngine` and the open library's two zones:

| Record | Zone | Holds |
| --- | --- | --- |
| `Note` (`note-<uuid>`) | `Library` | the manifest, and the text and its versions as files |
| `NoteTopic` (`topic-<uuid>`) | `Library` | the topic |
| `NoteAttachment` (`natt-<uuid>`) | `Audio` | one attached file, never changed |

- An iPhone fetches `Library` only, so attachments arrive when one is opened (invariant 3).
- What has to be sent isn't recorded anywhere. It is what differs from the copy iCloud last had, which the change-tag
  cache keeps. That copy is also the common ancestor when two devices changed a note.
- A tombstone wins over everything, and goes up before the files it removes (invariant 4). An attachment taken off a note
  stays off.
- The hub deletes what has been in Recently Deleted for 30 days, right after a fetch and only once iCloud has accepted it,
  so a note restored elsewhere meanwhile is kept.
- A device that ran a build without notes has read past these records. The first build with them goes back for them once.

Production needs the new record types deployed first ([RELEASE_PIPELINE.md](RELEASE_PIPELINE.md)).

## `afterword notes`

```bash
afterword notes list [--topic Work] [--since 7d] [--limit N] [--json]
afterword notes search "rating>=4 noodles" [--json]
afterword notes show <id prefix | title | latest> [--json]
afterword notes create "Title" "Body" [--topic Work]      # or - to read the body from standard input
afterword notes append <id prefix | title | latest> "More" # or -
```

A running app shows the change at once and syncs it. `--root` points it at another library.

## Dictating on the Mac

Afterword's own windows stay off-limits to push-to-talk, except the title and the text of the note being edited
(`MacNoteTextView.focused`). The note that has the caret when the key is released gets the text, if it still has it when
the text is ready. It is put in directly, as one edit to undo, without the clipboard or a key press. Anywhere else in
Afterword, the dictation is kept for Paste Last as before.
