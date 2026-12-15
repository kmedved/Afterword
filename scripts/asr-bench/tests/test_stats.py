import random
import unittest

from asrbench import stats


def clusters(n, errors, words=100, jitter=0, seed=1):
    rng = random.Random(seed)
    return {f"c{i}": [max(0, errors + rng.randint(-jitter, jitter)), words] for i in range(n)}


class BootstrapTests(unittest.TestCase):
    def test_deterministic_for_a_seed(self):
        a, b = clusters(30, 10, jitter=5, seed=1), clusters(30, 8, jitter=5, seed=2)
        first = stats.paired_bootstrap(a, b, draws=2000)
        self.assertEqual(first, stats.paired_bootstrap(a, b, draws=2000))
        self.assertNotEqual(first["ci95_pp"], stats.paired_bootstrap(a, b, draws=2000, seed=7)["ci95_pp"])

    def test_clear_improvement_is_better_and_regression_is_worse(self):
        inc = clusters(40, 10, jitter=2)
        better = {k: [v[0] - 4, v[1]] for k, v in inc.items()}
        self.assertEqual(stats.paired_bootstrap(inc, better, draws=2000)["verdict"], "better")
        self.assertEqual(stats.paired_bootstrap(better, inc, draws=2000)["verdict"], "worse")
        result = stats.paired_bootstrap(inc, better, draws=2000)
        self.assertLess(result["delta_pp"], 0)
        self.assertGreater(result["relative_gain"], 0)
        self.assertLess(result["ci95_pp"][1], 0)

    def test_noise_is_a_tie(self):
        rng = random.Random(3)
        inc = clusters(40, 10)
        noisy = {k: [v[0] + rng.choice([-3, 3]), v[1]] for k, v in inc.items()}
        result = stats.paired_bootstrap(inc, noisy, draws=2000)
        self.assertLessEqual(result["ci95_pp"][0], 0)
        self.assertGreaterEqual(result["ci95_pp"][1], 0)
        self.assertEqual(result["verdict"], "tie")

    def test_too_few_clusters_cannot_rank(self):
        inc = clusters(19, 10)
        better = {k: [0, v[1]] for k, v in inc.items()}
        self.assertEqual(stats.paired_bootstrap(inc, better, draws=500)["verdict"], "too small to rank")
        self.assertEqual(stats.paired_bootstrap(inc, better, draws=500, min_clusters=5)["verdict"], "better")
        self.assertEqual(stats.paired_bootstrap({}, {}, draws=10)["verdict"], "too small to rank")

    def test_cluster_metric_weighs_clusters_equally(self):
        inc = {"big": [10, 1000], "small": [5, 10]}
        self.assertAlmostEqual(stats.paired_bootstrap(inc, inc, "cluster", draws=10, min_clusters=1)["incumbent_wer"], 25.5)
        self.assertAlmostEqual(stats.paired_bootstrap(inc, inc, "corpus", draws=10, min_clusters=1)["incumbent_wer"], 1.485, places=3)

    def test_default_draws_are_at_least_ten_thousand(self):
        self.assertGreaterEqual(stats.DRAWS, 10_000)
        self.assertEqual(stats.MIN_CLUSTERS, 20)


class HolmTests(unittest.TestCase):
    def test_known_values(self):
        adjusted = stats.holm([0.01, 0.04, 0.03, 0.005])
        self.assertEqual([round(p, 6) for p in adjusted], [0.03, 0.06, 0.06, 0.02])

    def test_monotone_and_capped(self):
        self.assertEqual(stats.holm([0.5, 0.6]), [1.0, 1.0])
        self.assertEqual(stats.holm([]), [])

    def test_compare_many_applies_holm(self):
        inc = clusters(30, 10, jitter=3)
        slight = {k: [v[0] - 1 if i % 2 else v[0], v[1]] for i, (k, v) in enumerate(inc.items())}
        results = stats.compare_many({"a": (inc, slight), "b": (inc, slight), "c": (inc, slight)}, draws=2000)
        for r in results.values():
            self.assertGreaterEqual(r["holm_p"], r["p_value"])


class CombinedVerdictTests(unittest.TestCase):
    def test_a_win_must_hold_under_both_normalizers(self):
        def both(kb, wh):
            return stats.combine_normalizers({"keyboard-bench": {"verdict": kb}, "whisper-en": {"verdict": wh}})
        self.assertEqual(both("better", "better"), "better")
        self.assertEqual(both("better", "tie"), "tie")
        self.assertEqual(both("better", "worse"), "mixed")
        self.assertEqual(both("better", "too small to rank"), "too small to rank")

    def test_one_normalizer_is_an_error_not_a_verdict(self):
        # Fix 3: no "under both" claim (or KeyError) from a single-normalizer result.
        with self.assertRaisesRegex(stats.ComparisonError, "whisper-en"):
            stats.combine_normalizers({"keyboard-bench": {"verdict": "better"}})


