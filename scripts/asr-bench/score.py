#!/usr/bin/env python3
"""Scores rows against a suite under the bench's rules (failures count, dual normalizers, provenance groups).

    python3 -I scripts/asr-bench/score.py --suite SUITE --rows rows.jsonl [--engine-family cohere]
        [--clip-ids a,b] [--latency] [--normalizers keyboard-bench,whisper-en] [--no-meeteval] [--out scores.json]
    python3 -I scripts/asr-bench/score.py --run RUN_DIR [--out scores.json]   # re-score a ledger run

Without --clip-ids the whole suite is the selection, so every clip without a row counts as a failure.
"""

import argparse
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import ledger, scoring, textnorm  # noqa: E402
from asrbench import vault as vaultlib  # noqa: E402
from asrbench.util import read_jsonl  # noqa: E402
from run import private_vault, resolve_suite  # noqa: E402


def report(scores):
    lines = [f"{scores['suite_id']} ({scores['clips_selected']} clips, engine family {scores['engine_family']})"]
    notes = scores.get("provenance_notes") or {}
    for provenance, group in scores["groups"].items():
        if provenance in notes:
            lines.append(f"[{provenance}] NOTE: {notes[provenance]}")
        for norm, block in group.items():
            o = block["overall"]
            lines.append(f"[{provenance}] {norm}: corpus WER {o['wer']}% (S {o['S']} D {o['D']} I {o['I']} / {o['ref_words']} words), "
                         f"mean per-cluster WER {o['mean_cluster_wer']}% over {o['clusters']} clusters, {o['failed_clips']} failed"
                         + (f", {o['clips_without_reference_words']} clips without reference words (see non-speech)"
                            if o.get("clips_without_reference_words") else ""))
            for stratum, s in block["strata"].items():
                lines.append(f"    {stratum}: WER {s['wer']}% ({s['clips']} clips, {s['failed_clips']} failed)")
    for failure in scores["failures"]:
        lines.append(f"FAILED {failure['id']}: {failure['error'][:160]}")
    if scores.get("excluded"):
        lines.append(f"EXCLUDED {len(scores['excluded']['ids'])} clips: {scores['excluded']['reason']}")
    nonspeech = scores.get("nonspeech") or {}
    if nonspeech:
        lines.append(f"non-speech: {nonspeech['silence']['clips_with_text']}/{nonspeech['silence']['clips']} silence clips with text; "
                     f"{nonspeech['inserted_words_per_minute']} inserted words/min")
    for loop in scores.get("repetition_loops") or []:
        lines.append(f"LOOP {loop['id']}: {loop['loops'][0]}")
    dropouts = scores.get("long_dropouts") or {}
    if dropouts.get("clips"):
        lines.append(f"DROPOUTS: {dropouts['words']} words in runs >= {dropouts['min_words']} across {len(dropouts['clips'])} clips")
    meeteval = scores.get("meeteval") or {}
    for provenance, group in (meeteval.get("groups") or {}).items():
        totals = group.get("totals_pct") or {}
        failed = f", {len(group['failed_sessions'])} failed meetings scored as empty" if group.get("failed_sessions") else ""
        lines.append(f"MeetEval [{provenance}]: cpWER {totals.get('cpwer')}%, tcpWER {totals.get('tcpwer')}%{failed}"
                     if totals else f"MeetEval [{provenance}]: {group.get('error', 'no result')[:200]}")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--suite")
    parser.add_argument("--rows")
    parser.add_argument("--run")
    parser.add_argument("--engine-family")
    parser.add_argument("--clip-ids")
    parser.add_argument("--latency", action="store_true")
    parser.add_argument("--normalizers", default=",".join(textnorm.DEFAULT))
    parser.add_argument("--no-meeteval", action="store_true")
    parser.add_argument("--out")
    args = parser.parse_args()
    names = [n for n in args.normalizers.split(",") if n]
    if args.run:
        try:  # a private run directory: retention first (it may delete this very run)
            vaultlib.prune_for_path(args.run)
        except vaultlib.VaultError as error:
            raise SystemExit(f"refusing to read a private run without retention ({error})")
        if not (Path(args.run) / "run.json").exists():
            raise SystemExit(f"no run at {args.run} (retention deletes a private run when an excerpt it used is gone)")
        run = json.loads((Path(args.run) / "run.json").read_text())
        suite = resolve_suite(run["suite_id"])
        if suite.sha256 != run["suite_sha256"]:
            raise SystemExit(f"suite {run['suite_id']} changed since run {run['run_id']} (SHA-256 differs)")
        rows = read_jsonl(Path(args.run) / "rows.jsonl")
        old = json.loads((Path(args.run) / "scores.json").read_text())
        selection = list(old["clips"])
        family, latency = run["engine_id"], run["mode"] == "latency"
    else:
        suite = resolve_suite(args.suite)
        rows = read_jsonl(args.rows)
        selection = args.clip_ids.split(",") if args.clip_ids else None
        family, latency = args.engine_family, args.latency
    vault = private_vault(suite)
    normalizers = textnorm.load(names, cache_dir=vault.cache_dir / "norm-cache" if vault else None)
    scores = scoring.score_run(suite, rows, normalizers, selection, family, latency=latency, meeteval=not args.no_meeteval)
    print(report(scores))
    if args.out:
        write_scores(args.out, scores, vault)


def write_scores(out, scores, vault):
    """Writes scores.json. A private suite's scores go only inside its vault, mode 0600, never into a checkout."""
    if vault is not None:
        if ledger.inside_git_checkout(out) or not vaultlib.inside(out, vault.root):
            raise SystemExit(f"--out for a private suite must be inside its vault ({vault.root})")
        fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as handle:
            handle.write(json.dumps(scores, indent=2, sort_keys=True) + "\n")
        return
    Path(out).write_text(json.dumps(scores, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
