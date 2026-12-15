"""Suite manifests: `suite.json` + `corpus.jsonl` in one folder, audio beside them.

`corpus.jsonl` has one row per clip:

    id              unique within the suite
    audio           path relative to the suite folder
    codec           aac-adts | wav | ...
    dur_s           seconds
    ref_text        the reference transcript (unnormalized; scoring normalizes both sides)
    ref_provenance  script | edited-span | human-checked | human-transcribed | silver
                    (human-checked: a person corrected engine drafts; human-transcribed: a person typed it from the
                    audio alone, with no engine text in view)
    ref_produced_by optional: the model family that produced a silver/edited reference (whisper, cohere, ...)
    ref_text may contain UNSURE_TOKEN where a person couldn't make out the words: the scorer aligns it as a
    wildcard (it matches any hypothesis words at no cost and counts no reference words), so unsure audio is
    excluded rather than guessed.
    cluster_id      the independent unit for the bootstrap (meeting, recording, speaker)
    stratum         reporting group (device, condition, set)
    segments        optional [{"speaker", "start", "end", "text"}] in seconds, for timing and MeetEval
    speakers        optional list of speaker labels
    audio_sha256    SHA-256 of the audio file
    ref_sha256      SHA-256 of canonical JSON of {ref_text, segments, ref_provenance, ref_produced_by}

`suite_sha256` is SHA-256 over the sorted lines "id<TAB>audio_sha256<TAB>ref_sha256<LF>": it changes when any
clip's audio, reference or provenance changes, and only then. `corpus_sha256` covers every field of every row
(clusters and strata too), so anything that pairs or groups clips keys on it as well.
"""

import json
import os
import re
from pathlib import Path

from .util import atomic_write_text, canonical_json, read_jsonl, sha256_file, sha256_text

SCHEMA = "afterword.asr-bench.suite/1"
PROVENANCES = ("script", "edited-span", "human-checked", "human-transcribed", "silver")
# Survives both normalizers unchanged (tests/test_vault_suite.py checks keyboard-bench, and whisper-en when its
# venv is set up); never a real word.
UNSURE_TOKEN = "zzunsurezz"
PRIVACY_TIERS = ("public", "private")
SUITE_KEYS = ("suite_id", "version", "created", "license", "sources", "privacy_tier", "encoder", "normalizers")
ROW_KEYS = ("id", "audio", "codec", "dur_s", "ref_text", "ref_provenance", "cluster_id", "stratum",
            "audio_sha256", "ref_sha256")
REF_FIELDS = ("ref_text", "segments", "ref_provenance", "ref_produced_by")
HEX64 = re.compile(r"^[0-9a-f]{64}$")


class SuiteError(ValueError):
    pass


def ref_sha256(row):
    return sha256_text(canonical_json({key: row.get(key) for key in REF_FIELDS}))


def suite_sha256(rows):
    lines = sorted(f'{row["id"]}\t{row["audio_sha256"]}\t{row["ref_sha256"]}\n' for row in rows)
    return sha256_text("".join(lines))


def selection_sha256(ids):
    """Identifies a subset of a suite's clips (a slice run scores only these)."""
    return sha256_text("".join(f"{clip_id}\n" for clip_id in sorted(ids)))


def corpus_sha256(rows):
    """SHA-256 of every row's canonical JSON, rows sorted by id."""
    return sha256_text("".join(canonical_json(row) + "\n" for row in sorted(rows, key=lambda row: row["id"])))


class AudioHashCache:
    """SHA-256 of audio files, cached by (real path, size, mtime): verifying a suite rehashes only changed files."""

    def __init__(self, path):
        self.path = Path(path)
        try:
            self.entries = json.loads(self.path.read_text())
        except (OSError, ValueError):
            self.entries = {}
        self.dirty = False

    def sha256(self, file):
        real = os.path.realpath(file)
        stat = os.stat(real)
        key = f"{real}|{stat.st_size}|{stat.st_mtime_ns}"
        if key not in self.entries:
            self.entries[key] = sha256_file(real)
            self.dirty = True
        return self.entries[key]

    def save(self):
        if self.dirty:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            atomic_write_text(self.path, json.dumps(self.entries, sort_keys=True))
            self.dirty = False


