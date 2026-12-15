#!/usr/bin/env python3
"""Paired cluster-bootstrap comparisons between ledger runs, and the adoption gate.

    python3 -I scripts/asr-bench/compare.py --incumbent RUN --challenger RUN [--challenger RUN ...]
        [--metric corpus|cluster] [--draws 10000] [--seed N] [--min-clusters 20] [--json OUT]
    python3 -I scripts/asr-bench/compare.py --denoise-pair ENGINE --suite SUITE      # LocalVQE off vs on
    python3 -I scripts/asr-bench/compare.py gate --incumbent ENGINE --challenger ENGINE --noisy SUITE[,SUITE]
        --clean SUITE --silence SUITE [--device MODEL]

RUN is a run id, a run directory, or ENGINE@SUITE (that engine's latest accuracy run on the suite without LocalVQE;
ENGINE+denoise@SUITE for with; ENGINE is the canonical name, e.g. cohere:cohere-2.0, or the --engine argument used). Runs must have scored the same clips. Each comparison is reported per
reference provenance and per normalizer; the combined verdict is a win only if it holds under both normalizers.
Several challengers against one incumbent are Holm-corrected. --metric defaults to cluster (mean per-cluster WER)
for meeting and long-form suites and corpus WER otherwise.

The gate pools the noisy suites' clusters (one provenance only), compares mean per-cluster WER there and corpus WER
on the clean suite, counts silence clips with text, and takes p95 from the challenger's latest timing-valid
dictation-path latency run on this Mac model (or --device). It passes only if every check passes under every
normalizer; exit status 0 = pass, 1 = fail.
"""

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import ledger, stats  # noqa: E402
from asrbench.util import LEDGER  # noqa: E402


def load_run(ledger_root, ref, runs=None):
    """A run by id, directory, or ENGINE@SUITE (that engine's latest accuracy run on the suite)."""
    runs = runs if runs is not None else ledger.list_runs(ledger_root)
    if "@" in ref:
        engine, suite = ref.split("@", 1)
        denoise = engine.endswith("+denoise")
        engine = engine[:-len("+denoise")] if denoise else engine
        candidates = [r for r in runs if r["mode"] == "accuracy" and engine in (r["canonical_engine"], r["engine_arg"])
                      and suite in (r["suite_id"], r["suite_id"].rsplit("-v", 1)[0]) and bool(r.get("denoise")) == denoise]
    elif Path(ref).is_dir():
        candidates = [dict(json.loads((Path(ref) / "run.json").read_text()), _dir=str(Path(ref)))]
    else:
        candidates = [r for r in runs if r["run_id"] == ref]
    if not candidates:
        raise SystemExit(f"no run matches {ref!r} in {ledger_root}")
    run = dict(candidates[-1])
    run["_scores"] = json.loads((Path(run["_dir"]) / "scores.json").read_text())
    return run


def default_metric(run):
    """Mean per-cluster WER for meetings and long-form recordings (each meeting weighs the same), corpus WER else."""
    return "cluster" if run.get("suite_kind") in ("meeting", "long-form") else "corpus"


def check_same_clips(incumbent, challengers):
    base = incumbent["_scores"]
    for other in challengers:
        if (other["_scores"]["suite_sha256"], other["_scores"]["selection_sha256"]) != (base["suite_sha256"], base["selection_sha256"]):
            raise SystemExit(f"run {other['run_id']} scored different clips than {incumbent['run_id']}")


def compare(incumbent, challengers, metric, draws=stats.DRAWS, seed=stats.SEED, min_clusters=stats.MIN_CLUSTERS):
    """{provenance: {normalizer: {run_id: bootstrap}, "combined": {run_id: verdict}}}."""
    check_same_clips(incumbent, challengers)
    base = incumbent["_scores"]
    out = {}
    for provenance in base["groups"]:
        out[provenance] = {}
        for norm in base["normalizers"]:
            inc = stats.cluster_counts(base, norm, provenance)
            chal = {o["run_id"]: stats.cluster_counts(o["_scores"], norm, provenance) for o in challengers}
            out[provenance][norm] = stats.compare_many(inc, chal, metric, draws, seed, min_clusters)
        out[provenance]["combined"] = {
            o["run_id"]: stats.combine_normalizers({n: out[provenance][n][o["run_id"]] for n in base["normalizers"]})
            for o in challengers}
    return out


def label(run):
    return f"{run['canonical_engine']}{' +denoise' if run.get('denoise') else ''} ({run['run_id']})"


def print_comparison(incumbent, challengers, result, metric):
    names = {o["run_id"]: label(o) for o in challengers}
    print(f"incumbent {label(incumbent)} on {incumbent['suite_id']}, metric {metric}")
    for provenance, block in result.items():
        for norm, per in block.items():
            if norm == "combined":
                continue
            for run_id, r in per.items():
                print(f"  [{provenance}] {norm:13s} {names[run_id]}: {r['incumbent_wer']} -> {r['challenger_wer']} "
                      f"({r['delta_pp']:+} pp, CI {r.get('ci95_pp')}, p {r.get('p_value')}, Holm {r.get('holm_p', '-')}, "
                      f"{r['clusters']} clusters): {r['verdict']}")
        for run_id, verdict in block["combined"].items():
            print(f"  [{provenance}] under both normalizers, {names[run_id]}: {verdict}")


