"""Paired cluster bootstrap, Holm correction, and the adoption gate.

A comparison resamples whole clusters (meetings, recordings, speakers) with replacement, so clips that share a
room or a voice never count as independent evidence. Both engines are scored on the same clusters in every draw
(paired). Verdicts:
- "too small to rank": fewer independent clusters than `min_clusters` (default 20);
- "tie": the 95% interval of the difference includes 0 (or, with several challengers, the Holm-adjusted p >= 0.05);
- "better" / "worse": the challenger's WER is lower / higher, interval excluding 0.
"""

import random

DRAWS = 10_000
SEED = 20261214
MIN_CLUSTERS = 20
ALPHA = 0.05


def cluster_counts(scores, norm, provenance):
    """{cluster: [errors, words]} for one engine's scores.json, one normalizer and one provenance group."""
    out = {}
    for clip in scores["clips"].values():
        if clip["status"] == "excluded" or clip["provenance"] != provenance:
            continue
        words, s, d, i = clip["counts"][norm]
        entry = out.setdefault(clip["cluster"], [0, 0])
        entry[0] += s + d + i
        entry[1] += words
    return out


def _wer(pairs, metric):
    if metric == "cluster":
        rates = [e / w for e, w in pairs if w]
        return 100 * sum(rates) / len(rates) if rates else 0.0
    words = sum(w for _, w in pairs)
    return 100 * sum(e for e, _ in pairs) / words if words else 0.0


def paired_bootstrap(incumbent, challenger, metric="corpus", draws=DRAWS, seed=SEED, min_clusters=MIN_CLUSTERS):
    """Challenger minus incumbent WER (percentage points; negative = challenger better) with a 95% interval.

    `incumbent`/`challenger`: {cluster: [errors, words]}. Only clusters both engines were scored on are used, with
    the incumbent's word counts (identical references give identical counts)."""
    clusters = sorted(set(incumbent) & set(challenger))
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


def compare_many(incumbent, challengers, metric="corpus", draws=DRAWS, seed=SEED, min_clusters=MIN_CLUSTERS):
    """Several challengers against one incumbent: each paired bootstrap, then Holm across them."""
    results = {name: paired_bootstrap(incumbent, counts, metric, draws, seed, min_clusters)
               for name, counts in challengers.items()}
    ranked = [name for name, r in results.items() if r.get("p_value") is not None]
    for name, adjusted in zip(ranked, holm([results[n]["p_value"] for n in ranked])):
        results[name]["holm_p"] = round(adjusted, 5)
        results[name]["verdict"] = verdict(results[name], min_clusters, adjusted if len(ranked) > 1 else None)
    return results


def combine_normalizers(per_norm):
    """A win (or loss) must hold under every normalizer; anything else is a tie, or "mixed" if they disagree."""
    verdicts = {r["verdict"] for r in per_norm.values()}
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
