#!/usr/bin/env python3
"""Makes the suite `keyboard-fixtures-v1` from the keyboard bench's 545 clips (scripts/keyboard-bench/fixtures.py).

    python3 -I scripts/asr-bench/corpora/keyboard_fixtures.py [--fixtures ~/Library/Caches/afterword-keyboard-bench/fixtures-v1]

Writes (or refreshes) the suite from the fixtures' index.json, with the WAVs used in place through an `audio`
symlink. Clusters: a LibriSpeech speaker (its clean, babble and pink-noise copies are one cluster, and the long
clips join their speaker when a clean clip's text appears in them), a dictation sentence (all voices reading it),
and each FLEURS and silence clip on its own. Provenance: LibriSpeech, its noisy copies, the long clips and FLEURS
are human-checked; dictation sentences and silence are script.
"""

import argparse
import json
import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from asrbench import textnorm  # noqa: E402
from asrbench.suite import Suite, write_suite  # noqa: E402
from asrbench.util import SUITES, sha256_file  # noqa: E402

SUITE_ID = "keyboard-fixtures"
FIXTURES = Path.home() / "Library/Caches/afterword-keyboard-bench/fixtures-v1"
HUMAN = ("librispeech-clean", "librispeech-other", "noisy-babble-10db", "noisy-babble-5db", "noisy-pink-10db", "long", "fleurs")


def clusters_for(items):
    """{fixture id: cluster id} as described in the module docstring."""
    out = {}
    clean_text = {}
    for item in items:
        fid, kind = item["id"], item["set"]
        speaker = re.match(r"^(?:librispeech-(?:clean|other)|babble10|babble5|pink10)-(\d+)-", fid)
        if speaker:
            out[fid] = f"ls-{speaker.group(1)}"
            if kind == "librispeech-clean":
                clean_text[item["reference"].lower()] = out[fid]
        elif kind == "dictation-tts":
            out[fid] = "tts-" + fid.split("-")[1]
    for item in items:
        if item["id"] in out:
            continue
        if item["set"] == "long":
            text = item["reference"].lower()
            joined = sorted({c for ref, c in clean_text.items() if ref and ref in text})
            out[item["id"]] = joined[0] if len(joined) == 1 else "long"
        else:
            out[item["id"]] = item["id"]
    return out


def build_suite(fixtures):
    items = json.loads((fixtures / "index.json").read_text())
    folder = SUITES / f"{SUITE_ID}-v1"
    folder.mkdir(parents=True, exist_ok=True)
    link = folder / "audio"
    if link.is_symlink() and Path(os.readlink(link)) != fixtures:
        link.unlink()
    if not link.exists():
        link.symlink_to(fixtures, target_is_directory=True)
    clusters = clusters_for(items)
    rows = []
    for item in items:
        rows.append({
            "id": item["id"], "audio": f"audio/{item['file']}", "codec": "wav-pcm16-16k-mono", "dur_s": item["seconds"],
            "ref_text": item["reference"], "ref_provenance": "human-checked" if item["set"] in HUMAN else "script",
            "cluster_id": clusters[item["id"]], "stratum": item["set"], "audio_sha256": sha256_file(fixtures / item["file"]),
            "terms": item.get("terms") or []})
    meta = {"suite_id": SUITE_ID, "version": 1, "kind": "dictation", "created": "from fixtures index.json",
            "license": "LibriSpeech CC BY 4.0; FLEURS CC BY 4.0; TTS sentences and silence generated locally",
            "sources": [{"name": "scripts/keyboard-bench/fixtures.py", "index_sha256": sha256_file(fixtures / "index.json")}],
            "privacy_tier": "public", "encoder": {"name": "none", "note": "16 kHz PCM WAV as the keyboard bench made them"},
            "normalizers": list(textnorm.DEFAULT)}
    write_suite(folder, meta, rows)
    return Suite.load(folder)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--fixtures", type=Path, default=FIXTURES)
    suite = build_suite(parser.parse_args().fixtures)
    print(f"suite {suite.suite_id}: {len(suite.rows)} clips, {len({r['cluster_id'] for r in suite.rows})} clusters, "
          f"SHA-256 {suite.sha256[:16]}")


if __name__ == "__main__":
    main()
