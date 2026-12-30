# Private

Recordings and notes that open only with Face ID, Touch ID or the passcode. On the iPhone, **Private** is the last row of the
recordings and of the notes. On the Mac it is the last row of the sidebar, and unfolds into its recordings and its notes.
One unlock opens both. Why it is built this way: [DECISIONS.md §47 and §48](DECISIONS.md).

## What it does

- **Record** there makes a recording straight into it, on the iPhone and the Mac. It goes on when the section locks. Calls
  are recorded into the library only.
- **Sharing into it** from another iPhone app is a switch on the share sheet, once the section was opened on that iPhone.
- **Move to Private** is in the menu of a recording and of a note, **Move Out of Private** in the same place inside. A
  recording takes along every other capture of the same event, a note its sub-notes, and a recording's notes if wanted.
- **It locks by itself** a minute after Afterword is left, and after five minutes without anything being done in it.
  Playing, transcribing or dictating there counts as doing something while Afterword is in front. A Mac also locks it as
  its screen locks or sleeps. The app switcher shows a lock. A move that is under way finishes behind the lock, and typing
  that couldn't be saved (a full disk) is kept in memory for the next unlock.
- **It stays on the device while it is open:** transcription with an installed model or Apple Speech, summaries, titles
  and questions with Apple Intelligence, dictation with this device's own engine and cleanup.
- **Nothing outside can see it:** the open library's search, `afterword`, Shortcuts, Training Capture, the hub's scripts
  and the speech bench read `Recordings/` and `Notes/`, never `Private/`. The owner's voiceprint is never learned from it
  either ([DECISIONS.md §49](DECISIONS.md)).

## Files

```
Private/Recordings/<uuid>/     manifest.json, audio.<ext>, transcripts/, summaries, as in Recordings/, each sealed
Private/Notes/<uuid>/          note.md, history.json, manifest.json, attachments/, the same
Private/NoteTopics/<uuid>.json
Private/Moves/<uuid>.json      moves in progress: IDs and nothing else
Private/InProgress/<uuid>/     recording.sealed: a recording being made, or waiting for the next unlock
Private/Open/<uuid>/           files that had to be opened (transcribing, Quick Look, sharing), deleted as it locks and at launch
```

`SealedFile` is AES-GCM over 1 MiB pieces, so length doesn't matter. Each file has a key of its own, derived from the
Private key and a random salt, and is bound to its place under `Private/`: cut short, reordered or swapped for another, it
doesn't open. What was deleted for good leaves a tombstone, which lies in the clear.

`FileRecordingRepository` and `NoteRepository` do the reading and writing, as for the open library. They only take their
files through `StoreFiles`, which seals them. Unlocked, `PrivateSection` has a second `AfterwordStore` over them. Locking
lets go of it, and with it of the key, the search index and everything that was read.

## Recording into it

`AudioCaptureService` records from the `AVAudioEngine` tap into a `PrivateDraftWriter` in place of an audio file. The sound is
encoded in memory, and each piece (a fraction of a second) is sealed and added to the end of `recording.sealed`. No sound is
on the disk in the clear, and no index is written at the end, so a kill costs at most the piece being written (invariant 1).

- **A chunk** is its size, its ciphertext and its tag, AES-GCM. The file has a key of its own, derived from the Private key
  and a random salt, and a chunk's number is its nonce, so none is used twice. It is bound to the file's header, the
  recording's ID and its number: chunks can't be reordered, dropped from the middle or put into another recording.
- **The writer needs only that file's key,** so recording goes on while the section is locked.
- **Taking it in** (`PrivateStores.takeInDrafts`) happens right after Stop, or at the next unlock when it was stopped behind
  the lock or cut off. Everything up to the last whole chunk becomes a recording, sealed like the others, and only then the
  draft goes. If anything is left after that chunk, the draft is kept too, as `<uuid>.damaged`: a piece that was being written
  at a kill looks the same as a damaged one.
- **Nothing takes the engine's place if it can't start:** the other ways to record write files in the clear.
- **To transcribe or export it, it is opened into `Private/Open/`,** like any private recording: speech engines and other
  apps read files. Those copies are the only times its sound is on the disk in the clear. A transcription's goes when the job
  is done, and everything there as the section locks and at launch. Playing it reads from memory.

## Sharing into it

