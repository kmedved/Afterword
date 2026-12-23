import json
import os
import stat
import tempfile
import unittest
from pathlib import Path

from asrbench import ledger

GOOD = {"gpu_busy_pct": 2.0, "pmset_therm": "nominal", "power_source": "AC Power"}
GOOD_APP = {"thermal_pre": "nominal", "thermal_post": "nominal", "swift_optimization": "optimized"}


def run_record(run_id="r1", created="2026-12-14T10:00:00Z", **extra):
    base = {"schema": ledger.SCHEMA, "run_id": run_id, "created": created, "mode": "accuracy", "accuracy_cache_key": "k",
            "scripts_git_sha": "abc", "scripts_git_dirty": False, "app_binary_sha256": "f" * 64, "engine_id": "cohere", "variant": "cohere-2.0",
            "backend": "metal4", "weights_sha256": "w" * 64, "bench_path": "auto", "device": {"model": "Mac17,7"},
            "suite_id": "s", "suite_sha256": "s" * 64, "normalizers": {"keyboard-bench": "kb/1"}}
    base.update(extra)
    return base


class TimingGateTests(unittest.TestCase):
    def test_clean_run_is_timing_valid(self):
        self.assertEqual(ledger.timing_problems(GOOD, GOOD, GOOD_APP), [])

    def test_each_condition_invalidates_timing(self):
        cases = [
            (dict(GOOD, gpu_busy_pct=10.5), GOOD, GOOD_APP, "GPU 10.5% busy pre-run"),
            (GOOD, dict(GOOD, gpu_busy_pct=40.0), GOOD_APP, "busy post-run"),
            (GOOD, GOOD, dict(GOOD_APP, thermal_post="fair"), "app thermal post fair"),
            (dict(GOOD, pmset_therm="throttled"), GOOD, GOOD_APP, "pmset thermal throttled pre-run"),
            (dict(GOOD, power_source="Battery Power"), GOOD, GOOD_APP, "on Battery Power pre-run"),
            (GOOD, GOOD, dict(GOOD_APP, swift_optimization="-Onone"), "build not optimized"),
            (GOOD, GOOD, {}, "build not optimized"),
            (dict(GOOD, gpu_busy_pct=None), GOOD, GOOD_APP, "GPU None% busy"),
        ]
        for pre, post, app, expected in cases:
            problems = ledger.timing_problems(pre, post, app)
            self.assertTrue(any(expected in p for p in problems), (expected, problems))

    def test_ten_percent_is_still_idle(self):
        self.assertEqual(ledger.timing_problems(dict(GOOD, gpu_busy_pct=10.0), GOOD, GOOD_APP), [])

    def test_require_idle_checks_only_the_pre_snapshot(self):
        self.assertEqual(ledger.idle_problems(GOOD), [])
        self.assertTrue(ledger.idle_problems(dict(GOOD, gpu_busy_pct=55.0)))
        self.assertTrue(ledger.idle_problems(dict(GOOD, power_source="Battery Power")))

    def test_parsers(self):
        self.assertEqual(ledger.parse_pmset_therm("Note: No thermal warning level has been recorded\n"
                                                  "Note: No performance warning level has been recorded\n"), "nominal")
        self.assertEqual(ledger.parse_pmset_therm("CPU_Speed_Limit = 70\n"), "throttled")
        self.assertEqual(ledger.parse_pmset_therm("Thermal warning level set to 2.\n"), "warning")
        self.assertEqual(ledger.parse_pmset_therm(""), "unknown")
        self.assertEqual(ledger.parse_power_source("Now drawing from 'AC Power'\n"), "AC Power")
        self.assertEqual(ledger.parse_power_source("Now drawing from 'Battery Power'\n -InternalBattery-0"), "Battery Power")

    def test_gpu_sampling_drops_the_first_stale_read(self):
        reads = iter(['"Device Utilization %"=97', '"Device Utilization %"=3', '"Device Utilization %"=5'])
        values = ledger.gpu_busy_samples(samples=2, interval=0, run=lambda cmd: next(reads))
        self.assertEqual(values, [3.0, 5.0])


class LatencyRunTests(unittest.TestCase):
    def test_failed_clips_make_timing_invalid(self):
        # Fix 10.
        self.assertEqual(ledger.timing_problems(GOOD, GOOD, GOOD_APP, failed_clips=2), ["2 clips failed"])

    def test_push_to_talk_timing_needs_the_dictation_path_and_short_clips(self):
        # Fix 15.
        good = {"mode": "latency", "timing_valid": True, "bench_path": "dictation", "max_clip_s": 30.0}
        self.assertTrue(ledger.is_ptt_latency_run(good))
        for bad in ({"bench_path": "auto"}, {"bench_path": "recording"}, {"max_clip_s": 30.5}, {"max_clip_s": None},
                    {"timing_valid": False}, {"mode": "accuracy"}):
            self.assertFalse(ledger.is_ptt_latency_run(dict(good, **bad)), bad)


class CacheKeyTests(unittest.TestCase):
    def test_key_changes_with_every_field(self):
        # Fix 11/12: the corpus hash (clusters, strata) and each stage's model identity are part of the key.
        args = ["cohere", "cohere-2.0", "w", "s", "sel", ["kb/1", "wh/1"], "auto", None, None, "c"]
        base = ledger.accuracy_cache_key(*args)
        self.assertEqual(base, ledger.accuracy_cache_key(*(args[:5] + [["wh/1", "kb/1"]] + args[6:])))
        vqe = {"quality": "v1.3", "model_dir": "/m/Denoiser", "model_sha256": "1" * 64}
        self.assertNotEqual(ledger.accuracy_cache_key(*(args[:7] + [vqe, None, "c"])),
                            ledger.accuracy_cache_key(*(args[:7] + [dict(vqe, model_sha256="2" * 64), None, "c"])))
        for index, value in enumerate(["parakeet", "cohere-2.0-nano", "w2", "s2", "sel2", ["kb/2", "wh/1"], "recording",
                                       vqe, {"model_sha256": "3" * 64}, "c2"]):
            changed = list(args)
            changed[index] = value
            self.assertNotEqual(base, ledger.accuracy_cache_key(*changed), index)


