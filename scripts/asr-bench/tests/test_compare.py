import contextlib
import io
import json
import tempfile
import unittest

import compare
from asrbench import ledger

NORMS = {"keyboard-bench": "kb/1", "whisper-en": "wh/1"}


def scores(clips, provenance="human-checked", normalizers=None, **extra):
    """clips = {id: (cluster, words, errors) or (cluster, words, errors, status)}."""
    out = {"suite_sha256": "s" * 64, "corpus_sha256": "c" * 64, "selection_sha256": "sel",
           "normalizers": dict(normalizers or NORMS), "groups": {provenance: {}}, "clips": {}}
    for cid, spec in clips.items():
        cluster, words, errors, status = (spec + ("ok",))[:4]
        out["clips"][cid] = {"cluster": cluster, "provenance": provenance, "status": status, "stratum": "s",
                             "counts": {n: [words, errors, 0, 0] for n in out["normalizers"]}}
    out.update(extra)
    return out


def uniform(errors, clusters=30):
    return {f"x{i}": (f"k{i}", 100, errors) for i in range(clusters)}


class LedgerCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.ledger = self.tmp.name
        self.minute = 0

    def tearDown(self):
        self.tmp.cleanup()

    def add(self, run_id, engine, suite, run_scores, mode="accuracy", kind="dictation", **extra):
        self.minute += 1
        run = {"schema": ledger.SCHEMA, "run_id": run_id, "created": f"2026-12-14T10:{self.minute:02d}:00Z", "mode": mode,
               "engine_arg": engine, "engine_id": engine, "canonical_engine": engine, "variant": None, "denoise": None,
               "suite_id": f"{suite}-v1", "suite_kind": kind, "suite_sha256": "s" * 64, "selection_sha256": "sel",
               "bench_path": "auto", "device": {"model": "Mac17,7"}, "app_exit": 0, "privacy_tier": "public"}
        run.update(extra)
        ledger.write_run(self.ledger, run, [], run_scores)
        return run_id

    def main(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            try:
                compare.main(["--ledger", self.ledger, "--draws", "300", *argv])
                code = 0
            except SystemExit as exit_:
                code = exit_.code
        return code, out.getvalue()


class GateCommandTests(LedgerCase):
    def test_a_run_the_app_crashed_in_is_never_the_latest(self):
        # scripts#1: a crashed incumbent run counts its missing clips as errors, so a worse challenger passed.
        self.add("good", "parakeet", "clean", scores(uniform(4)))
        self.add("crashed", "parakeet", "clean", scores(uniform(90)), app_exit=134)
        runs = ledger.list_runs(self.ledger)
        self.assertEqual(compare.load_run(self.ledger, "parakeet@clean", runs)["run_id"], "good")
        self.assertEqual(compare.load_run(self.ledger, "crashed", runs)["run_id"], "crashed", "by id it still loads")

    def test_the_documented_gate_command_loads_its_one_challenger(self):
        # Fix 1: --challenger was parsed as a list, so the gate couldn't load it.
        for engine, errors in (("parakeet", 10), ("cohere", 5)):
            self.add(f"{engine}-noisy", engine, "noisy", scores(uniform(errors)), kind="meeting")
            self.add(f"{engine}-clean", engine, "clean", scores(uniform(4)))
        self.add("cohere-silence", "cohere", "silence", scores({}, provenance="script",
                                                                nonspeech={"silence": {"clips": 3, "clips_with_text": 0}}))
        self.add("cohere-ptt", "cohere", "keyboard", {"timing": {"p95_ms": 210.0}}, mode="latency", timing_valid=True,
                 bench_path="dictation", max_clip_s=12.0)
        code, out = self.main("gate", "--incumbent", "parakeet", "--challenger", "cohere", "--noisy", "noisy",
                              "--clean", "clean", "--silence", "silence", "--device", "Mac17,7")
        report = json.loads(out)
        self.assertEqual((code, report["challenger"], report["ptt_latency_run"]), (0, "cohere", "cohere-ptt"))
        self.assertTrue(report["pass"])
        self.assertEqual(report["per_normalizer"]["whisper-en"]["noisy_metric"], "mean per-cluster WER")
        code, _ = self.main("gate", "--incumbent", "parakeet", "--challenger", "cohere", "--challenger", "parakeet",
                            "--noisy", "noisy", "--clean", "clean", "--silence", "silence", "--device", "Mac17,7")
        self.assertEqual(code, "gate takes exactly one --challenger")

    def test_gate_ignores_latency_that_isnt_push_to_talk(self):
        # Fix 15: an auto-path latency run can't supply the push-to-talk p95.
        for engine in ("parakeet", "cohere"):
            self.add(f"{engine}-noisy", engine, "noisy", scores(uniform(10 if engine == "parakeet" else 5)), kind="meeting")
            self.add(f"{engine}-clean", engine, "clean", scores(uniform(4)))
        self.add("cohere-silence", "cohere", "silence", scores({}, provenance="script",
                                                                nonspeech={"silence": {"clips": 3, "clips_with_text": 0}}))
        self.add("cohere-auto", "cohere", "keyboard", {"timing": {"p95_ms": 90.0}}, mode="latency", timing_valid=True,
                 bench_path="auto", max_clip_s=12.0)
        code, out = self.main("gate", "--incumbent", "parakeet", "--challenger", "cohere", "--noisy", "noisy",
                              "--clean", "clean", "--silence", "silence", "--device", "Mac17,7")
        report = json.loads(out)
        self.assertEqual((code, report["ptt_latency_run"]), (1, None))
        self.assertFalse(report["per_normalizer"]["keyboard-bench"]["checks"]["ptt_latency"]["pass"])


class CompareTests(LedgerCase):
    def test_family_excluded_clips_cannot_manufacture_a_win(self):
        # Fix 2: the challenger is excluded from each cluster's hard clip (its family made that reference); paired
        # on shared clips, the two engines are identical, so it's a tie, not a win.
        hard = {f"h{i}": (f"k{i}", 100, 60) for i in range(30)}
        easy = {f"e{i}": (f"k{i}", 100, 10) for i in range(30)}
        excluded = {cid: spec + ("excluded",) for cid, spec in hard.items()}
        self.add("inc", "parakeet", "mix", scores({**hard, **easy}))
        self.add("chal", "whisper", "mix", scores({**excluded, **easy}))
        code, out = self.main("--incumbent", "inc", "--challenger", "chal", "--metric", "corpus")
        self.assertEqual(code, 0)
        self.assertIn("under both normalizers (corpus WER), whisper (chal): tie", out)
        self.assertIn("(30 shared clips, 30 clusters)", out)

    def test_each_verdict_names_its_metric_and_shows_the_other(self):
        # Fix 4 (reporting): mean per-cluster WER stays primary for meetings; corpus WER is shown beside it.
        self.add("inc", "parakeet", "meet", scores(uniform(10)), kind="meeting")
        self.add("chal", "cohere", "meet", scores(uniform(5)), kind="meeting")
        code, out = self.main("--incumbent", "inc", "--challenger", "chal")
        self.assertEqual(code, 0)
        self.assertIn("verdicts by mean per-cluster WER", out)
        self.assertIn("mean per-cluster WER (verdict): 10.0 -> 5.0", out)
        self.assertIn("corpus WER (context): 10.0 -> 5.0", out)
        result = compare.compare(compare.load_run(self.ledger, "inc"), [compare.load_run(self.ledger, "chal")], "cluster", 200)
        entry = result["human-checked"]["keyboard-bench"]["chal"]
        self.assertEqual((entry["metric"], entry["secondary"]["metric"]), ("cluster", "corpus"))

    def test_runs_need_both_normalizers_with_identical_versions(self):
        # Fix 3: a clear error, never a KeyError or an "under both" claim from one normalizer.
        self.add("inc", "parakeet", "s", scores(uniform(10)))
        self.add("one", "cohere", "s", scores(uniform(5), normalizers={"keyboard-bench": "kb/1"}))
        self.add("newer", "cohere", "s", scores(uniform(5), normalizers={"keyboard-bench": "kb/1", "whisper-en": "wh/2"}))
        code, _ = self.main("--incumbent", "inc", "--challenger", "one")
        self.assertRegex(code, "can't compare: .*without whisper-en")
        code, _ = self.main("--incumbent", "inc", "--challenger", "newer")
        self.assertRegex(code, "can't compare: .*different normalizer versions")

    def test_different_corpus_versions_are_refused(self):
        # Fix 11: a cluster or reference edit changes corpus_sha256; such runs didn't score the same clips.
        self.add("inc", "parakeet", "s", scores(uniform(10)))
        self.add("chal", "cohere", "s", dict(scores(uniform(5)), corpus_sha256="d" * 64))
        code, _ = self.main("--incumbent", "inc", "--challenger", "chal")
        self.assertIn("differ in corpus_sha256", code)


if __name__ == "__main__":
    unittest.main()