The share sheet has no key that opens anything, and isn't in the key's access group. At each unlock the app leaves the public
half of an HPKE key pair (`PrivateInboxKey`, derived from the Private key) in the App Group. With it the share sheet seals a
file while iOS hands it over, and what it says about it, so nothing for Private waits there in the clear. The app opens it with
the private half at the next unlock (`ShareInbox`). A file sealed this way says so and is accepted from the inbox only, never
as one of the section's own.

## The key

One 256-bit key, made the first time the section is opened and kept twice, in the access group
`$(AppIdentifierPrefix)com.kmedved.afterword.private`: in iCloud Keychain, which brings it to the owner's other devices, and
in a copy that stays on the device, in case iCloud Keychain is turned off. Only the iPhone and Mac apps are in that group.
Whichever is missing is put back at the next unlock. While the Apple Account that is signed in isn't known to be the library's
own, iCloud Keychain is neither read nor written: its keys may be someone else's.

- It is read only after someone has unlocked the section there. A Mac no one sits at, like the hub, syncs what is sealed
  and never opens it, and gets no copy of its own.
- If there are private items and no key yet, no second one is made: the section says to wait for iCloud Keychain. Should
  two devices each make one before they hear of each other, both are kept, and the older one seals from then on.
- **There is no recovery code.** Without iCloud Keychain and without any device that opened the section, nothing in it can
  be read again.

## Moving

`PrivateMover` writes down what it is about to do, copies, and reads every copy back: a recording's audio is compared by its
SHA-256. Only then is the original deleted for good (invariant 4). iCloud gets the copies first and hears of the deletion
after that. A move that was cut off goes on the next time the section is unlocked. If the original changed meanwhile, it is
copied again. A recording with a transcript or summary that can't be read here doesn't move.

What other devices changed a moment ago is fetched first. If another device writes in a note or attaches something to it
before iCloud has the deletion, the original stays where it was, as that device left it, beside the copy (`bringBack`, the
only deletion that is ever undone: no other device saw it). Other late changes to an original (a recording's title, tags,
speaker names or new summary) go with it, and so does what a device that was offline changed before it heard of the
deletion, as with any deletion.

Each item gets a new ID on the other side, computed from the old one with the key, so two devices that move the same
recording make one copy and nobody else can tell which it was. An ID that was left is never used again. "Use for Testing"
isn't taken along.

The hub drops what it made from a recording that left the library with its next hourly `bench_vault.py queue`, which starts with
`prune-deleted`. What engines heard in earlier bench runs stays in the ledger ([ASR_BENCH.md](ASR_BENCH.md)).

## Sync

`PrivateCloudSync.swift`, in the existing `CKSyncEngine`, with two zones of its own:

| Record | Zone | Holds |
| --- | --- | --- |
| `PrivateItem` | `Private` | a manifest, transcript, summary, note (with its earlier versions) or topic, sealed |
| `PrivateAsset` | `PrivateAssets` | an audio file or attachment, sealed, never changed |

- An iPhone fetches `Library` and `Private` by itself, never `Audio` or `PrivateAssets` (invariant 3). Private audio arrives
  when it is played, and then stays: the iPhone's audio cache leaves it alone.
- The sealed files travel as they are, so a locked device syncs too. Only when an item changed on two devices does it take
  the key to bring them together. It waits for the next unlock, and nothing is saved over it before.
- What has been in Recently Deleted for 30 days goes from iCloud first and from the device after that, so one that was restored on
  another device meanwhile is kept.
- As with notes, nothing is written down about what must be sent: it is what differs from the copy iCloud last had.
- **Deleting the Private data in iCloud** changes nothing in the open library, and the other way round. The section then
  says that it isn't syncing and offers to upload it again. Each half goes up again only when it is asked for itself.

## Dictating and typing there

On the Mac, [MAC_DICTATION.md](MAC_DICTATION.md). On the iPhone the app tells the keyboard while the section shows
(`KeyboardBridge.setPrivateField`), renewed every ten seconds and good for thirty. Meanwhile the keyboard learns nothing, keeps
nothing, and sends nothing. A dictation that is waiting to be typed survives a short look at another app, where it can't be
had, and goes when the section locks. Edit Mode and translation say "Not available in Private".

A private note in the share sheet says the same for itself (`setPrivateShare`), so the section may lock meanwhile. The share
sheet asks for no Face ID: it is given only what was dictated in it, never what still waits for the section to open.
