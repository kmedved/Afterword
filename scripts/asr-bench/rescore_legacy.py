#!/usr/bin/env python3
"""Re-scores old shootout rows (the 545-clip keyboard fixtures) under the bench's rules, next to the old scorer.

    ~/Library/Caches/afterword-bench/venv/bin/python -I scripts/asr-bench/rescore_legacy.py \
        [--fixtures ~/Library/Caches/afterword-keyboard-bench/fixtures-v1] [--incumbent LABEL] [--json OUT] \
        LABEL=rows.jsonl [LABEL=rows.jsonl ...]

First it writes (or refreshes) the suite `keyboard-fixtures-v1` from the fixtures' index.json, with the WAVs used
in place through an `audio` symlink. Clusters: a LibriSpeech speaker (its clean, babble and pink-noise copies are
one cluster, and the long clips join their speaker when a clean clip's text appears in them), a dictation
sentence (all voices reading it), and each FLEURS and silence clip on its own. Provenance: LibriSpeech, its noisy
copies, the long clips and FLEURS are human-checked; dictation sentences and silence are script.

Then, per rows file: the old scorer's numbers (scripts/asr-shootout/score.py: failed rows skipped, one blended
WER), the new ones (failures as deletions, per provenance, both normalizers), and paired bootstrap verdicts of every
file against the incumbent (default: the first), Holm-corrected.
"""

import argparse
import importlib.util
import json
import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import scoring, stats, textnorm  # noqa: E402
from asrbench.suite import Suite, write_suite  # noqa: E402
from asrbench.util import REPO, SUITES, read_jsonl, sha256_file  # noqa: E402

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


def old_scores(index, rows_path):
    spec = importlib.util.spec_from_file_location("legacy_score", REPO / "scripts/asr-shootout/score.py")
    legacy = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(legacy)
    fixtures = {item["id"]: item for item in json.loads(index.read_text())}
    return legacy.score_engine(legacy.load_rows(rows_path), fixtures)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("runs", nargs="+", help="LABEL=rows.jsonl")
    parser.add_argument("--fixtures", type=Path, default=FIXTURES)
    parser.add_argument("--incumbent")
    parser.add_argument("--json", type=Path)
    args = parser.parse_args()
    suite = build_suite(args.fixtures)
    print(f"suite {suite.suite_id}: {len(suite.rows)} clips, {len({r['cluster_id'] for r in suite.rows})} clusters, "
          f"SHA-256 {suite.sha256[:16]}")
    normalizers = textnorm.load(textnorm.DEFAULT)
    report = {"suite_id": suite.suite_id, "suite_sha256": suite.sha256, "runs": {}}
    scores = {}
    for item in args.runs:
        label, path = item.split("=", 1)
        rows = read_jsonl(path)
        scores[label] = scoring.score_run(suite, rows, normalizers, None, None, meeteval=False)
        old = old_scores(args.fixtures / "index.json", path)
        s = scores[label]
        new = {prov: {norm: block["overall"] for norm, block in group.items()} for prov, group in s["groups"].items()}
        per_set = {}
        for stratum in sorted({c["stratum"] for c in s["clips"].values()}):
            prov = next(c["provenance"] for c in s["clips"].values() if c["stratum"] == stratum)
            per_set[stratum] = {"old": old["sets"].get(stratum, {}).get("wer"),
                                **{norm: s["groups"][prov][norm]["strata"][stratum]["wer"] for norm in normalizers}}
        report["runs"][label] = {"rows": path, "old_wer_all": old["wer"], "old_missing_skipped": old["missing"],
                                 "new": new, "per_set": per_set, "failures": len(s["failures"]),
                                 "silence_clips_with_text": s["nonspeech"]["silence"]["clips_with_text"],
                                 "repetition_loops": len(s["repetition_loops"]),
                                 "long_dropout_words": s["long_dropouts"]["words"]}
        print(f"\n{label} ({path}): old blended WER {old['wer']}% (skipped {old['missing']} failed rows); "
              f"now {len(s['failures'])} failures counted as deletions")
        for prov, block in new.items():
            print(f"  [{prov}] " + "; ".join(f"{n.split('/')[0]} {b['wer']}% (mean-cluster {b['mean_cluster_wer']}%, "
                                               f"{b['clusters']} clusters)" for n, b in block.items()))
        print("  per set (old / keyboard-bench / whisper-en): " + ", ".join(
            f"{k} {v['old']}/{v[textnorm.KEYBOARD]}/{v[textnorm.WHISPER]}" for k, v in per_set.items()))
    labels = list(scores)
    incumbent = args.incumbent or labels[0]
    challengers = [label for label in labels if label != incumbent]
    if challengers:
        print(f"\npaired cluster bootstrap against {incumbent} (corpus WER, {stats.DRAWS} draws, Holm across {len(challengers)}):")
        verdicts = {}
        for prov in scores[incumbent]["groups"]:
            per_norm = {}
            for norm in normalizers:
                per_norm[norm] = stats.compare_many(stats.cluster_counts(scores[incumbent], norm, prov),
                                                    {c: stats.cluster_counts(scores[c], norm, prov) for c in challengers})
            verdicts[prov] = {}
            for c in challengers:
                combined = stats.combine_normalizers({n: per_norm[n][c] for n in normalizers})
                verdicts[prov][c] = {"combined": combined, **{n: per_norm[n][c] for n in normalizers}}
                kb = per_norm[textnorm.KEYBOARD][c]
                wh = per_norm[textnorm.WHISPER][c]
                print(f"  [{prov}] {c}: {kb['delta_pp']:+} pp CI {kb['ci95_pp']} (keyboard-bench), "
                      f"{wh['delta_pp']:+} pp CI {wh['ci95_pp']} (whisper-en), {kb['clusters']} clusters -> {combined}")
        report["comparisons"] = {"incumbent": incumbent, "verdicts": verdicts}
    if args.json:
        args.json.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
