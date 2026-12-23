#!/usr/bin/env python3
"""Scores gate G2 (coding accuracy and prose control) from the texts the app wrote.

    python3 -I scripts/dictation-g2-score.py MANIFEST ROWS REPORT [--no-gate-fail] [--quiet]

MANIFEST is the corpus scripts/dictation-g2-bench.sh made; ROWS is what `Afterword-Mac --verify-dictation-g2` wrote
for each engine: every clip's text with plain formatting (baselineText) and with the dictionary, project symbols and
app profile (phase2Text), and its timings. Prints per-clip, per-category and summary lines, writes REPORT, and exits 1
if the first engine fails the gate: at least as many exact tokens as the baseline (and more, unless 95% are right), no
prose regression, and a p95 under 300 ms.
"""

import argparse
import json
import math
import sys
import unicodedata


def words(text):
    """Lowercased runs of letters, marks, digits and apostrophes, without the outer apostrophes."""
    spaced = "".join(c if c == "'" or unicodedata.category(c)[0] in "LMN" else " " for c in text.lower())
    return [word for word in (w.strip("'") for w in spaced.split()) if word]


def word_edits(reference, hypothesis):
    ref, hyp = words(reference), words(hypothesis)
    previous = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        current = [i]
        for j, h in enumerate(hyp, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (r != h)))
        previous = current
    return previous[-1], len(ref)


def percentile(values, p):
    ordered = sorted(values)
    return ordered[max(0, math.ceil(p * len(ordered)) - 1)] if ordered else 0


def ratio(part, whole, empty=None):
    return part / whole if whole else empty


def score_clip(clip, row):
    code = clip["kind"] == "code"
    base, final, expected = row["baselineText"], row["phase2Text"], clip["expectedTokens"]
    missed = [t for t in expected if t not in final] if code else []
    out = {
        "id": clip["id"], "kind": clip["kind"], "voice": clip.get("voice"), "category": clip.get("category"),
        "audioMs": row["audioMs"], "rawText": row["rawText"], "baselineText": base, "phase2Text": final,
        "expectedTokens": expected,
        "baselineTokenHits": sum(t in base for t in expected) if code else 0,
        "phase2TokenHits": len(expected) - len(missed) if code else 0,
        "missedPhase2Tokens": missed,
        "proseBadTokens": [] if code else [t for t in clip.get("forbiddenTokens") or [] if t in final],
        "proseMissingTokens": [] if code else [t for t in expected if t.lower() not in final.lower()],
        "asrMs": row["asrMs"], "boostMs": row["boostMs"], "fmtMs": row["fmtMs"],
        "totalMs": row["asrMs"] + row["boostMs"] + row["fmtMs"],
    }
    if (clip.get("referenceText") or "").strip():
        out["baselineWEREdits"], out["referenceWords"] = word_edits(clip["referenceText"], base)
        out["phase2WEREdits"], _ = word_edits(clip["referenceText"], final)
    return {key: value for key, value in out.items() if value is not None}


def exact_hits(clip):
    return clip["phase2TokenHits"] if clip["kind"] == "code" else len(clip["expectedTokens"]) - len(clip["proseMissingTokens"])


def score_category(name, clips):
    expected = sum(len(c["expectedTokens"]) for c in clips)
    hits = sum(map(exact_hits, clips))
    reference = sum(c.get("referenceWords", 0) for c in clips)
    edits = sum(c.get("phase2WEREdits", 0) for c in clips)
    out = {
        "category": name, "clipCount": len(clips), "expectedTokens": expected, "phase2TokenHits": hits,
        "tokenHitRate": ratio(hits, expected), "referenceWords": reference, "phase2WEREdits": edits,
        "phase2WER": ratio(edits, reference), "proseFalseRewrites": sum(bool(c["proseBadTokens"]) for c in clips),
        "failingClips": [c["id"] for c in clips if exact_hits(c) < len(c["expectedTokens"]) or c["proseBadTokens"]],
    }
    return {key: value for key, value in out.items() if value is not None}


