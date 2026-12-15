"""Private gold set: the private suite (tier, rows, provenance separation, clusters), its scoring, and the
bench's private-suite filtering."""

import json
import os
import shutil
import unittest
from pathlib import Path
from unittest import mock

import frontier
import run
import score
from asrbench import scoring, textnorm
from asrbench import vault as V
from asrbench.suite import UNSURE_TOKEN, Suite
from tests import vault_fixtures as fx
from tests.helpers import normalizers, row, suite
from tests.test_frontier import fake_scores
from tests.test_frontier import run as frontier_run
from tests.test_vault_label import DRAFT
from tests.test_vault_sampler import SALT, AudioFixtures

SPAN_ANSWERS = [{"text": "so we met on"}, {"choice": "option", "option": 0}, {"text": "at nine"}, {"choice": "option", "option": 1}]


def labeled(test, recordings=3, per_recording=1):
    for _ in range(recordings):
        fx.add_recording(test.library, test.middle)
    v = V.Vault(test.tmp / "vault", test.library, salt=SALT, exclude=False)
    v.sample(excerpt_s=10, per_recording=per_recording, min_active=0.5)
    for meta in v.excerpts():
        v.write(meta["excerpt_id"], "draft.json", DRAFT)
        v.write(meta["excerpt_id"], "draft-meta.json", {"families": ["cohere", "parakeet", "whisper"]})
    v.assign_audit()
    return v


class SuiteBuildTests(AudioFixtures, unittest.TestCase):
    def test_private_suite_has_only_labeled_visible_excerpts(self):
        v = labeled(self, recordings=4)
        metas = v.excerpts()
        audit_meta = next(m for m in metas if m["audit"])
        span_metas = [m for m in metas if not m["audit"]]
        self.assertEqual(v.build_suite(), {"clips": 0, "removed": False})
        v.save_scratch_reference(audit_meta["excerpt_id"], "so we met in [?] at nine", "owner", 30)
        for meta in span_metas[:2]:
            v.save_span_reference(meta["excerpt_id"], SPAN_ANSWERS, "owner", 10)
        summary = v.build_suite()
        self.assertEqual((summary["clips"], summary["provenance"]), (3, {"human-checked": 2, "human-transcribed": 1}))
        loaded = Suite.load(v.suite_dir, verify_audio=True)
        meta = loaded.meta
        self.assertEqual((meta["suite_id"], meta["version"], meta["privacy_tier"], meta["kind"], meta["vault"]),
                         ("private-gold", 1, "private", "long-form", True))
        self.assertIn("agreement bias", meta["provenance_notes"]["human-checked"])
        self.assertIn("unbiased check", meta["provenance_notes"]["human-transcribed"])
        rows = {r["id"]: r for r in loaded.rows}
        self.assertNotIn(span_metas[2]["excerpt_id"], rows, "unlabeled excerpts stay out")
        audit_row = rows[audit_meta["excerpt_id"]]
        self.assertEqual((audit_row["ref_provenance"], audit_row["label_method"]), ("human-transcribed", "from-scratch"))
        self.assertNotIn("ref_seed_families", audit_row)
        span_row = rows[span_metas[0]["excerpt_id"]]
        self.assertEqual(span_row["ref_seed_families"], ["cohere", "parakeet", "whisper"])
        self.assertEqual((span_row["cluster_id"], span_row["stratum"]), (span_metas[0]["cluster_id"], "appleWatch/justPressRecord"))
        self.assertNotIn("ref_produced_by", span_row, "seed families aren't excluded (the note covers the bias)")
        audio = v.suite_dir / span_row["audio"]
        self.assertEqual(os.stat(audio).st_ino, os.stat(v.excerpt_dir(span_row["id"]) / "audio.wav").st_ino)
        # An unchanged rebuild leaves the suite exactly as it was.
        before = (v.suite_dir / "suite.json").read_bytes()
        self.assertFalse(v.build_suite()["changed"])
        self.assertEqual((v.suite_dir / "suite.json").read_bytes(), before)

    def test_excerpts_of_one_recording_share_a_cluster(self):
        v = labeled(self, recordings=1, per_recording=2)
        metas = v.excerpts()
        self.assertEqual(len(metas), 2)
        for meta in metas:
            v.save_span_reference(meta["excerpt_id"], SPAN_ANSWERS, "owner", 1)
        loaded = Suite.load(v.suite_dir) if v.build_suite()["clips"] else None
        self.assertEqual(len({r["cluster_id"] for r in loaded.rows}), 1)
        self.assertTrue(loaded.rows[0]["cluster_id"].startswith("rec-"))


