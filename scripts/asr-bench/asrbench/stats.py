"""Paired cluster bootstrap, Holm correction, and the adoption gate.

A comparison resamples whole clusters (meetings, recordings, speakers) with replacement, so clips that share a
room or a voice never count as independent evidence. Both engines are scored on the same clips in every draw
(paired): only clips both runs were eligible for (neither excluded its reference as self-produced) and that have
reference words. Silence (no reference words) is judged by the non-speech checks, not here. Verdicts:
- "too small to rank": fewer independent clusters than `min_clusters` (default 20);
- "tie": the 95% interval of the difference includes 0 (or, with several challengers, the Holm-adjusted p >= 0.05);
- "better" / "worse": the challenger's WER is lower / higher, interval excluding 0.
"""

import random

DRAWS = 10_000
SEED = 20261214
MIN_CLUSTERS = 20
ALPHA = 0.05
# A comparison claims a verdict "under both normalizers" only when both were scored, with the same versions.
REQUIRED_NORMALIZERS = ("keyboard-bench", "whisper-en")


class ComparisonError(ValueError):
    pass


def cluster_counts(scores, norm, provenance, clip_ids=None):
    """{cluster: [errors, words]} for one engine's scores.json, one normalizer and one provenance group, over clips
    with reference words (optionally only `clip_ids`)."""
    out = {}
    for clip_id, clip in scores["clips"].items():
        if clip["status"] == "excluded" or clip["provenance"] != provenance:
            continue
        if clip_ids is not None and clip_id not in clip_ids:
            continue
        words, s, d, i = clip["counts"][norm]
        if not words:
            continue
        entry = out.setdefault(clip["cluster"], [0, 0])
        entry[0] += s + d + i
        entry[1] += words
    return out


def shared_clips(a, b, provenance):
    """Clip ids both runs scored (not excluded) in `provenance`: the only clips a paired comparison may use."""
    def eligible(scores):
        return {cid for cid, clip in scores["clips"].items()
                if clip["status"] != "excluded" and clip["provenance"] == provenance}
    return eligible(a) & eligible(b)


def paired_counts(a, b, norm, provenance):
    """(a's, b's) cluster counts over their shared eligible clips, so a clip one engine was excluded from (its
    family made the reference) can't move the comparison."""
    shared = shared_clips(a, b, provenance)
    return cluster_counts(a, norm, provenance, shared), cluster_counts(b, norm, provenance, shared)


def check_normalizers(score_sets):
    """Raises unless every scores.json has both required normalizers, with identical versions across them."""
    versions = None
    for scores in score_sets:
        have = scores.get("normalizers") or {}
        missing = [n for n in REQUIRED_NORMALIZERS if n not in have]
        if missing:
            raise ComparisonError(f"a run was scored without {', '.join(missing)}; re-score it under both "
                                  f"{' and '.join(REQUIRED_NORMALIZERS)} before comparing")
        current = {n: have[n] for n in REQUIRED_NORMALIZERS}
        if versions is None:
            versions = current
        elif current != versions:
            raise ComparisonError(f"runs were scored with different normalizer versions ({versions} vs {current}); "
                                  "re-score them with the same bench before comparing")
    return versions


def _wer(pairs, metric):
    if metric == "cluster":
        rates = [e / w for e, w in pairs if w]
        return 100 * sum(rates) / len(rates) if rates else 0.0
    words = sum(w for _, w in pairs)
    return 100 * sum(e for e, _ in pairs) / words if words else 0.0


def paired_bootstrap(incumbent, challenger, metric="corpus", draws=DRAWS, seed=SEED, min_clusters=MIN_CLUSTERS):
    """Challenger minus incumbent WER (percentage points; negative = challenger better) with a 95% interval.

    `incumbent`/`challenger`: {cluster: [errors, words]}. Only clusters both engines were scored on and that have
    reference words are used (and counted toward `min_clusters`)."""
    clusters = sorted(c for c in set(incumbent) & set(challenger) if incumbent[c][1] and challenger[c][1])
    pairs_a = [incumbent[c] for c in clusters]
    pairs_b = [challenger[c] for c in clusters]
    base_a, base_b = _wer(pairs_a, metric), _wer(pairs_b, metric)
    out = {"metric": metric, "clusters": len(clusters), "incumbent_wer": round(base_a, 3), "challenger_wer": round(base_b, 3),
           "delta_pp": round(base_b - base_a, 3),
           "relative_gain": round((base_a - base_b) / base_a, 4) if base_a else None,
           "draws": draws, "seed": seed}
    if not clusters:
        out.update(verdict="too small to rank", ci95_pp=None, p_value=None, relative_gain_ci95=None)
        return out
    rng = random.Random(seed)
    k = len(clusters)
    indices = range(k)
    deltas, gains = [], []
    for _ in range(draws):
        picks = rng.choices(indices, k=k)
        a = _wer([pairs_a[p] for p in picks], metric)
        b = _wer([pairs_b[p] for p in picks], metric)
        deltas.append(b - a)
        gains.append((a - b) / a if a else 0.0)
    deltas.sort()
    gains.sort()
    lo, hi = deltas[int(0.025 * draws)], deltas[min(draws - 1, int(0.975 * draws))]
    below = sum(d <= 0 for d in deltas)
    above = sum(d >= 0 for d in deltas)
    p_value = min(1.0, 2 * (min(below, above) + 1) / (draws + 1))
    out.update(ci95_pp=[round(lo, 3), round(hi, 3)], p_value=round(p_value, 5),
               relative_gain_ci95=[round(gains[int(0.025 * draws)], 4), round(gains[min(draws - 1, int(0.975 * draws))], 4)])
    out["verdict"] = verdict(out, min_clusters)
    return out