def scores(clips, versions=None):
    """A minimal scores.json: clips = {id: (cluster, words, errors, status)}."""
    return {"normalizers": versions or {"keyboard-bench": "kb/1", "whisper-en": "wh/1"},
            "clips": {cid: {"cluster": cl, "provenance": "silver", "status": status, "stratum": "s",
                            "counts": {"keyboard-bench": [words, errors, 0, 0], "whisper-en": [words, errors, 0, 0]}}
                      for cid, (cl, words, errors, status) in clips.items()}}


class PairingTests(unittest.TestCase):
    def test_pairs_only_on_clips_both_engines_were_eligible_for(self):
        # Fix 2: the challenger was excluded from clip x (its family made the reference). The incumbent did badly
        # there; pairing after aggregation would credit the challenger with a cluster it was never scored on.
        inc = scores({"x": ("k1", 100, 90, "ok"), "y": ("k1", 100, 10, "ok"), "z": ("k2", 100, 10, "ok")})
        chal = scores({"x": ("k1", 100, 0, "excluded"), "y": ("k1", 100, 10, "ok"), "z": ("k2", 100, 10, "ok")})
        self.assertEqual(stats.shared_clips(inc, chal, "silver"), {"y", "z"})
        a, b = stats.paired_counts(inc, chal, "keyboard-bench", "silver")
        self.assertEqual(a, {"k1": [10, 100], "k2": [10, 100]})
        self.assertEqual(a, b)
        self.assertEqual(stats.cluster_counts(inc, "keyboard-bench", "silver")["k1"], [100, 200])

    def test_silent_clusters_count_neither_toward_rank_size_nor_wer(self):
        # Fix 5: 19 speech clusters plus 5 silence clusters is still too small to rank (min 20).
        speech = {f"s{i}": (f"k{i}", 100, 10, "ok") for i in range(19)}
        silence = {f"q{i}": (f"quiet{i}", 0, 0, "ok") for i in range(5)}
        a = scores({**speech, **silence})
        inc, chal = stats.paired_counts(a, a, "whisper-en", "silver")
        self.assertEqual(len(inc), 19)
        self.assertEqual(stats.paired_bootstrap(inc, chal, draws=100)["verdict"], "too small to rank")
        with_empty = dict(inc, quiet=[0, 0])
        result = stats.paired_bootstrap(with_empty, dict(chal, quiet=[3, 0]), "cluster", draws=100, min_clusters=19)
        self.assertEqual((result["clusters"], result["challenger_wer"]), (19, 10.0))


class NormalizerCheckTests(unittest.TestCase):
    def test_both_normalizers_with_identical_versions_are_required(self):
        # Fix 3.
        good = {"keyboard-bench": "kb/1", "whisper-en": "wh/1"}
        self.assertEqual(stats.check_normalizers([{"normalizers": good}, {"normalizers": dict(good)}]), good)
        with self.assertRaisesRegex(stats.ComparisonError, "without whisper-en"):
            stats.check_normalizers([{"normalizers": good}, {"normalizers": {"keyboard-bench": "kb/1"}}])
        with self.assertRaisesRegex(stats.ComparisonError, "different normalizer versions"):
            stats.check_normalizers([{"normalizers": good}, {"normalizers": dict(good, **{"whisper-en": "wh/2"})}])


class GateTests(unittest.TestCase):
    NOISY = {"verdict": "better", "relative_gain": 0.15, "relative_gain_ci95": [0.05, 0.25]}
    CLEAN = {"delta_pp": 0.3}

    def test_passes_when_every_check_passes(self):
        self.assertTrue(stats.adoption_gate(self.NOISY, self.CLEAN, 0, 250.0)["pass"])

    def test_each_check_can_fail(self):
        cases = {
            "noisy_meeting_gain": (dict(self.NOISY, relative_gain=0.08), self.CLEAN, 0, 250.0),
            "clean_regression": (self.NOISY, {"delta_pp": 0.6}, 0, 250.0),
            "silence": (self.NOISY, self.CLEAN, 1, 250.0),
            "ptt_latency": (self.NOISY, self.CLEAN, 0, 301.0),
        }
        for check, args in cases.items():
            result = stats.adoption_gate(*args)
            self.assertFalse(result["pass"], check)
            self.assertFalse(result["checks"][check]["pass"], check)
        tie = dict(self.NOISY, verdict="tie", relative_gain_ci95=[-0.01, 0.3])
        self.assertFalse(stats.adoption_gate(tie, self.CLEAN, 0, 250.0)["pass"])

    def test_unmeasured_fails(self):
        result = stats.adoption_gate(None, None, None, None)
        self.assertFalse(result["pass"])
        self.assertTrue(all(not c["pass"] for c in result["checks"].values()))


if __name__ == "__main__":
    unittest.main()
