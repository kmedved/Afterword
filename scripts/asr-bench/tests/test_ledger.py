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
            "git_sha": "abc", "git_dirty": False, "app_binary_sha256": "f" * 64, "engine_id": "cohere", "variant": "cohere-2.0",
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


class CacheKeyTests(unittest.TestCase):
    def test_key_changes_with_every_field(self):
        args = ["cohere", "cohere-2.0", "w", "s", "sel", ["kb/1", "wh/1"], "auto", False, False]
        base = ledger.accuracy_cache_key(*args)
        self.assertEqual(base, ledger.accuracy_cache_key(*(args[:5] + [["wh/1", "kb/1"]] + args[6:])))
        for index, value in enumerate(["parakeet", "cohere-2.0-nano", "w2", "s2", "sel2", ["kb/2", "wh/1"], "recording", True, True]):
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
            for field in ("git_sha", "git_dirty", "app_binary_sha256", "engine_id", "variant", "backend", "weights_sha256",
                          "bench_path", "device", "suite_id", "suite_sha256", "normalizers", "mode"):
                self.assertIn(field, runs[0])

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
