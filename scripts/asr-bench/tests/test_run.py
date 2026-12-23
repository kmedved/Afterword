import argparse
import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import run
from asrbench import drafting, ledger
from asrbench.util import read_jsonl
from corpora import common
from tests.helpers import normalizers, row, suite


class OptionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.outside = Path(self.tmp.name) / "ledger"

    def tearDown(self):
        self.tmp.cleanup()

    def test_latency_defaults_to_the_dictation_path(self):
        # Fix 15: push-to-talk timing comes from the dictation path; meetings and long-form use recording.
        dictation, meeting = suite([row("a", "x")]), suite([row("a", "x")], kind="meeting")
        self.assertEqual(run.default_bench_path(dictation, "latency"), "dictation")
        self.assertEqual(run.default_bench_path(dictation, "accuracy"), "auto")
        self.assertEqual(run.default_bench_path(meeting, "latency"), "recording")
        self.assertEqual(run.default_bench_path(suite([row("a", "x")], kind="long-form"), "accuracy"), "recording")

    def test_push_to_talk_timing_leaves_out_clips_it_cannot_use(self):
        # scripts#2: the documented latency command kept 42 s and 82 s clips, so no gate could use its run.
        s = suite([row("short", "x", dur=5.0), row("long", "y", dur=42.0)])
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(run.select(s, max_clip_s=ledger.PTT_MAX_CLIP_S), ["short"])
        self.assertIn("leaving out 1 clips", out.getvalue())
        self.assertEqual(run.select(s), ["short", "long"])
        self.assertEqual(run.select(s, clip_ids=["long"], max_clip_s=30.0), ["long"], "asked for by id")

    def test_denoise_and_diarize_need_the_recording_path(self):
        # Fix 15: never record a stage as on when that path doesn't run it.
        run.check_options("recording", True, True, self.outside)
        for path in ("auto", "dictation"):
            for flags in ((True, False), (False, True)):
                with self.assertRaisesRegex(SystemExit, "recording path"):
                    run.check_options(path, *flags, self.outside)
        run.check_options("dictation", False, False, self.outside)

    def test_refuses_a_ledger_inside_the_checkout(self):
        # Fix 17: --ledger anywhere under a work tree (a .git folder, or a worktree's .git file) is refused.
        (Path(self.tmp.name) / "repo").mkdir()
        (Path(self.tmp.name) / "repo/.git").write_text("gitdir: /elsewhere\n")
        inside = Path(self.tmp.name) / "repo/results/ledger"
        with self.assertRaisesRegex(SystemExit, "inside a git checkout"):
            run.check_options("auto", False, False, inside)
        self.assertFalse(inside.exists())

    def test_stage_identity_carries_the_model_hash(self):
        # Fix 12: LocalVQE / speaker identification models are part of the accuracy key when on.
        models = Path(self.tmp.name) / "Denoiser"
        models.mkdir()
        (models / "w.bin").write_bytes(b"v1")
        hasher = ledger.WeightsHasher(self.outside)
        described = {"denoise": {"quality": "v1.3", "model_dir": str(models)}}
        first = run.stage_identity(described, "denoise", hasher)
        self.assertEqual(first["quality"], "v1.3")
        self.assertRegex(first["model_sha256"], "^[0-9a-f]{64}$")
        self.assertIsNone(run.stage_identity(described, "diarize", hasher))
        (models / "w.bin").write_bytes(b"v2 weights")
        second = run.stage_identity(described, "denoise", ledger.WeightsHasher(self.outside))
        self.assertNotEqual(first["model_sha256"], second["model_sha256"])
        key = ["e", None, "w", "s", "sel", ["kb/1", "wh/1"], "recording"]
        self.assertNotEqual(ledger.accuracy_cache_key(*key, first, None, "c"), ledger.accuracy_cache_key(*key, second, None, "c"))


# Stands in for the app's --bench-describe and --verify-asr-bench: every clip is heard as the engine's name.
APP = """#!%s -I
import json, sys
args = sys.argv
engine, out = args[args.index("--bench-engine") + 1], args[args.index("--json-out") + 1]
with open(out, "w") as f:
    if "--bench-describe" in args:
        json.dump({"engine_id": engine, "variant": None, "model_dir": None}, f)
    else:
        for line in open(args[args.index("--verify-asr-bench") + 1]):
            f.write(json.dumps({"id": json.loads(line)["id"], "hyp": engine, "proc_s": 0.1, "dur": 5.0}) + "\\n")
""" % sys.executable


class ScoringFailureTests(unittest.TestCase):
    def test_a_scoring_error_keeps_the_rows_and_the_next_engine_runs(self):
        with tempfile.TemporaryDirectory() as tmp:
            app, scratch, target = Path(tmp) / "app", Path(tmp) / "scratch", Path(tmp) / "ledger"
            app.write_text(APP)
            app.chmod(0o755)
            scratch.mkdir()
            s = suite([row("a", "good"), row("b", "good")])
            args = argparse.Namespace(app=str(app), engine=["bad", "good"], suite="test-suite", ledger=str(target), mode="accuracy",
                                      denoise=False, diarize=False, force=False, require_idle=False, repeats=1, label="",
                                      cohere_models_root=None, no_meeteval=True)
            norms = normalizers()
            normalize = norms["keyboard-bench"].normalize_many

            def failing(texts):
                if "bad" in texts:
                    raise ValueError("can't normalize")
                return normalize(texts)

            printed = io.StringIO()
            with (mock.patch.object(norms["keyboard-bench"], "normalize_many", failing),
                  mock.patch.object(ledger, "snapshot", return_value=None), contextlib.redirect_stdout(printed)):
                status = run.run_engines(args, s, None, ["a", "b"], "sel", "auto", 5.0, norms, scratch)
            self.assertEqual(status, 1)
            self.assertEqual([r["engine_arg"] for r in ledger.list_runs(target)], ["good"], "an unscored run is never a run")
            (unscored,) = (p.parent for p in (target / "runs").glob("*/unscored.json"))
            self.assertEqual([(r["id"], r["hyp"]) for r in read_jsonl(unscored / "rows.jsonl")], [("a", "bad"), ("b", "bad")])
            info = json.loads((unscored / "unscored.json").read_text())
            self.assertEqual((info["engine_arg"], info["selection"]), ("bad", ["a", "b"]))
            self.assertIn("can't normalize", info["error"])
            self.assertIn("FAILED bad: scoring raised ValueError", printed.getvalue())
            self.assertIn(str(unscored), printed.getvalue())


class AppCommandTests(unittest.TestCase):
    def test_every_app_run_opens_the_demo_library(self):
        # Without --seed-demo the app opens the owner's real library.
        args = argparse.Namespace(app="app", cohere_models_root=None, denoise=False, diarize=False, repeats=1)
        self.assertIn("--seed-demo", run.app_command(args, "parakeet", "m", "o", "auto"))
        self.assertIn("--seed-demo", drafting._base("app", "parakeet", "m", "o", None, "/scratch"))
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(common, "WORK", Path(tmp)), \
                mock.patch.object(common, "sha256_file", return_value="0" * 64), \
                mock.patch.object(common.subprocess, "run", return_value=mock.Mock(returncode=1, stdout="")) as launched:
            with self.assertRaises(common.PrepError):
                common.encode_clips([("a", Path(tmp) / "a.wav", Path(tmp) / "a.aac")], app="app")
        self.assertIn("--seed-demo", launched.call_args.args[0])


if __name__ == "__main__":
    unittest.main()
