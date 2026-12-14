#!/usr/bin/env python3
"""End-to-end check of `afterword mcp` over real stdio pipes (docs/MCP.md).

Usage: python3 -I scripts/mcp-stdio-check.py <path-to-afterword-binary>

Builds a synthetic library in a temp folder (a live recording, one in Trash, a tombstone whose transcript file
was left behind, dictation history, and Training Capture-style files, each carrying a marker word), runs
`afterword mcp --root <temp>`, and speaks newline-delimited JSON-RPC to it: initialize, tools/list, every tool,
the exclusions, a malformed line, then EOF. Fails unless every reply is one line of valid JSON on stdout, the
excluded data never appears, the process exits 0 at EOF, and the folder is byte-for-byte unchanged.
"""

import hashlib
import json
import os
import subprocess
import sys
import tempfile

LIVE = "11111111-1111-1111-1111-111111111111"
TRASHED = "33333333-3333-3333-3333-333333333333"
TOMBSTONE = "44444444-4444-4444-4444-444444444444"
MARKERS = ["TRASHMARKER", "TOMBMARKER", "DICTATIONMARKER", "TRAININGMARKER"]


def write_json(path, value):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as handle:
        json.dump(value, handle)


def recording(root, rid, title, text, created, trashed=None, deleted=None):
    audio = b"\xab" * 64
    folder = os.path.join(root, "Recordings", rid)
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "audio.aac"), "wb") as handle:
        handle.write(audio)
    manifest = {
        "schemaVersion": 2, "id": rid, "createdAt": created, "sourceDevice": "iPhone",
        "audioFilename": "audio.aac", "durationMs": 12000, "audioByteCount": len(audio),
        "audioSHA256": hashlib.sha256(audio).hexdigest(), "localeIdentifier": "en_US",
        "endReason": "userStopped", "title": title,
    }
    if trashed:
        manifest["trashedAt"] = trashed
    if deleted:
        manifest["deletedAt"] = deleted
    write_json(os.path.join(folder, "manifest.json"), manifest)
    write_json(os.path.join(folder, "transcripts", "apple-speech.json"), {
        "schemaVersion": 2, "recordingId": rid, "engine": "apple-speech", "localeIdentifier": "en_US",
        "completedAt": created,
        "segments": [{"index": 0, "startMs": 0, "endMs": 3000, "text": text, "speaker": "Speaker 1"}],
        "speakerNames": {"Speaker 1": "Alex"},
    })


def snapshot(root):
    state = {}
    for folder, _, files in os.walk(root):
        state[folder] = "dir"
        for name in files:
            path = os.path.join(folder, name)
            with open(path, "rb") as handle:
                state[path] = (os.stat(path).st_mtime_ns, hashlib.sha256(handle.read()).hexdigest())
    return state