def pooled_counts(pairs, norm):
    """Cluster counts pooled across several suites (cluster ids prefixed by suite) for one provenance."""
    provenances = {p for inc, _ in pairs for p in inc["_scores"]["groups"]}
    if len(provenances) != 1:
        raise SystemExit(f"noisy suites mix reference provenances {sorted(provenances)}; gate them separately")
    provenance = provenances.pop()
    inc, chal = {}, {}
    for a, b in pairs:
        check_same_clips(a, [b])
        for cluster, counts in stats.cluster_counts(a["_scores"], norm, provenance).items():
            inc[f"{a['suite_id']}/{cluster}"] = counts
        for cluster, counts in stats.cluster_counts(b["_scores"], norm, provenance).items():
            chal[f"{b['suite_id']}/{cluster}"] = counts
    return inc, chal


def gate(args, runs):
    """The adoption gate, evaluated under every normalizer; it passes only if it passes under all of them."""
    def latest(engine, suite):
        return load_run(args.ledger, f"{engine}@{suite}", runs)

    noisy_pairs = [(latest(args.incumbent, s), latest(args.challenger, s)) for s in args.noisy.split(",")]
    clean_pair = (latest(args.incumbent, args.clean), latest(args.challenger, args.clean))
    check_same_clips(clean_pair[0], [clean_pair[1]])
    silence = (latest(args.challenger, args.silence)["_scores"].get("nonspeech") or {}).get("silence") or {}
    silence_text = silence.get("clips_with_text") if silence.get("clips") else None
    device = args.device or ledger.device()["model"]
    ptt = [r for r in runs if r["mode"] == "latency" and r["timing_valid"] and r["device"]["model"] == device
           and args.challenger in (r["canonical_engine"], r["engine_arg"]) and r["bench_path"] in ("auto", "dictation")]
    p95 = (json.loads((Path(ptt[-1]["_dir"]) / "scores.json").read_text()).get("timing") or {}).get("p95_ms") if ptt else None
    results = {}
    for norm in clean_pair[0]["_scores"]["normalizers"]:
        inc, chal = pooled_counts(noisy_pairs, norm)
        noisy = stats.paired_bootstrap(inc, chal, "cluster", args.draws, args.seed, args.min_clusters)
        provenance = next(iter(clean_pair[0]["_scores"]["groups"]))
        clean = stats.paired_bootstrap(stats.cluster_counts(clean_pair[0]["_scores"], norm, provenance),
                                       stats.cluster_counts(clean_pair[1]["_scores"], norm, provenance),
                                       "corpus", args.draws, args.seed, args.min_clusters)
        results[norm] = stats.adoption_gate(noisy, clean, silence_text, p95)
    passed = all(r["pass"] for r in results.values())
    report = {"pass": passed, "incumbent": args.incumbent, "challenger": args.challenger, "device": device,
              "ptt_latency_run": ptt[-1]["run_id"] if ptt else None,
              "runs": {"noisy": [[a["run_id"], b["run_id"]] for a, b in noisy_pairs],
                       "clean": [clean_pair[0]["run_id"], clean_pair[1]["run_id"]]},
              "per_normalizer": results}
    print(json.dumps(report, indent=2))
    if args.json:
        Path(args.json).write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    sys.exit(0 if passed else 1)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", nargs="?", choices=("compare", "gate"), default="compare")
    parser.add_argument("--ledger", default=str(LEDGER))
    parser.add_argument("--incumbent")
    parser.add_argument("--challenger", action="append", default=[])
    parser.add_argument("--denoise-pair")
    parser.add_argument("--suite")
    parser.add_argument("--metric", choices=("corpus", "cluster"))
    parser.add_argument("--draws", type=int, default=stats.DRAWS)
    parser.add_argument("--seed", type=int, default=stats.SEED)
    parser.add_argument("--min-clusters", type=int, default=stats.MIN_CLUSTERS)
    parser.add_argument("--noisy")
    parser.add_argument("--clean")
    parser.add_argument("--silence")
    parser.add_argument("--device")
    parser.add_argument("--json")
    args = parser.parse_args()
    runs = ledger.list_runs(args.ledger)
    if args.command == "gate":
        gate(args, runs)
        return
    if args.denoise_pair:
        pair = [r for r in runs if r["mode"] == "accuracy" and args.denoise_pair in (r["canonical_engine"], r["engine_arg"])
                and args.suite in (r["suite_id"], r["suite_id"].rsplit("-v", 1)[0])]
        off = [r for r in pair if not r.get("denoise")]
        on = [r for r in pair if r.get("denoise") and off and r["selection_sha256"] == off[-1]["selection_sha256"]
              and r["bench_path"] == off[-1]["bench_path"] and bool(r.get("diarize")) == bool(off[-1].get("diarize"))]
        if not off or not on:
            raise SystemExit("need runs of that engine on that suite with and without --denoise over the same clips")
        incumbent, challengers = load_run(args.ledger, off[-1]["run_id"], runs), [load_run(args.ledger, on[-1]["run_id"], runs)]
    else:
        if not args.incumbent or not args.challenger:
            raise SystemExit("--incumbent and --challenger (or --denoise-pair) are required")
        incumbent = load_run(args.ledger, args.incumbent, runs)
        challengers = [load_run(args.ledger, c, runs) for c in args.challenger]
    metric = args.metric or default_metric(incumbent)
    result = compare(incumbent, challengers, metric, args.draws, args.seed, args.min_clusters)
    print_comparison(incumbent, challengers, result, metric)
    if args.json:
        Path(args.json).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()
