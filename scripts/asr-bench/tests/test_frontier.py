import unittest

import frontier

KB, WH = "keyboard-bench", "whisper-en"


def point(name, latency):
    return {"id": name, "config": name, "latency": latency}


def table(relations):
    """relation(a, b) from {(a, b): verdict}, filling the mirror image."""
    def relation(a, b):
        if (a["config"], b["config"]) in relations:
            return relations[(a["config"], b["config"])]
        return frontier.FLIP[relations[(b["config"], a["config"])]]
    return relation


class ParetoTests(unittest.TestCase):
    def test_classic_frontier(self):
        points = [point("fast-rough", 100), point("slow-good", 900), point("slow-rough", 1000)]
        relation = table({("slow-good", "fast-rough"): "better", ("slow-rough", "fast-rough"): "tie",
                          ("slow-good", "slow-rough"): "better"})
        self.assertEqual(frontier.pareto(points, relation, 100.0), ["fast-rough", "slow-good"])
        self.assertEqual(points[2]["dominated_by"], ["fast-rough", "slow-good"])

    def test_speed_tie_lets_accuracy_decide(self):
        relation = table({("b", "a"): "better"})
        self.assertEqual(frontier.pareto([point("a", 200), point("b", 280)], relation, 100.0), ["b"])
        self.assertEqual(frontier.pareto([point("a", 200), point("b", 301)], relation, 100.0), ["a", "b"])

    def test_statistical_tie_under_both_lets_speed_decide(self):
        points = [point("quick", 100), point("slow", 500)]
        self.assertEqual(frontier.pareto(points, table({("slow", "quick"): "tie"}), 100.0), ["quick"])

    def test_full_tie_keeps_both_and_lists_the_tie(self):
        points = [point("a", 100), point("b", 150)]
        self.assertEqual(frontier.pareto(points, table({("a", "b"): "tie"}), 100.0), ["a", "b"])
        self.assertEqual(points[0]["ties"], ["b"])

    def test_unranked_or_mixed_never_lets_a_faster_config_eliminate(self):
        # Fix 7: "too small to rank" and normalizers disagreeing (mixed) must not dominate.
        for verdict in ("too small to rank", "mixed"):
            points = [point("quick", 100), point("accurate", 900)]
            self.assertEqual(frontier.pareto(points, table({("quick", "accurate"): verdict}), 100.0),
                             ["quick", "accurate"], verdict)
        self.assertFalse(frontier.dominates("mixed", "faster"))
        self.assertFalse(frontier.dominates("too small to rank", "faster"))
        self.assertTrue(frontier.dominates("tie", "faster"))
        self.assertFalse(frontier.dominates("tie", "tie"))

    def test_speed_relation(self):
        self.assertEqual(frontier.speed_relation(100, 250, 100), "faster")
        self.assertEqual(frontier.speed_relation(100, 199, 100), "tie")
        self.assertEqual(frontier.speed_relation(5.0, 3.0, 1.0), "slower")


def clips_counts(errors_kb, errors_wh=None, clusters=30):
    errors_wh = errors_kb if errors_wh is None else errors_wh
    return {f"c{i}": {"cluster": f"k{i}", "provenance": "human-checked", "status": "ok", "stratum": "s",
                      "counts": {KB: [100, errors_kb, 0, 0], WH: [100, errors_wh, 0, 0]}} for i in range(clusters)}


def run(run_id, mode, engine, latency_value=None, bench_path=None, errors=None, model="Mac17,7", kind="dictation",
        weights=None, suite_sha="s" * 64, created="2026-12-14T10:00:00Z", max_clip_s=12.0, errors_wh=None, clusters=30,
        privacy="public", selection="sel"):
    if bench_path is None:
        bench_path = "dictation" if kind == "dictation" else "recording"
    return {"run_id": run_id, "mode": mode, "engine_id": engine, "canonical_engine": engine, "variant": None,
            "weights_sha256": weights or (engine + "-w" * 8), "denoise": None, "suite_id": "s-v1", "suite_kind": kind,
            "suite_sha256": suite_sha, "corpus_sha256": "c" * 64, "selection_sha256": selection, "clips_selected": clusters,
            "bench_path": bench_path, "timing_valid": True, "app_exit": 0, "privacy_tier": privacy, "created": created,
            "max_clip_s": max_clip_s, "device": {"model": model, "chip": "Apple M5 Max"},
            "_latency": latency_value, "_errors": errors, "_errors_wh": errors_wh, "_clusters": clusters}


def fake_scores(r):
    if r["mode"] == "latency":
        return {"timing": {"p95_ms": r["_latency"], "minutes_per_hour": r["_latency"]}}
    clips = clips_counts(r["_errors"], r["_errors_wh"], r["_clusters"])

    def overall(errs):
        return {"wer": float(errs), "mean_cluster_wer": float(errs), "clusters": r["_clusters"]}
    wh = r["_errors"] if r["_errors_wh"] is None else r["_errors_wh"]
    return {"suite_sha256": r["suite_sha256"], "clips_selected": r["_clusters"], "normalizers": {KB: "kb/1", WH: "wh/1"},
            "clips": clips, "groups": {"human-checked": {KB: {"overall": overall(r["_errors"])}, WH: {"overall": overall(wh)}}}}


