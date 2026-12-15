"""Paths, hashing and small JSON helpers shared by the bench."""

import hashlib
import json
import os
from pathlib import Path

HOME = Path.home()
CACHE = Path(os.environ.get("AFTERWORD_BENCH_CACHE", HOME / "Library/Caches/afterword-bench"))
SUITES = CACHE / "suites"
LEDGER = Path(os.environ.get("AFTERWORD_BENCH_LEDGER", HOME / "Library/Application Support/Afterword/Bench"))
VENV_PYTHON = CACHE / "venv/bin/python"
REPO = Path(__file__).resolve().parents[3]


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha256_text(text):
    return sha256_bytes(text.encode("utf-8"))


def sha256_file(path, chunk=1 << 22):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            block = handle.read(chunk)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def canonical_json(value):
    """One spelling per value, so hashes of JSON don't depend on key order or spacing."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def read_jsonl(path):
    rows = []
    with open(path, encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            if line.strip():
                try:
                    rows.append(json.loads(line))
                except ValueError as error:
                    raise ValueError(f"{path}:{number}: {error}") from None
    return rows


def write_json_new(path, value):
    """Writes a file that must not exist yet (the ledger never overwrites)."""
    with open(path, "x", encoding="utf-8") as handle:
        json.dump(value, handle, indent=2, sort_keys=True, ensure_ascii=False)
        handle.write("\n")


def write_jsonl_new(path, rows):
    with open(path, "x", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row, sort_keys=True, ensure_ascii=False) + "\n")


def atomic_write_text(path, text):
    path = Path(path)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def percentile(values, q):
    """Linear interpolation between closest ranks (numpy's default)."""
    if not values:
        return None
    ordered = sorted(values)
    position = (len(ordered) - 1) * q
    low = int(position)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)
