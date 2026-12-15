import tempfile
import unittest
from pathlib import Path

import run
from asrbench import ledger
from tests.helpers import row, suite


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


if __name__ == "__main__":
    unittest.main()