def score_engine(run, manifest_clips):
    by_id = {clip["id"]: clip for clip in manifest_clips}
    clips = [score_clip(by_id[row["id"]], row) for row in run["clips"]]
    code = [c for c in clips if c["kind"] == "code"]
    prose = [c for c in clips if c["kind"] != "code"]
    tokens = sum(len(c["expectedTokens"]) for c in code)
    base_hits = sum(c["baselineTokenHits"] for c in code)
    hits = sum(c["phase2TokenHits"] for c in code)
    reference = sum(c.get("referenceWords", 0) for c in clips)
    regressions = sum(bool(c["proseBadTokens"] or c["proseMissingTokens"]) for c in prose)
    rewrites = sum(bool(c["proseBadTokens"]) for c in prose)
    asr, total = [c["asrMs"] for c in clips], [c["totalMs"] for c in clips]
    grouped = {}
    for clip in clips:
        grouped.setdefault(clip.get("category") or clip["kind"], []).append(clip)
    out = {
        **{key: run[key] for key in ("engine", "variant", "backend", "ctcInstalled")},
        "clipCount": len(clips), "totalCodeTokens": tokens, "baselineCodeHits": base_hits, "phase2CodeHits": hits,
        "baselineCodeHitRate": ratio(base_hits, tokens, 0), "phase2CodeHitRate": ratio(hits, tokens, 0),
        "baselineWER": ratio(sum(c.get("baselineWEREdits", 0) for c in clips), reference),
        "phase2WER": ratio(sum(c.get("phase2WEREdits", 0) for c in clips), reference),
        "proseRegressions": regressions, "proseClipCount": len(prose), "proseFalseRewrites": rewrites,
        "proseFalseRewriteRate": ratio(rewrites, len(prose)),
        "categories": [score_category(name, group) for name, group in grouped.items()],
        "asrP50Ms": percentile(asr, 0.5), "asrP95Ms": percentile(asr, 0.95),
        "totalP50Ms": percentile(total, 0.5), "totalP95Ms": percentile(total, 0.95), "totalMaxMs": max(total, default=0),
        "gatePass": hits >= base_hits and (not tokens or hits > base_hits or hits * 100 / tokens >= 95)
        and not regressions and percentile(total, 0.95) < 300,
        "clips": clips,
    }
    return {key: value for key, value in out.items() if value is not None}


def print_clip(engine, clip):
    timing = f"({clip['totalMs']} ms, asr {clip['asrMs']} ms, boost {clip['boostMs']} ms, fmt {clip['fmtMs']} ms)"
    if clip["kind"] == "code":
        count = len(clip["expectedTokens"])
        print(f"[G2 {engine} code {clip['id']}] baseline {clip['baselineTokenHits']}/{count} → "
              f"phase2 {clip['phase2TokenHits']}/{count} {timing}\n    base: {clip['baselineText']}")
    else:
        print(f"[G2 {engine} prose {clip['id']}] bad={json.dumps(clip['proseBadTokens'], ensure_ascii=False)} "
              f"missing={json.dumps(clip['proseMissingTokens'], ensure_ascii=False)} {timing}")
    print(f"    p2:   {clip['phase2Text']}")


def print_summary(report):
    engine = report["engine"]
    for c in report["categories"]:
        tokens = f"{c['phase2TokenHits']}/{c['expectedTokens']} ({c['tokenHitRate']:.1%})" if "tokenHitRate" in c else "–"
        wer = f"{c['phase2WER']:.2%} ({c['phase2WEREdits']}/{c['referenceWords']} words)" if "phase2WER" in c else "–"
        failing = "; failing: " + ", ".join(c["failingClips"]) if c["failingClips"] else ""
        print(f"[G2 CATEGORY {engine}] {c['category']}: clips {c['clipCount']}; exact tokens {tokens}; WER {wer}; "
              f"prose false rewrites {c['proseFalseRewrites']}{failing}")
    tokens = report["totalCodeTokens"]

    def share(hits):
        return f"{hits}/{tokens} ({hits * 100 / tokens if tokens else 0:.1f}%)"

    wer = f"; WER: base {report['baselineWER']:.2%} → dict {report['phase2WER']:.2%}" if "phase2WER" in report else ""
    print(f"[G2 SUMMARY {engine} ({report['variant']})] code exact tokens: "
          f"baseline {share(report['baselineCodeHits'])} → phase2 {share(report['phase2CodeHits'])}{wer}; "
          f"prose regressions: {report['proseRegressions']}; prose false rewrites: {report['proseFalseRewrites']}/"
          f"{report['proseClipCount']} ({report.get('proseFalseRewriteRate', 0):.1%}); decode+boost+fmt "
          f"p50 {report['totalP50Ms']} ms, p95 {report['totalP95Ms']} ms (asr p95 {report['asrP95Ms']} ms); "
          f"gate: {'PASS' if report['gatePass'] else 'FAIL'}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("manifest")
    parser.add_argument("rows")
    parser.add_argument("report")
    parser.add_argument("--no-gate-fail", action="store_true")
    parser.add_argument("--quiet", action="store_true", help="only the category and summary lines")
    args = parser.parse_args()
    with open(args.manifest) as manifest, open(args.rows) as rows:
        clips = json.load(manifest)["clips"]
        reports = [score_engine(run, clips) for run in json.load(rows)]
    for report in reports:
        if not args.quiet:
            for clip in report["clips"]:
                print_clip(report["engine"], clip)
        print_summary(report)
    with open(args.report, "w") as out:
        json.dump(reports, out, indent=2, sort_keys=True, ensure_ascii=False)
    print(f"[G2] Wrote JSON report to {args.report}")
    first = reports[0]
    if len(reports) == 1 and not args.no_gate_fail and not first["gatePass"]:
        sys.exit(f"[FAIL] Gate G2 did not pass for {first['engine']} (phase2 {first['phase2CodeHits']}/"
                 f"{first['totalCodeTokens']} vs baseline {first['baselineCodeHits']}/{first['totalCodeTokens']}, "
                 f"proseRegressions={first['proseRegressions']}, p95={first['totalP95Ms']} ms).")


if __name__ == "__main__":
    main()
