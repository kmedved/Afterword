#!/usr/bin/env python3
"""Accuracy-vs-speed Pareto frontiers from the ledger, written to a versioned frontier.json.

    python3 -I scripts/asr-bench/frontier.py [--ledger DIR] [--out FILE] [--markdown FILE] [--include-private]
        [--draws 10000] [--seed N] [--min-clusters 20]

A configuration is (engine, variant, weights SHA-256, LocalVQE on/off). Its accuracy on a suite is its latest
accuracy run there; its speed on a device class (Mac model) is its latest timing-valid latency run on that Mac with
the same engine, variant, weights and denoise setting: p95 ms on the dictation path (push-to-talk) for dictation
suites, minutes of processing per hour of audio on the recording path for meeting and long-form suites. Accuracy
runs on one suite are only compared over the same clips; the clip selection most configurations share is used and
the others are listed as left out.

One configuration dominates another when it is no slower and no less accurate, and strictly better on one of the
two, where:
- speeds within 100 ms (push-to-talk p95) or 1 min/h (recordings) are a speed tie;
- accuracy is the paired cluster bootstrap's verdict (stats.py), so a statistical tie is a tie; with fewer
  clusters than --min-clusters the point estimates decide, and the frontier says so (`basis: point estimate`);
- it must hold under every normalizer.
The frontier is every configuration nothing dominates. Ties are listed per point.

The file is data for people and tools; nothing here generates Swift sources. --markdown rewrites the block between
`<!-- BENCH:FRONTIER -->` and `<!-- /BENCH:FRONTIER -->` in that file (refusing if the markers are missing); it
lists public suites only unless --include-private.
"""

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from asrbench import ledger, stats  # noqa: E402
from asrbench.util import LEDGER, atomic_write_text  # noqa: E402

SCHEMA = "afterword.asr-bench.frontier/1"
SPEED_TIE = {"ptt_p95_ms": 100.0, "minutes_per_hour": 1.0}
BEGIN, END = "<!-- BENCH:FRONTIER -->", "<!-- /BENCH:FRONTIER -->"
MEETING_KINDS = ("meeting", "long-form")


def config_key(run):
    return (run["engine_id"], run.get("variant"), run.get("weights_sha256"), bool(run.get("denoise")))


def config_name(run):
    return f"{run['canonical_engine']}{' +LocalVQE' if run.get('denoise') else ''}"


def speed_relation(a, b, tie):
    """'faster' / 'slower' / 'tie' for a against b."""
    if a < b - tie:
        return "faster"
    if a > b + tie:
        return "slower"
    return "tie"


def accuracy_relation(a, b, normalizers, provenance, metric, draws, seed, min_clusters):
    """'better' / 'worse' / 'tie' for a's scores against b's under every normalizer, and the basis used."""
    relations, basis = set(), "bootstrap"
    for norm in normalizers:
        result = stats.paired_bootstrap(stats.cluster_counts(b, norm, provenance), stats.cluster_counts(a, norm, provenance),
                                        metric, draws, seed, min_clusters)
        if result["verdict"] == "too small to rank":
            basis = "point estimate"
            delta = result["delta_pp"]
            relations.add("better" if delta < 0 else "worse" if delta > 0 else "tie")
        else:
            relations.add(result["verdict"])
    if len(relations) == 1:
        return relations.pop(), basis
    return ("tie" if relations != {"better", "worse"} else "mixed"), basis


def pareto(points, relation, speed_tie):
    """Marks each point's dominators and ties. `relation(a, b)` is a's accuracy relation to b."""
    for a in points:
        a["dominated_by"], a["ties"] = [], []
    for a in points:
        for b in points:
            if a is b:
                continue
            speed = speed_relation(b["latency"], a["latency"], speed_tie)
            if speed == "slower":
                continue
            acc = relation(b, a)
            if acc in ("better", "tie") and speed in ("faster", "tie") and (acc == "better" or speed == "faster"):
                a["dominated_by"].append(b["config"])
            elif acc == "tie" and speed == "tie":
                a["ties"].append(b["config"])
    for a in points:
        a["on_frontier"] = not a["dominated_by"]
    return [p["config"] for p in sorted(points, key=lambda p: p["latency"]) if p["on_frontier"]]


def latest_by(runs, key):
    out = {}
    for run in runs:  # oldest first, so later runs win
        out[key(run)] = run
    return out