def validate_rows(rows, suite_dir=None, verify_audio=False, hash_cache=None):
    problems = []
    seen = set()
    for number, row in enumerate(rows, 1):
        where = f'row {number} ({row.get("id", "?")})'
        missing = [key for key in ROW_KEYS if key not in row or row[key] is None]
        if missing:
            problems.append(f"{where}: missing {', '.join(missing)}")
            continue
        if row["id"] in seen:
            problems.append(f"{where}: duplicate id")
        seen.add(row["id"])
        for key in ("audio_sha256", "ref_sha256"):
            if not HEX64.match(str(row[key])):
                problems.append(f"{where}: {key} is not a SHA-256")
        if row["ref_provenance"] not in PROVENANCES:
            problems.append(f'{where}: unknown ref_provenance {row["ref_provenance"]!r} (known: {", ".join(PROVENANCES)})')
        produced = row.get("ref_produced_by")
        if produced is not None and (not isinstance(produced, str) or not re.match(r"^[a-z0-9][a-z0-9._-]*$", produced)):
            problems.append(f"{where}: ref_produced_by must be a lowercase model family")
        if not isinstance(row["dur_s"], (int, float)) or row["dur_s"] <= 0:
            problems.append(f"{where}: dur_s must be positive")
        if not isinstance(row["ref_text"], str):
            problems.append(f"{where}: ref_text must be a string")
        audio = str(row["audio"])
        if audio.startswith("/") or ".." in Path(audio).parts:
            problems.append(f"{where}: audio must be a path inside the suite folder")
        for segment in row.get("segments") or []:
            if not {"speaker", "start", "end", "text"} <= set(segment) or segment["end"] < segment["start"]:
                problems.append(f"{where}: bad segment {segment}")
                break
        if HEX64.match(str(row["ref_sha256"])) and row["ref_sha256"] != ref_sha256(row):
            problems.append(f"{where}: ref_sha256 does not match the reference fields")
        if verify_audio and suite_dir is not None:
            path = Path(suite_dir) / audio
            if not path.is_file():
                problems.append(f"{where}: missing audio {path}")
            elif (hash_cache.sha256(path) if hash_cache else sha256_file(path)) != row["audio_sha256"]:
                problems.append(f"{where}: audio_sha256 does not match {path}")
    return problems


def validate_meta(meta):
    problems = [f"suite.json: missing {key}" for key in SUITE_KEYS if key not in meta]
    if meta.get("schema") != SCHEMA:
        problems.append(f"suite.json: schema must be {SCHEMA}")
    if meta.get("privacy_tier") not in PRIVACY_TIERS:
        problems.append(f"suite.json: privacy_tier must be one of {', '.join(PRIVACY_TIERS)}")
    if not isinstance(meta.get("version"), int):
        problems.append("suite.json: version must be an integer")
    if not isinstance(meta.get("sources", []), list):
        problems.append("suite.json: sources must be a list")
    return problems


class Suite:
    def __init__(self, folder, meta, rows):
        self.folder = Path(folder)
        self.meta = meta
        self.rows = rows
        self.by_id = {row["id"]: row for row in rows}
        self.sha256 = suite_sha256(rows)
        self.corpus_sha256 = corpus_sha256(rows)

    @property
    def suite_id(self):
        return self.meta["suite_id"]

    def audio_path(self, row):
        return self.folder / row["audio"]

    @classmethod
    def load(cls, folder, verify_audio=False, hash_cache=None):
        folder = Path(folder)
        meta = json.loads((folder / "suite.json").read_text(encoding="utf-8"))
        rows = read_jsonl(folder / "corpus.jsonl")
        problems = validate_meta(meta) + validate_rows(rows, folder, verify_audio, hash_cache)
        if hash_cache:
            hash_cache.save()
        if not meta.get("suite_sha256"):
            problems.append("suite.json: missing suite_sha256 (write suites with write_suite)")
        elif not problems and meta["suite_sha256"] != suite_sha256(rows):
            problems.append("suite.json: suite_sha256 does not match corpus.jsonl")
        if problems:
            raise SuiteError(f"{folder}: " + "; ".join(problems[:20]) + (" ..." if len(problems) > 20 else ""))
        return cls(folder, meta, rows)


def finish_row(row):
    """Fills ref_sha256 from the reference fields."""
    row = dict(row)
    row["ref_sha256"] = ref_sha256(row)
    return row


def write_suite(folder, meta, rows):
    """Validates and writes suite.json and corpus.jsonl (replacing a previous version of the same suite)."""
    folder = Path(folder)
    rows = sorted((finish_row(row) for row in rows), key=lambda row: row["id"])
    meta = dict(meta, schema=SCHEMA)
    problems = validate_meta(meta) + validate_rows(rows, folder, verify_audio=False)
    if problems:
        raise SuiteError("; ".join(problems[:20]))
    meta["suite_sha256"] = suite_sha256(rows)
    meta["clips"] = len(rows)
    meta["hours"] = round(sum(row["dur_s"] for row in rows) / 3600, 3)
    meta["clusters"] = len({row["cluster_id"] for row in rows})
    folder.mkdir(parents=True, exist_ok=True)
    atomic_write_text(folder / "corpus.jsonl", "".join(json.dumps(row, sort_keys=True, ensure_ascii=False) + "\n" for row in rows))
    atomic_write_text(folder / "suite.json", json.dumps(meta, indent=2, sort_keys=True, ensure_ascii=False) + "\n")
    return meta
