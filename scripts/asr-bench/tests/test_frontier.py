import unittest

import frontier


def point(name, latency):
    return {"config": name, "latency": latency}


def table(relations):
    """relation(a, b) from {(a, b): verdict}, filling the mirror image."""
    flip = {"better": "worse", "worse": "better", "tie": "tie"}

    def relation(a, b):
        if (a["config"], b["config"]) in relations:
            return relations[(a["config"], b["config"])]
        return flip[relations[(b["config"], a["config"])]]
    return relation


class ParetoTests(unittest.TestCase):
    def test_classic_frontier(self):
        points = [point("fast-rough", 100), point("slow-good", 900), point("slow-rough", 1000)]
        relation = table({("slow-good", "fast-rough"): "better", ("slow-rough", "fast-rough"): "tie",
                          ("slow-good", "slow-rough"): "better"})
        self.assertEqual(frontier.pareto(points, relation, 100.0), ["fast-rough", "slow-good"])
        self.assertEqual(points[2]["dominated_by"], ["fast-rough", "slow-good"])

    def test_speed_tie_lets_accuracy_decide(self):
        points = [point("a", 200), point("b", 280)]
        relation = table({("b", "a"): "better"})
        self.assertEqual(frontier.pareto(points, relation, 100.0), ["b"])
        self.assertEqual(frontier.pareto([point("a", 200), point("b", 301)], relation, 100.0), ["a", "b"])

    def test_statistical_tie_lets_speed_decide(self):
        points = [point("quick", 100), point("slow", 500)]
        self.assertEqual(frontier.pareto(points, table({("slow", "quick"): "tie"}), 100.0), ["quick"])

    def test_full_tie_keeps_both_and_lists_the_tie(self):
        points = [point("a", 100), point("b", 150)]
        self.assertEqual(frontier.pareto(points, table({("a", "b"): "tie"}), 100.0), ["a", "b"])
        self.assertEqual(points[0]["ties"], ["b"])

    def test_mixed_normalizer_verdicts_never_dominate(self):
        points = [point("a", 100), point("b", 120)]
        self.assertEqual(frontier.pareto(points, lambda a, b: "mixed", 100.0), ["a", "b"])

    def test_speed_relation(self):
        self.assertEqual(frontier.speed_relation(100, 250, 100), "faster")
        self.assertEqual(frontier.speed_relation(100, 199, 100), "tie")
        self.assertEqual(frontier.speed_relation(5.0, 3.0, 1.0), "slower")


def run(run_id, mode, engine, latency_value=None, bench_path="auto", wer_errors=None, model="Mac17,7", kind="dictation"):
    return {"run_id": run_id, "mode": mode, "engine_id": engine, "canonical_engine": engine, "variant": None,
            "weights_sha256": engine + "-w", "denoise": None, "suite_id": "s-v1", "suite_kind": kind, "selection_sha256": "sel",
            "clips_selected": 30, "bench_path": bench_path, "timing_valid": True, "app_exit": 0, "privacy_tier": "public",
            "device": {"model": model, "chip": "Apple M5 Max"}, "_latency": latency_value, "_errors": wer_errors}


def fake_scores(r):
    if r["mode"] == "latency":
        return {"timing": {"p95_ms": r["_latency"], "minutes_per_hour": r["_latency"]}}
    clips = {f"c{i}": {"cluster": f"k{i}", "provenance": "human-checked", "status": "ok", "stratum": "s",
                       "counts": {"kb": [100, r["_errors"], 0, 0], "wh": [100, r["_errors"], 0, 0]}} for i in range(30)}
    overall = {"wer": float(r["_errors"]), "mean_cluster_wer": float(r["_errors"]), "clusters": 30}
    return {"suite_sha256": "x", "clips_selected": 30, "normalizers": {"kb": "kb/1", "wh": "wh/1"}, "clips": clips,
            "groups": {"human-checked": {"kb": {"overall": overall}, "wh": {"overall": overall}}}}


class BuildTests(unittest.TestCase):
    def test_joins_accuracy_with_timing_valid_latency_per_device(self):
        runs = [run("acc-a", "accuracy", "fast", wer_errors=8), run("acc-b", "accuracy", "good", wer_errors=4),
                run("acc-c", "accuracy", "untimed", wer_errors=1),
                run("lat-a", "latency", "fast", 120.0), run("lat-b", "latency", "good", 400.0),
                dict(run("lat-b2", "latency", "good", 50.0), timing_valid=False),
                run("lat-b3", "latency", "good", 60.0, bench_path="recording")]
        doc = frontier.build(runs, fake_scores, draws=500, min_clusters=20)
        self.assertEqual(doc["schema"], "afterword.asr-bench.frontier/1")
        (f,) = doc["frontiers"]
        self.assertEqual(f["latency_axis"], "ptt_p95_ms")
        self.assertEqual(f["frontier"], ["fast", "good"])
        self.assertEqual({p["config"]: p["latency_run"] for p in f["points"]}, {"fast": "lat-a", "good": "lat-b"})
        self.assertEqual(f["unmatched"][0]["config"], "untimed")
        self.assertEqual(f["basis"], "bootstrap")

    def test_meeting_suites_use_minutes_per_hour_on_the_recording_path(self):
        runs = [run("acc-a", "accuracy", "e", wer_errors=8, kind="meeting"),
                run("lat-dict", "latency", "e", 100.0), run("lat-rec", "latency", "e", 3.0, bench_path="recording")]
        (f,) = frontier.build(runs, fake_scores, draws=100)["frontiers"]
        self.assertEqual((f["latency_axis"], f["points"][0]["latency_run"]), ("minutes_per_hour", "lat-rec"))
        self.assertEqual(f["wer_metric"], "mean per-cluster WER")

    def test_private_suites_are_left_out_on_request(self):
        runs = [dict(run("acc-a", "accuracy", "e", wer_errors=8), privacy_tier="private"), run("lat", "latency", "e", 100.0)]
        self.assertEqual(frontier.build(runs, fake_scores, draws=100, include_private=False)["frontiers"], [])
        self.assertEqual(len(frontier.build(runs, fake_scores, draws=100)["frontiers"]), 1)

    def test_markdown_block_rewrite(self):
        text = f"intro\n{frontier.BEGIN}\nold\n{frontier.END}\nouter\n"
        self.assertEqual(frontier.rewrite_block(text, "new\n"), f"intro\n{frontier.BEGIN}\nnew\n{frontier.END}\nouter\n")
        with self.assertRaises(ValueError):
            frontier.rewrite_block("no markers", "x")
        doc = frontier.build([run("acc-a", "accuracy", "e", wer_errors=8), run("lat", "latency", "e", 100.0)], fake_scores, draws=100)
        self.assertIn("| e |", frontier.render_markdown(doc))


if __name__ == "__main__":
    unittest.main()