def build(runs, load_scores, draws=stats.DRAWS, seed=stats.SEED, min_clusters=stats.MIN_CLUSTERS, include_private=True):
    accuracy = [r for r in runs if r["mode"] == "accuracy" and r.get("app_exit", 0) == 0]
    latency = [r for r in runs if r["mode"] == "latency" and r.get("timing_valid")]
    devices = sorted({r["device"]["model"] for r in latency})
    chips = {r["device"]["model"]: r["device"].get("chip") for r in latency}
    frontiers = []
    for suite_id in sorted({r["suite_id"] for r in accuracy}):
        suite_runs = [r for r in accuracy if r["suite_id"] == suite_id]
        if not include_private and any(r.get("privacy_tier") not in (None, "public") for r in suite_runs):
            continue
        latest = latest_by(suite_runs, lambda r: (config_key(r), r["selection_sha256"]))
        selections = {}
        for (cfg, selection), run in latest.items():
            selections.setdefault(selection, {})[cfg] = run
        selection, chosen = max(selections.items(), key=lambda kv: (len(kv[1]), kv[1][next(iter(kv[1]))]["clips_selected"]))
        left_out = sorted({config_name(r) for s, group in selections.items() if s != selection for r in group.values()
                           if config_key(r) not in chosen})
        kind = next(iter(chosen.values())).get("suite_kind")
        axis = "minutes_per_hour" if kind in MEETING_KINDS else "ptt_p95_ms"
        metric = "cluster" if kind in MEETING_KINDS else "corpus"
        scores = {cfg: load_scores(run) for cfg, run in chosen.items()}
        first = next(iter(scores.values()))
        normalizers = sorted(first["normalizers"])
        for device in devices:
            def wanted(r, cfg):
                path_ok = r["bench_path"] == "recording" if axis == "minutes_per_hour" else r["bench_path"] in ("auto", "dictation")
                return r["device"]["model"] == device and config_key(r) == cfg and path_ok
            for provenance in sorted({p for s in scores.values() for p in s["groups"]}):
                points, unmatched = [], []
                for cfg, run in sorted(chosen.items(), key=lambda kv: config_name(kv[1])):
                    if provenance not in scores[cfg]["groups"]:
                        continue
                    timed = [r for r in latency if wanted(r, cfg)]
                    timing = (load_scores(timed[-1]).get("timing") or {}) if timed else {}
                    value = timing.get("p95_ms" if axis == "ptt_p95_ms" else "minutes_per_hour")
                    if value is None:
                        unmatched.append({"config": config_name(run), "why": f"no timing-valid {axis} latency run on {device}"})
                        continue
                    group = scores[cfg]["groups"][provenance]
                    points.append({
                        "config": config_name(run), "engine_id": run["engine_id"], "canonical_engine": run["canonical_engine"],
                        "variant": run.get("variant"), "weights_sha256": run.get("weights_sha256"),
                        "denoise": bool(run.get("denoise")), "accuracy_run": run["run_id"], "latency_run": timed[-1]["run_id"],
                        "wer": {n: group[n]["overall"]["mean_cluster_wer" if metric == "cluster" else "wer"] for n in normalizers},
                        "clusters": group[normalizers[0]]["overall"]["clusters"], "latency": value, "_cfg": cfg})
                bases, cache = set(), {}
                flip = {"better": "worse", "worse": "better", "tie": "tie", "mixed": "mixed"}

                def relation(a, b):
                    if (b["config"], a["config"]) in cache:
                        return flip[cache[(b["config"], a["config"])]]
                    rel, basis = accuracy_relation(scores[a["_cfg"]], scores[b["_cfg"]], normalizers, provenance, metric,
                                                   draws, seed, min_clusters)
                    bases.add(basis)
                    cache[(a["config"], b["config"])] = rel
                    return rel
                front = pareto(points, relation, SPEED_TIE[axis])
                for p in points:
                    p.pop("_cfg")
                frontiers.append({
                    "device_model": device, "chip": chips.get(device), "suite_id": suite_id,
                    "suite_sha256": first["suite_sha256"], "selection_sha256": selection, "clips": first["clips_selected"],
                    "provenance": provenance, "wer_metric": "mean per-cluster WER" if metric == "cluster" else "corpus WER",
                    "latency_axis": axis, "speed_tie": SPEED_TIE[axis], "normalizers": normalizers,
                    "basis": "point estimate" if "point estimate" in bases else "bootstrap",
                    "frontier": front, "points": sorted(points, key=lambda p: p["latency"]), "unmatched": unmatched,
                    "left_out_other_clip_selection": left_out})
    untimed = sorted({f"{config_name(r)} @ {r['suite_id']}" for r in accuracy
                      if not any(config_key(t) == config_key(r) for t in latency)})
    return {"schema": SCHEMA, "generated": ledger.utc_now(), "accuracy_without_timing": untimed,
            "note": None if devices else "no timing-valid latency runs in the ledger yet, so no frontier",
            "rules": {"speed_tie": SPEED_TIE, "draws": draws, "seed": seed, "min_clusters": min_clusters,
                      "dominance": "no slower (within the speed tie), no less accurate (bootstrap verdict under every "
                                   "normalizer; point estimates below min_clusters), strictly better on one axis"},
            "devices": devices, "frontiers": frontiers}