def only(doc):
    (f,) = doc["frontiers"]
    return f


class BuildTests(unittest.TestCase):
    def test_joins_accuracy_with_timing_valid_latency_per_device(self):
        runs = [run("acc-a", "accuracy", "fast", errors=8), run("acc-b", "accuracy", "good", errors=4),
                run("acc-c", "accuracy", "untimed", errors=1),
                run("lat-a", "latency", "fast", 120.0), run("lat-b", "latency", "good", 400.0),
                dict(run("lat-b2", "latency", "good", 50.0), timing_valid=False)]
        doc = frontier.build(runs, fake_scores, draws=500, min_clusters=20)
        self.assertEqual(doc["schema"], "afterword.asr-bench.frontier/1")
        f = only(doc)
        self.assertEqual(f["latency_axis"], "ptt_p95_ms")
        self.assertEqual([p["canonical_engine"] for p in f["points"] if p["on_frontier"]], ["fast", "good"])
        self.assertEqual({p["canonical_engine"]: p["latency_run"] for p in f["points"]}, {"fast": "lat-a", "good": "lat-b"})
        self.assertTrue(f["unmatched"][0]["config"].startswith("untimed"))
        self.assertFalse(f["unranked_pairs"])

    def test_meeting_suites_use_minutes_per_hour_on_the_recording_path(self):
        runs = [run("acc-a", "accuracy", "e", errors=8, kind="meeting"),
                run("lat-dict", "latency", "e", 100.0, bench_path="dictation"),
                run("lat-rec", "latency", "e", 3.0, bench_path="recording")]
        f = only(frontier.build(runs, fake_scores, draws=100))
        self.assertEqual((f["latency_axis"], f["points"][0]["latency_run"]), ("minutes_per_hour", "lat-rec"))
        self.assertEqual(f["wer_metric"], "mean per-cluster WER")

    def test_push_to_talk_timing_only_from_dictation_runs_on_short_clips(self):
        # Fix 15: an auto- or recording-path run, or one over clips longer than 30 s, can't supply PTT p95.
        for bad in (dict(bench_path="auto"), dict(bench_path="recording"), dict(max_clip_s=45.0), dict(max_clip_s=None)):
            runs = [run("acc", "accuracy", "e", errors=8), run("lat", "latency", "e", 100.0, **bad)]
            doc = frontier.build(runs, fake_scores, draws=100)
            self.assertEqual(doc["frontiers"], [], bad)
            self.assertIn("e @", doc["accuracy_without_timing"][0])

    def test_latency_comes_from_one_shared_workload(self):
        # Fix 10: two configs timed on different clip sets must not be compared on speed.
        runs = [run("acc-a", "accuracy", "a", errors=8), run("acc-b", "accuracy", "b", errors=8),
                run("acc-c", "accuracy", "c", errors=8),
                run("lat-a", "latency", "a", 100.0, selection="w1"), run("lat-b", "latency", "b", 900.0, selection="w1"),
                run("lat-c", "latency", "c", 50.0, selection="w2")]
        f = only(frontier.build(runs, fake_scores, draws=100))
        self.assertEqual(f["latency_workload"]["selection_sha256"], "w1")
        self.assertEqual({p["canonical_engine"] for p in f["points"]}, {"a", "b"})
        self.assertIn("shared workload", f["unmatched"][0]["why"])

    def test_only_identical_suite_versions_are_compared_and_the_hash_is_reported(self):
        # Fix 9: same suite id, different suite SHA-256.
        runs = [run("acc-a", "accuracy", "a", errors=8, suite_sha="1" * 64),
                run("acc-b", "accuracy", "b", errors=2, suite_sha="2" * 64, created="2026-12-14T11:00:00Z"),
                run("acc-c", "accuracy", "c", errors=4, suite_sha="2" * 64, created="2026-12-14T11:00:00Z"),
                run("lat-a", "latency", "a", 100.0), run("lat-b", "latency", "b", 100.0), run("lat-c", "latency", "c", 100.0)]
        f = only(frontier.build(runs, fake_scores, draws=100))
        self.assertEqual(f["suite_sha256"], "2" * 64)
        self.assertEqual({p["canonical_engine"] for p in f["points"]}, {"b", "c"})
        self.assertEqual([x["run"] for x in f["left_out"]], ["acc-a"])

    def test_configs_are_identified_by_weights_not_display_name(self):
        # Fix 8: same engine name, different weights: two points, compared with each other correctly.
        runs = [run("acc-old", "accuracy", "e", errors=9, weights="a" * 64),
                run("acc-new", "accuracy", "e", errors=3, weights="b" * 64),
                run("lat-old", "latency", "e", 100.0, weights="a" * 64), run("lat-new", "latency", "e", 110.0, weights="b" * 64)]
        f = only(frontier.build(runs, fake_scores, draws=200))
        self.assertEqual(len(f["points"]), 2)
        self.assertEqual(len({p["id"] for p in f["points"]}), 2)
        on = [p for p in f["points"] if p["on_frontier"]]
        self.assertEqual([p["weights_sha256"] for p in on], ["b" * 64])

    def test_too_small_or_one_normalizer_loss_keeps_the_accurate_config(self):
        # Fix 7, end to end: few clusters, or a faster config that loses under one normalizer.
        few = [run("acc-q", "accuracy", "quick", errors=9, clusters=5), run("acc-s", "accuracy", "slow", errors=2, clusters=5),
               run("lat-q", "latency", "quick", 100.0), run("lat-s", "latency", "slow", 900.0)]
        f = only(frontier.build(few, fake_scores, draws=200))
        self.assertEqual(len(f["frontier"]), 2)
        self.assertTrue(f["unranked_pairs"])
        mixed = [run("acc-q", "accuracy", "quick", errors=5, errors_wh=9), run("acc-s", "accuracy", "slow", errors=5, errors_wh=5),
                 run("lat-q", "latency", "quick", 100.0), run("lat-s", "latency", "slow", 900.0)]
        self.assertEqual(len(only(frontier.build(mixed, fake_scores, draws=200))["frontier"]), 2)

    def test_runs_without_both_normalizers_are_left_out(self):
        def one_norm(r):
            scores = fake_scores(r)
            if r["mode"] == "accuracy" and r["run_id"] == "acc-b":
                del scores["normalizers"][WH]
            return scores
        runs = [run("acc-a", "accuracy", "a", errors=8), run("acc-b", "accuracy", "b", errors=2),
                run("lat-a", "latency", "a", 100.0), run("lat-b", "latency", "b", 100.0)]
        f = only(frontier.build(runs, one_norm, draws=100))
        self.assertEqual([p["canonical_engine"] for p in f["points"]], ["a"])
        self.assertIn("both normalizers", f["left_out"][0]["why"])

    def test_private_suites_are_left_out_everywhere_by_default(self):
        # Fix 17: including the list of untimed configurations.
        runs = [run("acc-a", "accuracy", "secret-engine", errors=8, privacy="private"),
                run("lat", "latency", "secret-engine", 100.0, privacy="private")]
        doc = frontier.build(runs, fake_scores, draws=100)
        self.assertEqual((doc["frontiers"], doc["accuracy_without_timing"]), ([], []))
        self.assertNotIn("secret-engine", frontier.render_markdown(doc))
        self.assertEqual(len(frontier.build(runs, fake_scores, draws=100, include_private=True)["frontiers"]), 1)

    def test_public_frontier_never_uses_private_timing(self):
        runs = [run("acc", "accuracy", "e", errors=5), run("lat-private", "latency", "e", 100.0, privacy="private")]
        doc = frontier.build(runs, fake_scores, draws=100, include_private=True)
        self.assertEqual(doc["frontiers"], [])
        self.assertTrue(doc["accuracy_without_timing"])
        runs.append(run("lat-public", "latency", "e", 120.0))
        doc = frontier.build(runs, fake_scores, draws=100, include_private=True)
        self.assertEqual(only(doc)["points"][0]["latency_run"], "lat-public")

    def test_private_timing_must_match_the_private_suite_version(self):
        acc = run("acc", "accuracy", "e", errors=5, privacy="private", suite_sha="a" * 64)
        other = run("lat-other", "latency", "e", 100.0, privacy="private", suite_sha="b" * 64)
        same = run("lat-same", "latency", "e", 100.0, privacy="private", suite_sha="a" * 64)
        self.assertEqual(frontier.build([acc, other], fake_scores, draws=100, include_private=True)["frontiers"], [])
        doc = frontier.build([acc, other, same], fake_scores, draws=100, include_private=True)
        self.assertEqual(only(doc)["points"][0]["latency_run"], "lat-same")

    def test_markdown_block_rewrite(self):
        text = f"intro\n{frontier.BEGIN}\nold\n{frontier.END}\nouter\n"
        self.assertEqual(frontier.rewrite_block(text, "new\n"), f"intro\n{frontier.BEGIN}\nnew\n{frontier.END}\nouter\n")
        with self.assertRaises(ValueError):
            frontier.rewrite_block("no markers", "x")
        doc = frontier.build([run("acc-a", "accuracy", "e", errors=8), run("lat", "latency", "e", 100.0)], fake_scores, draws=100)
        self.assertIn("| e @", frontier.render_markdown(doc))


if __name__ == "__main__":
    unittest.main()
