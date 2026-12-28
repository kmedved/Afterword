# Notes

DARKO Notes, moving into Afterword (DEC-113, Option 1). Phase 1 (CBT-161) is the iPhone's **Notes** tab and the move
from the standalone app. Phase 2 adds iCloud sync, Notes on the Mac and the read-only CLI: until then each vault lives
on one iPhone, and the Mac app only checks archives.

## Where things are

| Path | What |
| --- | --- |
| `Packages/VaultCore` | The encrypted vault, archives, recovery words and `darko-recover`, from DARKO Notes `7c95901`. New here: `Migration/`. No networking, Keychain or UI. Linked into the iPhone and Mac apps only |
| `App/Shared/Notes` | `NotesKeyStore` (Keychain), `NotesMigration` (both steps of the move), and for iPhone `NotesStore` (the model) and `NotesSearch` |
| `App/iPhone/Notes` | The Notes tab: search, pinned notes, topics and recent notes on one screen, the Markdown editor, history, Recently Deleted, attachments |
| `App/Mac/Notes` | Settings › Notes: checks an archive with the 24 words |

## The vault

- `NotesVault/Vault/` in Afterword's folder. On iPhone only `NotesVault/` has complete file protection, so recordings,
  Watch transfers and sync don't depend on it. The vault closes when the iPhone locks and opens again after.
- It opens with the app: no password, no lock screen. The master key is in the Keychain twice, under the access group
  `<team>.com.kmedved.afterword.notes`: in iCloud Keychain, and on the device. A missing copy is written back once the
  other has opened the vault; one that is there but different is left alone.
- That group is **second** in `keychain-access-groups`. A new item with no group named goes in the first one, and the
  keyboard has to find the provider API keys there. Every Notes query names its group.
- The 24 words open the vault if both copies are lost, and open any exported archive.
- It isn't left out of the iPhone's backups, unlike in DARKO Notes, whose own backup folder isn't ported. Until sync
  exists that backup and **Export Archive…** are the only other copies of what's written here.

## Moving from DARKO Notes

1. In DARKO Notes, finish editing, then export an encrypted archive. Unsaved drafts aren't in an archive.
2. On the Mac: Settings › Notes, choose the archive, enter the 24 words, **Check Archive**. This is the only time
   they're typed. The key goes in iCloud Keychain and a receipt is shown.
3. On the iPhone: Notes, **Choose Archive…**, the same file. It finds the key, restores, and shows its receipt.
   The two receipt codes must match.
4. Write only in Afterword from then on. Keep DARKO Notes and the archive for two weeks.

The restore (`OpenVault.restore`) never touches an existing vault. It builds the new one in a folder beside it, closes
it, opens it again with the key read back from the Keychain, and compares it with the archive (`MigrationInventory`):
every live and deleted item, every saved version's decrypted content, and every attachment's size, SHA-256 and full
decryption. Only an exact match is moved into place. Thinning out versions, erasing expired deletions and
removing unused attachment files start 14 days later (`OpenVault.settlingDays`).

## Attachments that play

Audio attachments play through `AudioPlaybackService`, like recordings (`AfterwordStore.toggleNoteAudio`). Opening one
doesn't touch the audio session. Play is refused while Afterword records or a dictation is being spoken, and
starting a recording stops it.

## License

The code from DARKO Notes is GPL-3.0-or-later, by the owner. That's fine for personal builds. Before Afterword is
distributed, it needs a license that fits, and `ITSAppUsesNonExemptEncryption` (now false) has to be reassessed: the vault
encrypts with libsodium.
