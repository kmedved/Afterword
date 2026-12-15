#!/usr/bin/env bash
set -euo pipefail

# Takes a read-only snapshot of MacWhisper's library on another Mac (default host alias: `air`) into the hub's
# import staging, for `afterword-import plan --macwhisper <snapshot>` (docs/IMPORT.md).
#
# Usage: scripts/import-macwhisper-snapshot.sh [--host air] [--staging DIR]
#
# Read-only on the source Mac: the database is copied with `sqlite3 'file:…?mode=ro' .backup` into a temporary file
# under /tmp on that Mac (MacWhisper can keep running), the copy is pulled here, and only that temporary copy is
# deleted. Audio is pulled with rsync (sender side only reads). Nothing inside ~/Library/Application Support/MacWhisper
# is ever written, moved, or deleted. Prints counts only.

HOST="air"
STAGING="$HOME/Library/Application Support/Afterword/ImportStaging"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="${2:?--host needs a value}"; shift 2 ;;
    --staging) STAGING="${2:?--staging needs a directory}"; shift 2 ;;
    -h|--help) sed -n '4,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

REMOTE_DB='$HOME/Library/Application Support/MacWhisper/Database/main.sqlite'
REMOTE_MEDIA='Library/Application\ Support/MacWhisper/Database/ExternalMedia/'  # escaped for the remote shell
STAMP="$(date -u +%Y%m%d-%H%M%S)"
SNAPSHOT="$STAGING/sources/macwhisper-$HOST-$STAMP"
REMOTE_TMP="/tmp/afterword-macwhisper-$STAMP-$RANDOM.sqlite"

umask 077
mkdir -p "$SNAPSHOT/ExternalMedia"

cleanup_remote() {
  # Only ever the temporary backup this script created.
  ssh -o BatchMode=yes "$HOST" "rm -f '$REMOTE_TMP'" >/dev/null 2>&1 || true
}
trap cleanup_remote EXIT

echo "[1/3] Consistent read-only database backup on $HOST"
ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" \
  "sqlite3 \"file:$REMOTE_DB?mode=ro\" \".backup '$REMOTE_TMP'\""
scp -q -o BatchMode=yes "$HOST:$REMOTE_TMP" "$SNAPSHOT/main.sqlite"
cleanup_remote
trap - EXIT

echo "[2/3] Listing unique referenced audio (sessions and session-less Voice Memos)"
LIST="$SNAPSHOT/.media-list"
# Session audio, plus Voice Memos that have no session. MacWhisper's second (byte-identical) copy of a session's
# Voice Memo is not copied.
sqlite3 "file:$SNAPSHOT/main.sqlite?mode=ro&immutable=1" "
  SELECT DISTINCT filename FROM mediafile
  WHERE type = 'original'
    AND (sessionID IS NOT NULL
         OR voiceMemoID NOT IN (SELECT voiceMemoID FROM session WHERE voiceMemoID IS NOT NULL));" > "$LIST"
COUNT="$(wc -l < "$LIST" | tr -d ' ')"
echo "      $COUNT referenced media files"

echo "[3/3] Copying audio (read-only on $HOST)"
rsync -a --files-from="$LIST" "$HOST:$REMOTE_MEDIA" "$SNAPSHOT/ExternalMedia/"
rm -f "$LIST"
COPIED="$(find "$SNAPSHOT/ExternalMedia" -type f | wc -l | tr -d ' ')"
BYTES="$(du -sk "$SNAPSHOT/ExternalMedia" | cut -f1)"
echo "[OK] Snapshot: $COPIED files, $((BYTES / 1024)) MB"
echo "SNAPSHOT=$SNAPSHOT"