class LedgerTests(unittest.TestCase):
    def test_write_is_append_only_and_read_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = ledger.write_run(tmp, run_record(), [{"id": "a", "hyp": "x"}], {"schema": "s"}, "log")
            self.assertEqual(folder.name, "20261214T100000Z_r1")
            for name in ("run.json", "rows.jsonl", "scores.json", "app.log"):
                self.assertFalse(os.stat(folder / name).st_mode & stat.S_IWUSR, name)
            with self.assertRaises(FileExistsError):
                ledger.write_run(tmp, run_record(), [], {}, "")
            runs = ledger.list_runs(tmp)
            self.assertEqual([r["run_id"] for r in runs], ["r1"])
            self.assertEqual(runs[0]["_dir"], str(folder))
            for field in ("scripts_git_sha", "scripts_git_dirty", "app_binary_sha256", "engine_id", "variant", "backend",
                          "weights_sha256", "bench_path", "device", "suite_id", "suite_sha256", "normalizers", "mode"):
                self.assertIn(field, runs[0])

    def test_the_scripts_commit_is_read_under_its_old_name_too(self):
        self.assertEqual(set(ledger.git_state(".")), {"scripts_git_sha", "scripts_git_dirty"})
        self.assertEqual(ledger.scripts_commit(run_record()), "abc")
        self.assertEqual(ledger.scripts_commit({"git_sha": "old"}), "old")

    def test_interrupted_runs_are_ignored_and_cache_finds_latest(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "runs/20261214T090000Z_dead").mkdir(parents=True)
            ledger.write_run(tmp, run_record("r1", "2026-12-14T10:00:00Z"), [], {})
            ledger.write_run(tmp, run_record("r2", "2026-12-14T11:00:00Z"), [], {})
            ledger.write_run(tmp, run_record("r3", "2026-12-14T12:00:00Z", mode="latency"), [], {})
            self.assertEqual([r["run_id"] for r in ledger.list_runs(tmp)], ["r1", "r2", "r3"])
            self.assertEqual(ledger.find_cached(tmp, "k")["run_id"], "r2")
            self.assertIsNone(ledger.find_cached(tmp, "other"))
            ledger.write_run(tmp, run_record("r4", "2026-12-14T13:00:00Z", app_exit=1), [], {})
            self.assertEqual(ledger.find_cached(tmp, "k")["run_id"], "r2")

    def test_run_json_is_written_atomically(self):
        # Fix 13: run.json goes in by rename, so a reader never sees half of it, and no temp file is left.
        with tempfile.TemporaryDirectory() as tmp:
            folder = ledger.write_run(tmp, run_record(), [], {})
            self.assertEqual(sorted(p.name for p in folder.iterdir()), ["app.log", "rows.jsonl", "run.json", "scores.json"])
            self.assertEqual(json.loads((folder / "run.json").read_text())["run_id"], "r1")

    def test_an_unreadable_run_json_is_skipped_with_a_warning(self):
        # Fix 13.
        import contextlib
        import io
        with tempfile.TemporaryDirectory() as tmp:
            ledger.write_run(tmp, run_record("r1"), [], {})
            for name, text in (("20261214T090000Z_bad", "{not json"), ("20261214T091000Z_list", "[]")):
                (Path(tmp) / "runs" / name).mkdir()
                (Path(tmp) / "runs" / name / "run.json").write_text(text)
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                runs = ledger.list_runs(tmp)
            self.assertEqual([r["run_id"] for r in runs], ["r1"])
            self.assertIn("20261214T090000Z_bad", err.getvalue())
            self.assertIn("20261214T091000Z_list", err.getvalue())

    def test_refuses_a_ledger_inside_a_git_checkout(self):
        # Fix 17.
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "repo/.git").mkdir(parents=True)
            inside = Path(tmp) / "repo/sub/ledger"
            self.assertTrue(ledger.inside_git_checkout(inside))
            self.assertFalse(ledger.inside_git_checkout(Path(tmp) / "elsewhere"))
            with self.assertRaisesRegex(ValueError, "git checkout"):
                ledger.write_run(inside, run_record(), [], {})
            self.assertFalse(inside.exists())

    def test_weights_hash_is_stable_and_cached(self):
        with tempfile.TemporaryDirectory() as tmp:
            model = Path(tmp) / "model"
            (model / "sub").mkdir(parents=True)
            (model / "a.bin").write_bytes(b"1")
            (model / "sub/b.bin").write_bytes(b"2")
            (model / ".DS_Store").write_bytes(b"ignored")
            first = ledger.WeightsHasher(Path(tmp) / "ledger").digest(model)
            self.assertRegex(first, "^[0-9a-f]{64}$")
            cache = json.loads((Path(tmp) / "ledger/cache/weights-sha256.json").read_text())
            self.assertEqual(list(cache.values()), [first])
            self.assertEqual(ledger.WeightsHasher(Path(tmp) / "ledger").digest(model), first)
            (model / "a.bin").write_bytes(b"33")
            self.assertNotEqual(ledger.WeightsHasher(Path(tmp) / "ledger").digest(model), first)
            self.assertIsNone(ledger.WeightsHasher(Path(tmp) / "ledger").digest(Path(tmp) / "missing"))


if __name__ == "__main__":
    unittest.main()
