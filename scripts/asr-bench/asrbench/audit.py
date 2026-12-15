"""The from-scratch audit of the span method (docs/ASR_BENCH.md, "Private gold set (P4)").

On audit excerpts a person typed the transcript from the audio alone. Comparing that reference with the same
excerpt's draft agreement regions (spans as wildcards, asrbench/spans.py `shared_misses`) measures what span
labeling can't catch: words every seed family agreed on and got wrong. Reported as counts and rates, with a
cluster-bootstrap interval (recordings resampled whole) once there are enough recordings.
"""

import random

from . import spans
from .stats import DRAWS, SEED

MIN_CI_CLUSTERS = 5


def audit_pairs(vault):
    """[(cluster_id, from-scratch reference text, draft)] for visible audit excerpts that have both."""
    out = []
    for meta in vault.excerpts():
        if meta.get("visibility") != "visible" or not meta.get("audit"):
            continue
        reference = vault.read(meta["excerpt_id"], "reference.json")
        draft = vault.read(meta["excerpt_id"], "draft.json")
        if reference and draft and reference.get("label_method") == "from-scratch":
            out.append((meta["cluster_id"], reference["text"], draft))
    return out


def ratio_ci(per_cluster, draws=DRAWS, seed=SEED):
    """95% percentile interval of sum(errors) / sum(words) over clusters resampled with replacement."""
    clusters = list(per_cluster.values())
    rng = random.Random(seed)
    rates = []
    for _ in range(draws):
        errors = words = 0
        for _ in clusters:
            e, w = clusters[rng.randrange(len(clusters))]
            errors += e
            words += w
        if words:
            rates.append(100 * errors / words)
    rates.sort()
    if not rates:
        return None
    return [round(rates[int(0.025 * (len(rates) - 1))], 2), round(rates[int(0.975 * (len(rates) - 1))], 2)]


def report(vault, normalizers, draws=DRAWS, seed=SEED):
    """Counts and rates per normalizer; no text."""
    pairs = audit_pairs(vault)
    excerpts = vault.excerpts()
    out = {"audit_assigned": sum(1 for m in excerpts if m.get("audit") and m.get("visibility") == "visible"),
           "audit_scored": len(pairs), "clusters": len({c for c, _, _ in pairs}), "normalizers": {}}
    for name, normalizer in normalizers.items():
        per_cluster, totals = {}, {"errors": 0, "agreement_ref_words": 0, "ref_words": 0, "S": 0, "D": 0, "I": 0}
        for cluster, text, draft in pairs:
            counts = spans.shared_misses(text, draft, normalizer)
            for key in totals:
                totals[key] += counts[key]
            entry = per_cluster.setdefault(cluster, [0, 0])
            entry[0] += counts["errors"]
            entry[1] += counts["agreement_ref_words"]
        words = totals["agreement_ref_words"]
        block = dict(totals, version=normalizer.version,
                     miss_rate_pct=round(100 * totals["errors"] / words, 2) if words else None,
                     agreement_coverage_pct=round(100 * words / totals["ref_words"], 1) if totals["ref_words"] else None)
        if len(per_cluster) >= MIN_CI_CLUSTERS:
            block["ci95_pct"] = ratio_ci(per_cluster, draws, seed)
        else:
            block["ci95_pct"] = None
            block["ci_note"] = f"an interval needs audit excerpts from at least {MIN_CI_CLUSTERS} recordings"
        out["normalizers"][name] = block
    return out