def render_markdown(doc):
    lines = [f"Generated {doc['generated']} by `scripts/asr-bench/frontier.py` (schema `{doc['schema']}`).", ""]
    if not doc["frontiers"]:
        lines.append("No frontier yet: needs accuracy runs plus timing-valid latency runs for the same configurations.")
    if doc.get("accuracy_without_timing"):
        lines += ["", "Accuracy runs with no timing-valid latency run: " + ", ".join(doc["accuracy_without_timing"]) + "."]
    for f in doc["frontiers"]:
        unit = "p95 ms (push-to-talk)" if f["latency_axis"] == "ptt_p95_ms" else "min per hour of audio"
        lines += [f"**{f['suite_id']}** ({f['provenance']} references, {f['clips']} clips) on {f['device_model']}"
                  f"{' ' + f['chip'] if f.get('chip') else ''}: {f['wer_metric']} vs {unit}, ranked by {f['basis']}.", "",
                  "| Configuration | " + " | ".join(f"WER {n.split('/')[0]}" for n in f["normalizers"]) + f" | {unit} | Frontier | Ties |",
                  "|---|" + "---:|" * len(f["normalizers"]) + "---:|---|---|"]
        for p in f["points"]:
            lines.append(f"| {p['config']} | " + " | ".join(f"{p['wer'][n]}%" for n in f["normalizers"])
                         + f" | {p['latency']} | {'yes' if p['on_frontier'] else 'no'} | {', '.join(p['ties']) or '-'} |")
        for u in f["unmatched"]:
            lines.append(f"| {u['config']} | " + " | ".join("-" for _ in f["normalizers"]) + f" | - | {u['why']} | - |")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def rewrite_block(text, block):
    start, end = text.find(BEGIN), text.find(END)
    if start < 0 or end < start:
        raise ValueError(f"missing {BEGIN} ... {END} markers")
    return text[:start + len(BEGIN)] + "\n" + block + text[end:]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--ledger", default=str(LEDGER))
    parser.add_argument("--out")
    parser.add_argument("--markdown")
    parser.add_argument("--include-private", action="store_true")
    parser.add_argument("--draws", type=int, default=stats.DRAWS)
    parser.add_argument("--seed", type=int, default=stats.SEED)
    parser.add_argument("--min-clusters", type=int, default=stats.MIN_CLUSTERS)
    args = parser.parse_args()
    runs = ledger.list_runs(args.ledger)

    def load_scores(run):
        return json.loads((Path(run["_dir"]) / "scores.json").read_text())

    doc = build(runs, load_scores, args.draws, args.seed, args.min_clusters)
    out = Path(args.out or Path(args.ledger) / "frontier.json")
    atomic_write_text(out, json.dumps(doc, indent=2, sort_keys=True) + "\n")
    print(f"{len(doc['frontiers'])} frontiers over {len(doc['devices'])} device classes -> {out}")
    if doc["note"]:
        print(f"  {doc['note']}; untimed: {', '.join(doc['accuracy_without_timing'])}")
    for f in doc["frontiers"]:
        print(f"  {f['suite_id']} [{f['provenance']}] on {f['device_model']}: {', '.join(f['frontier']) or '(no points)'}")
    if args.markdown:
        public = doc if args.include_private else build(runs, load_scores, args.draws, args.seed, args.min_clusters,
                                                         include_private=False)
        path = Path(args.markdown)
        atomic_write_text(path, rewrite_block(path.read_text(), render_markdown(public)))
        print(f"rewrote the {BEGIN} block in {path}")


if __name__ == "__main__":
    main()