class PrivateScoringTests(unittest.TestCase):
    def test_provenances_stay_apart_with_notes(self):
        rows = [row("a", "one two three", provenance="human-checked"),
                row("b", "four five", provenance="human-transcribed", cluster="c2"),
                row("c", "six seven", provenance="silver", cluster="c3")]
        s = suite(rows)
        s.meta["provenance_notes"] = {"human-checked": "bias note", "human-transcribed": "audit note", "script": "unused"}
        scores = scoring.score_run(s, [{"id": "a", "hyp": "one two three"}, {"id": "b", "hyp": "four"},
                                       {"id": "c", "hyp": "six seven"}], normalizers(), meeteval=False)
        self.assertEqual(set(scores["groups"]), {"human-checked", "human-transcribed", "silver"})
        self.assertEqual(scores["groups"]["human-transcribed"]["keyboard-bench"]["overall"]["wer"], 50.0)
        self.assertEqual(scores["provenance_notes"], {"human-checked": "bias note", "human-transcribed": "audit note"})
        text = score.report(scores)
        self.assertIn("[human-checked] NOTE: bias note", text)
        self.assertIn("[human-transcribed] NOTE: audit note", text)

    def test_unsure_reference_words_are_excluded_not_guessed(self):
        rows = [row("a", f"we met {UNSURE_TOKEN} at nine"), row("b", UNSURE_TOKEN, cluster="c2")]
        scores = scoring.score_run(suite(rows), [{"id": "a", "hyp": "we met on tuesday at nine"}, {"id": "b", "hyp": "noise"}],
                                   normalizers(), meeteval=False)
        overall = scores["groups"]["human-checked"]["keyboard-bench"]["overall"]
        self.assertEqual((overall["ref_words"], overall["errors"], overall["clips_without_reference_words"]), (4, 0, 1))
        self.assertEqual(scores["unsure_reference_clips"], 2)
        self.assertEqual(scores["nonspeech"]["silence"]["clips"], 0, "an all-unsure clip isn't silence")
        failed = scoring.score_run(suite(rows), [], normalizers(), meeteval=False)
        self.assertEqual(failed["groups"]["human-checked"]["keyboard-bench"]["overall"]["D"], 4)

    def test_unsure_token_survives_the_normalizers(self):
        kb = textnorm.KeyboardBenchNormalizer()
        self.assertEqual(kb.normalize_many([f"Hello, {UNSURE_TOKEN}. World"])[0], ["hello", UNSURE_TOKEN, "world"])
        try:
            whisper = textnorm.WhisperEnglishNormalizer(cache_dir=Path(os.environ.get("TMPDIR", "/tmp")) / "unsure-norm-test")
        except textnorm.NormalizerUnavailable:
            self.skipTest("whisper-en venv not set up")
        self.assertEqual(whisper.normalize_many([f"Hello, {UNSURE_TOKEN}. World"])[0], ["hello", UNSURE_TOKEN, "world"])


class PrivateSuiteFilteringTests(unittest.TestCase):
    def test_frontier_leaves_the_private_gold_suite_out_everywhere(self):
        runs = []
        for name in ("acc-a", "lat-a"):
            r = frontier_run(name, "accuracy" if name.startswith("acc") else "latency", "gold-engine",
                             100.0 if name.startswith("lat") else None, errors=5, privacy="private", kind="long-form")
            r["suite_id"] = "private-gold"
            runs.append(r)
        doc = frontier.build(runs, fake_scores, draws=100)
        self.assertEqual((doc["frontiers"], doc["accuracy_without_timing"], doc["includes_private_suites"]), ([], [], False))
        markdown = frontier.render_markdown(doc)
        self.assertNotIn("private-gold", markdown)
        self.assertNotIn("gold-engine", markdown)
        self.assertNotIn("private-gold", json.dumps(doc))
        self.assertTrue(frontier.build(runs, fake_scores, draws=100, include_private=True)["frontiers"])


class RunIntegrationTests(AudioFixtures, unittest.TestCase):
    def test_private_suite_runs_use_the_vault_ledger_after_retention(self):
        v = labeled(self, recordings=3)
        meta = next(m for m in v.excerpts() if not m["audit"])
        v.save_span_reference(meta["excerpt_id"], SPAN_ANSWERS, "owner", 1)
        v.build_suite()
        env = {"AFTERWORD_BENCH_VAULT": str(v.root), "AFTERWORD_LIBRARY_ROOT": str(self.library)}
        with mock.patch.dict(os.environ, env):
            loaded = run.resolve_suite("private-gold", verify_audio=True)
            self.assertEqual(loaded.suite_id, "private-gold")
            ledger, vault = run.ledger_for(loaded, None)
            self.assertEqual(Path(ledger).resolve(), v.ledger_dir.resolve())
            self.assertEqual(Path(run.ledger_for(loaded, str(v.ledger_dir))[0]).resolve(), v.ledger_dir.resolve())
            with self.assertRaisesRegex(SystemExit, "vault's ledger"):
                run.ledger_for(loaded, str(self.tmp / "elsewhere"))
            # Unmarking the recording removes it before the next run can see it.
            rid = next(p.name for p in (self.library / "Recordings").iterdir() if v.hid(p.name) == meta["source_hid"])
            fx.update_manifest(self.library, rid, testing=False)
            with self.assertRaisesRegex(SystemExit, "nothing left"):
                run.resolve_suite("private-gold")
            self.assertFalse(v.suite_dir.exists())

    def test_runs_refuse_without_a_readable_library(self):
        v = labeled(self, recordings=3)
        v.save_span_reference(next(m for m in v.excerpts() if not m["audit"])["excerpt_id"], SPAN_ANSWERS, "owner", 1)
        v.build_suite()
        shutil.rmtree(self.library / "Recordings")
        with mock.patch.dict(os.environ, {"AFTERWORD_BENCH_VAULT": str(v.root), "AFTERWORD_LIBRARY_ROOT": str(self.library)}):
            with self.assertRaisesRegex(SystemExit, "refusing to run without retention"):
                run.resolve_suite(str(v.suite_dir))
        self.assertTrue(v.suite_dir.exists(), "nothing deleted on a guess")


if __name__ == "__main__":
    unittest.main()