def main():
    if len(sys.argv) != 2 or not os.access(sys.argv[1], os.X_OK):
        sys.exit("usage: mcp-stdio-check.py <afterword-binary>")
    binary = sys.argv[1]
    failures = []

    def check(condition, message):
        if not condition:
            failures.append(message)

    with tempfile.TemporaryDirectory(prefix="afterword-mcp-e2e-") as root:
        recording(root, LIVE, "Architecture Sync", "Ship Fluid Speech Pro next.", "2026-12-01T10:00:00.000Z")
        recording(root, TRASHED, "Secret Trash Plan", "TRASHMARKER launch codes", "2026-12-02T10:00:00.000Z",
                  trashed="2026-12-02T11:00:00.000Z")
        recording(root, TOMBSTONE, "Deleted Diary", "TOMBMARKER private words", "2026-12-03T10:00:00.000Z",
                  trashed="2026-12-03T11:00:00.000Z", deleted="2026-12-03T11:00:00.000Z")
        write_json(os.path.join(root, "Dictation", "History.json"), {"entries": [{"text": "DICTATIONMARKER"}]})
        for name in ("typing.jsonl", "keystrokes.jsonl", "dictations.jsonl"):
            os.makedirs(os.path.join(root, "Training"), exist_ok=True)
            with open(os.path.join(root, "Training", name), "w") as handle:
                handle.write('{"text": "TRAININGMARKER"}\n')
        before = snapshot(root)

        requests = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "e2e", "version": "1"}}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "list_recordings", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "search", "arguments": {"query": "alex"}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call",
             "params": {"name": "get_transcript", "arguments": {"id": LIVE, "format": "timestamped"}}},
            {"jsonrpc": "2.0", "id": 6, "method": "tools/call",
             "params": {"name": "get_transcript", "arguments": {"id": LIVE, "engine": "parakeet"}}},
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "get_transcript", "arguments": {"id": TRASHED}}},
            {"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "get_transcript", "arguments": {"id": TOMBSTONE}}},
            {"jsonrpc": "2.0", "id": 9, "method": "tools/call",
             "params": {"name": "get_transcript", "arguments": {"id": "../Dictation/History.json"}}},
            {"jsonrpc": "2.0", "id": 10, "method": "resources/list"},
            {"jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": {"name": "delete_recording", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 12, "method": "ping"},
        ]
        lines = [json.dumps(r) for r in requests[:12]] + ["{this is not json"] + [json.dumps(requests[12])]
        lines += [json.dumps({"jsonrpc": "2.0", "id": 20 + i, "method": "tools/call",
                              "params": {"name": "search", "arguments": {"query": marker}}}) for i, marker in enumerate(MARKERS)]
        process = subprocess.run([binary, "mcp", "--root", root], input="\n".join(lines) + "\n",
                                 capture_output=True, text=True, timeout=60)
        check(process.returncode == 0, f"exit code {process.returncode} at EOF (stderr: {process.stderr[-500:]})")

        replies = {}
        for line in process.stdout.split("\n"):
            if not line:
                continue
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                failures.append(f"stdout line is not JSON: {line[:200]}")
                continue
            check(message.get("jsonrpc") == "2.0", f"reply without jsonrpc 2.0: {line[:200]}")
            replies[message.get("id")] = message
        check(len(replies) == 17, f"expected 17 replies, got {len(replies)}")
        check(process.stdout.endswith("\n"), "stdout must end with a newline")
        check('"jsonrpc"' not in process.stderr, "protocol output leaked to stderr")

        def text(rid):
            result = replies.get(rid, {}).get("result", {})
            return "\n".join(block.get("text", "") for block in result.get("content", [])), result.get("isError", False)

        check(replies.get(1, {}).get("result", {}).get("protocolVersion") == "2025-03-26", "initialize did not echo 2025-03-26")
        names = [tool["name"] for tool in replies.get(2, {}).get("result", {}).get("tools", [])]
        check(names == ["list_recordings", "search", "get_transcript"], f"tools/list: {names}")
        listing, _ = text(3)
        check(json.loads(listing or "{}").get("total") == 1 and LIVE in listing, "list_recordings should show only the live recording")
        found, _ = text(4)
        check(json.loads(found or "{}").get("total") == 1, "search 'alex' should find the live recording")
        transcript, error = text(5)
        check(not error and "[00:00] Alex: Ship Fluid Speech Pro next." in transcript, f"get_transcript timestamped: {transcript[:200]}")
        missing, error = text(6)
        check(error and "no 'parakeet' transcript (available: apple-speech)" in missing, f"engine fallback: {missing[:200]}")
        for rid in (7, 8):
            hidden, error = text(rid)
            check(error and hidden.startswith("No recording with ID"), f"excluded ID {rid} answered: {hidden[:200]}")
        unsafe, error = text(9)
        check(error and unsafe.startswith("Invalid recording ID"), f"path-like ID answered: {unsafe[:200]}")
        check(replies.get(10, {}).get("error", {}).get("code") == -32601, "resources/list should be -32601")
        check(replies.get(11, {}).get("error", {}).get("code") == -32602, "unknown tool should be -32602")
        check(replies.get(12, {}).get("result") == {}, "ping should return {}")
        check(replies.get(None, {}).get("error", {}).get("code") == -32700, "malformed line should be -32700 with id null")
        for i, marker in enumerate(MARKERS):
            result, _ = text(20 + i)
            found = json.loads(result or "{}")
            check(found.get("total") == 0 and found.get("results") == [], f"search found excluded {marker}")
        # Searches for the markers echo their query; every other reply must not mention excluded or local data.
        others = json.dumps([reply for rid, reply in replies.items() if not (isinstance(rid, int) and rid >= 20)])
        for marker in MARKERS + ["Secret Trash Plan", "Deleted Diary", "launch codes", root]:
            check(marker not in others, f"a reply contains excluded or local data: {marker}")
        check(snapshot(root) == before, "the library folder changed")

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}", file=sys.stderr)
        sys.exit(1)
    print(f"[OK] afterword mcp stdio e2e: 17 replies, 3 tools, exclusions hold, read-only, clean EOF ({binary})")


if __name__ == "__main__":
    main()