def verdict(result, min_clusters=MIN_CLUSTERS, adjusted_p=None):
    if result["clusters"] < min_clusters:
        return "too small to rank"
    lo, hi = result["ci95_pp"]
    if lo <= 0 <= hi or (adjusted_p is not None and adjusted_p >= ALPHA):
        return "tie"
    return "better" if hi < 0 else "worse"


def holm(p_values):
    """Holm-Bonferroni adjusted p-values, in the input order (step-down, kept monotone)."""
    order = sorted(range(len(p_values)), key=lambda i: p_values[i])
    adjusted = [0.0] * len(p_values)
    running = 0.0
    m = len(p_values)
    for rank, i in enumerate(order):
        running = max(running, min(1.0, (m - rank) * p_values[i]))
        adjusted[i] = running
    return adjusted


def compare_many(pairs, metric="corpus", draws=DRAWS, seed=SEED, min_clusters=MIN_CLUSTERS):
    """Several challengers against one incumbent, `pairs` = {name: (incumbent counts, challenger counts)} (each pair
    over its own shared clips): each paired bootstrap, then Holm across them."""
    results = {name: paired_bootstrap(inc, chal, metric, draws, seed, min_clusters) for name, (inc, chal) in pairs.items()}
    ranked = [name for name, r in results.items() if r.get("p_value") is not None]
    for name, adjusted in zip(ranked, holm([results[n]["p_value"] for n in ranked])):
        results[name]["holm_p"] = round(adjusted, 5)
        results[name]["verdict"] = verdict(results[name], min_clusters, adjusted if len(ranked) > 1 else None)
    return results


def combine_normalizers(per_norm):
    """A win (or loss) must hold under both required normalizers; anything else is a tie, or "mixed" if they
    disagree. Raises if either normalizer is missing."""
    missing = [n for n in REQUIRED_NORMALIZERS if n not in per_norm]
    if missing:
        raise ComparisonError(f"no verdict under both normalizers without {', '.join(missing)}")
    verdicts = {per_norm[n]["verdict"] for n in REQUIRED_NORMALIZERS}
    if "too small to rank" in verdicts:
        return "too small to rank"
    if len(verdicts) == 1:
        return verdicts.pop()
    return "mixed" if {"better", "worse"} <= verdicts else "tie"


GATE = {"noisy_relative_gain": 0.10, "clean_regression_pp": 0.5, "silence_text": 0, "ptt_p95_ms": 300.0}


def adoption_gate(noisy, clean, silence_text, ptt_p95_ms, thresholds=GATE):
    """Whether a challenger may replace the incumbent. Each argument is the relevant comparison (paired_bootstrap
    result under the gate's normalizer, or a per-normalizer dict combined by the caller) or measurement; None
    means "not measured" and fails that criterion."""
    checks = {}
    if noisy is None:
        checks["noisy_meeting_gain"] = {"pass": False, "why": "no noisy-meeting comparison"}
    else:
        gain = noisy.get("relative_gain")
        ci = noisy.get("relative_gain_ci95")
        ok = (gain is not None and gain >= thresholds["noisy_relative_gain"] and ci is not None and ci[0] > 0
              and noisy["verdict"] == "better")
        checks["noisy_meeting_gain"] = {"pass": ok, "relative_gain": gain, "ci95": ci, "verdict": noisy["verdict"],
                                        "need": f">= {thresholds['noisy_relative_gain']:.0%} with CI excluding 0"}
    if clean is None:
        checks["clean_regression"] = {"pass": False, "why": "no clean comparison"}
    else:
        checks["clean_regression"] = {"pass": clean["delta_pp"] <= thresholds["clean_regression_pp"],
                                      "delta_pp": clean["delta_pp"], "need": f"<= {thresholds['clean_regression_pp']} pp"}
    checks["silence"] = {"pass": silence_text is not None and silence_text <= thresholds["silence_text"],
                         "clips_with_text": silence_text, "need": "no text on silence"}
    checks["ptt_latency"] = {"pass": ptt_p95_ms is not None and ptt_p95_ms <= thresholds["ptt_p95_ms"],
                             "p95_ms": ptt_p95_ms, "need": f"<= {thresholds['ptt_p95_ms']:.0f} ms p95 (timing-valid run)"}
    return {"pass": all(c["pass"] for c in checks.values()), "checks": checks}
