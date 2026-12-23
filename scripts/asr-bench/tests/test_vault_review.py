"""Regression tests for the CBT-29 review fixes (numbers match the review). Synthetic data only."""

import argparse
import datetime
import json
import os
import shutil
import stat
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

import compare
import frontier
import run
import score
from asrbench import drafting, labelui, ledger, scoring
from asrbench import vault as V
from tests import vault_fixtures as fx
from tests.helpers import normalizers, row, suite
from tests.test_frontier import fake_scores
from tests.test_frontier import run as frontier_run
from tests.test_vault_prune import NOW, Clock, labeled_vault
from tests.test_vault_sampler import SALT, AudioFixtures

HERE = Path(__file__).resolve().parents[1]


def private_run(v, name, ids):
    """A completed private ledger run that used `ids`."""
    folder = v.ledger_dir / "runs" / name
    folder.mkdir(parents=True)
    (folder / "run.json").write_text(json.dumps({"run_id": name, "private_clip_ids": list(ids)}))
    (folder / "scores.json").write_text(json.dumps({"clips": {i: {} for i in ids}}))
    (folder / "rows.jsonl").write_text("".join(json.dumps({"id": i, "hyp": "private"}) + "\n" for i in ids))
    return folder


class SymlinkLocationTests(AudioFixtures, unittest.TestCase):
    # Fix 1: guards judge real paths.
    def test_symlinked_vault_into_library_folders_is_refused(self):
        for owned in ("Recordings", "Imports", "ImportStaging"):
            (self.library / owned).mkdir(exist_ok=True)
            link = self.tmp / f"link-{owned}"
            link.symlink_to(self.library / owned)
            with self.assertRaisesRegex(V.VaultError, owned):
                V.Vault(link / "vault", self.library, exclude=False)
            self.assertFalse((self.library / owned / "vault").exists())

    def test_symlinked_vault_into_a_checkout_is_refused(self):
        repo = self.tmp / "repo"
        (repo / ".git").mkdir(parents=True)
        (repo / "deep" / "folder").mkdir(parents=True)
        link = self.tmp / "innocent"  # points into the checkout's subfolder: no .git along the literal path
        link.symlink_to(repo / "deep" / "folder")
        self.assertTrue(ledger.inside_git_checkout(link / "vault"))
        with self.assertRaisesRegex(V.VaultError, "git checkout"):
            V.Vault(link / "vault", self.library, exclude=False)

    def test_symlinked_library_root_is_resolved(self):
        link = self.tmp / "library-link"
        link.symlink_to(self.library)
        with self.assertRaisesRegex(V.VaultError, "Recordings"):
            V.Vault(self.library / "Recordings" / "v", link, exclude=False)
        with self.assertRaisesRegex(V.VaultError, "library root"):
            V.Vault(link, self.library, exclude=False)


class PrivateScoresTests(AudioFixtures, unittest.TestCase):
    # Fix 2: no hypothesis words in a private suite's scores; private --out only inside the vault, 0600.
    def test_loops_carry_counts_and_positions_only_for_private_suites(self):
        rows = [row("a", "hello there friend")]
        hyps = [{"id": "a", "hyp": "secretword " * 8 + "hello there friend"}]
        public = scoring.score_run(suite(rows), hyps, normalizers(), meeteval=False)
        self.assertEqual(public["repetition_loops"][0]["loops"][0]["ngram"], "secretword")
        private_suite = suite(rows)
        private_suite.meta["privacy_tier"] = "private"
        private = scoring.score_run(private_suite, hyps, normalizers(), meeteval=False)
        loop = private["repetition_loops"][0]["loops"][0]
        self.assertEqual(loop, {"ngram_words": 1, "repeats": 8, "start_word": 0})
        self.assertNotIn("secretword", json.dumps(private))
        self.assertNotIn("secretword", scoring.report(private))

    def test_private_out_only_inside_the_vault(self):
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, exclude=False)
        with self.assertRaisesRegex(SystemExit, "inside its vault"):
            score.write_scores(self.tmp / "elsewhere.json", {"x": 1}, v)
        repo = v.root / "repo"
        (repo / ".git").mkdir(parents=True)
        with self.assertRaisesRegex(SystemExit, "inside its vault"):
            score.write_scores(repo / "s.json", {"x": 1}, v)
        target = v.root / "scores.json"
        score.write_scores(target, {"x": 1}, v)
        self.assertEqual(stat.S_IMODE(os.stat(target).st_mode), 0o600)
        score.write_scores(self.tmp / "public.json", {"x": 1}, None)


class ScratchDirTests(AudioFixtures, unittest.TestCase):
    # Fix 3 (Python side; the app side is tests/test_app_integration.py): private runs pass --bench-scratch-dir
    # and refuse app builds that don't echo it.
    def test_draft_refuses_an_app_without_scratch_dir_support(self):
        fx.add_recording(self.library, self.short)
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, exclude=False)
        v.sample(excerpt_s=20)
        app, env = fx.fake_app(self.tmp, {"default": "hello there"})
        with mock.patch.dict(os.environ, dict(env, FAKE_NO_SCRATCH="1", FAKE_NOT_INSTALLED="apple-speech")):
            counts = drafting.draft(v, app, progress=lambda _: None)
        self.assertEqual(counts["drafted"], 0)
        self.assertEqual(counts["app build lacks --bench-scratch-dir: cohere-2b"], 1)
        self.assertFalse((v.excerpt_dir(v.excerpts()[0]["excerpt_id"]) / "hyps").exists())
        self.assertIn("--bench-scratch-dir", drafting._base("app", "parakeet", "m", "o", None, v.tmp_dir))

    def test_run_passes_the_scratch_dir_and_holds_it(self):
        args = argparse.Namespace(app="app", cohere_models_root=None, denoise=False, diarize=False, repeats=1,
                                  scratch_dir="/vault/tmp/run-x/app")
        self.assertEqual(run.app_command(args, "parakeet", "m", "o", "recording")[-2:],
                         ["--bench-scratch-dir", "/vault/tmp/run-x/app"])
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, exclude=False)
        stale = v.tmp_dir / "left-by-a-crash"
        stale.mkdir()
        with v.scratch(prefix="run-") as held:
            v.prune()
            self.assertTrue(held.exists(), "a scratch folder in use survives retention")
            self.assertFalse(stale.exists(), "unheld scratch is cleared")
        self.assertFalse(held.exists())


class LibraryIdentityTests(AudioFixtures, unittest.TestCase):
    # Fix 4: a vault judges only against its own library root, and a mass deletion needs --force.
    def test_another_library_root_is_refused_without_deleting(self):
        v, rids, _ = labeled_vault(self, count=3)
        other = self.tmp / "other-library"
        (other / "Recordings").mkdir(parents=True)
        wrong = V.Vault(v.root, other, exclude=False)
        with self.assertRaisesRegex(V.VaultError, "different library root"):
            wrong.prune()
        self.assertEqual(len(wrong.excerpts()), 3)
        wrong.adopt_library()
        with self.assertRaisesRegex(V.VaultError, "would delete 3 of 3"):
            wrong.prune()
        self.assertEqual(len(wrong.excerpts()), 3, "the brake deletes nothing")
        self.assertEqual(sum(wrong.prune(force=True)["deleted"].values()), 3)

    def test_brake_threshold_and_small_deletions(self):
        v, rids, _ = labeled_vault(self, count=4)
        for rid in rids[:2]:
            fx.update_manifest(self.library, rid, testing=False)
        self.assertEqual(sum(v.prune()["deleted"].values()), 2, "fewer than 3 at once never trips the brake")
        v2_rids = [fx.add_recording(self.library, self.short) for _ in range(3)]
        v.sample(excerpt_s=20)
        for rid in v2_rids:
            fx.update_manifest(self.library, rid, testing=False)
        with self.assertRaisesRegex(V.VaultError, "would delete 3 of 5"):
            v.prune()
        self.assertEqual(sum(v.prune(max_delete_share=0.7)["deleted"].values()), 3)

    def test_unknown_library_with_data_is_refused_and_cli_adopts(self):
        v, _, _ = labeled_vault(self, count=1)
        meta = json.loads((v.root / "vault.json").read_text())
        del meta["library_id"]
        (v.root / "vault.json").write_text(json.dumps(meta))
        with self.assertRaisesRegex(V.VaultError, "different library root"):
            V.Vault(v.root, self.library, exclude=False).prune()
        cmd = [sys.executable, "-I", "-B", str(HERE / "vault.py"), "--vault", str(v.root), "--library-root", str(self.library)]
        refused = subprocess.run(cmd + ["status"], capture_output=True, text=True)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("adopt-library", refused.stderr)
        self.assertEqual(subprocess.run(cmd + ["adopt-library"], capture_output=True).returncode, 0)
        self.assertEqual(subprocess.run(cmd + ["status"], capture_output=True).returncode, 0)


class InterruptedPruneTests(AudioFixtures, unittest.TestCase):
    # Fix 5: derived data goes first and deletions are journaled, so a retry finishes them.
    def test_an_interrupted_prune_is_finished_by_the_next_one(self):
        v, (rid,), _ = labeled_vault(self)
        (excerpt_id,) = [m["excerpt_id"] for m in v.excerpts()]
        fx.update_manifest(self.library, rid, deletedAt=NOW, audioSHA256="")
        real_rmtree = shutil.rmtree

        def dies_on_the_excerpt(path, *a, **k):
            if Path(path) == v.excerpt_dir(excerpt_id):
                raise KeyboardInterrupt("power cut")
            return real_rmtree(path, *a, **k)
        with mock.patch.object(shutil, "rmtree", side_effect=dies_on_the_excerpt):
            with self.assertRaises(KeyboardInterrupt):
                v.prune()
        self.assertEqual(list((v.ledger_dir / "runs").iterdir()), [], "runs went before the excerpt")
        self.assertFalse(v.suite_dir.exists())
        self.assertFalse(v.has(excerpt_id, "reference.json"))
        self.assertTrue((v.root / V.JOURNAL).exists())
        result = v.prune()
        self.assertEqual(dict(result["deleted"]), {"recording deleted": 1})
        self.assertFalse(v.excerpt_dir(excerpt_id).exists())
        self.assertFalse((v.root / V.JOURNAL).exists())
        self.assertEqual(json.loads((v.root / "vault.json").read_text())["pruned"], {"recording deleted": 1})


class InFlightRunTests(AudioFixtures, unittest.TestCase):
    # Fix 6: a run that names an excerpt that no longer exists is deleted, and run.py won't record one.
    def test_runs_naming_missing_excerpts_are_deleted(self):
        v, _, _ = labeled_vault(self, count=2)
        ids = [m["excerpt_id"] for m in v.excerpts()]
        keep = private_run(v, "keep", ids)
        late = private_run(v, "late", ids[:1] + ["x0123456789ab"])
        self.assertEqual(v.prune()["runs_deleted"], 1)
        self.assertTrue(keep.exists())
        self.assertFalse(late.exists())

    def test_record_run_discards_when_an_excerpt_went_mid_run(self):
        v, (rid, other), _ = labeled_vault(self, count=2)
        ids = [m["excerpt_id"] for m in v.excerpts()]
        meta = {"schema": ledger.SCHEMA, "run_id": "r1", "created": "2026-12-14T00:00:00Z", "private_clip_ids": ids}
        fx.update_manifest(self.library, rid, testing=False)
        v.prune()  # retention ran while the engines were busy
        self.assertIsNone(run.record_run(v, v.ledger_dir, meta, [], {"clips": {}}, ""))
        self.assertEqual([p for p in (v.ledger_dir / "runs").glob("*_r1")], [])
        meta["private_clip_ids"] = [m["excerpt_id"] for m in v.excerpts()]
        meta["run_id"] = "r2"
        self.assertIsNotNone(run.record_run(v, v.ledger_dir, meta, [], {"clips": {}}, ""))
        # The rows of a run whose scoring failed go with the excerpt too, also one that never got a row.
        meta["run_id"] = "r3"
        unscored = run.record_run(v, v.ledger_dir, meta, [], None, "")
        v.prune()
        self.assertTrue(unscored.exists())
        fx.update_manifest(self.library, other, testing=False)
        v.prune()
        self.assertFalse(unscored.exists())


class DirectReadRetentionTests(AudioFixtures, unittest.TestCase):
    # Fix 7: every labeling route and compare.py's explicit run directories apply retention first.
    def test_label_routes_apply_retention(self):
        v, (rid, _, _), _ = labeled_vault(self, count=3)
        app = labelui.LabelApp(v)
        victim = next(m for m in v.excerpts() if m["source_hid"] == v.hid(rid))["excerpt_id"]
        self.assertTrue(app.audio_path(victim).exists())
        fx.update_manifest(self.library, rid, trashedAt=NOW)
        with self.assertRaisesRegex(V.VaultError, "no such excerpt"):
            app.audio_path(victim)
        with self.assertRaisesRegex(V.VaultError, "no such excerpt"):
            app.excerpt(victim)
        with self.assertRaisesRegex(V.VaultError, "hidden"):
            app.save(victim, {"mode": "revise", "text": "x"})

    def test_compare_applies_retention_to_explicit_run_directories(self):
        v, (rid, _), _ = labeled_vault(self, count=2)
        ids = [m["excerpt_id"] for m in v.excerpts()]
        folder = private_run(v, "explicit", ids)
        fx.update_manifest(self.library, rid, testing=False)
        with mock.patch.dict(os.environ, {"AFTERWORD_LIBRARY_ROOT": str(self.library)}):
            with self.assertRaisesRegex(SystemExit, "deleted by retention"):
                compare.apply_retention_to_run_dirs([str(folder)])
        self.assertFalse(folder.exists())
        compare.apply_retention_to_run_dirs(["engine@suite", str(self.tmp), "7009afe3"])  # not vault run dirs


class LeftoverTests(AudioFixtures, unittest.TestCase):
    # Fix 8: index entries (with their source hashes) and private frontier outputs go with deleted sources.
    def test_index_entries_of_deleted_sources_go(self):
        clock = Clock()
        rids = [fx.add_recording(self.library, self.short) for _ in range(2)]
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, now=clock, exclude=False)
        v.sample(excerpt_s=20)
        fx.update_manifest(self.library, rids[0], audioSHA256="f" * 64)
        fx.update_manifest(self.library, rids[1], trashedAt=NOW)
        clock.moment = NOW + datetime.timedelta(days=31)
        before = json.dumps(v.index())
        v.prune()
        self.assertEqual(v.index(), {})
        for entry in json.loads(before).values():
            self.assertNotIn(entry["audio_sha256"], (v.root / "index.json").read_text())

    def test_private_frontier_lives_in_the_vault_ledger_and_goes_with_its_runs(self):
        v, (rid, _), _ = labeled_vault(self, count=2)
        (v.ledger_dir / "frontier.json").write_text("{}")
        (v.ledger_dir / "notes.md").write_text("<!-- BENCH:FRONTIER -->\n<!-- /BENCH:FRONTIER -->\n")
        fx.update_manifest(self.library, rid, testing=False)
        self.assertGreater(v.prune()["runs_deleted"], 0)
        self.assertEqual([p.name for p in v.ledger_dir.iterdir() if p.is_file()], [])
        cmd = [sys.executable, "-I", "-B", str(HERE / "frontier.py"), "--ledger", str(v.ledger_dir)]
        env = dict(os.environ, AFTERWORD_LIBRARY_ROOT=str(self.library))
        outside = subprocess.run(cmd + ["--include-private", "--out", str(self.tmp / "f.json")], capture_output=True,
                                 text=True, env=env)
        self.assertNotEqual(outside.returncode, 0)
        self.assertIn("stays in its ledger folder", outside.stderr)
        (v.ledger_dir / "sub").mkdir()
        nested = subprocess.run(cmd + ["--include-private", "--out", str(v.ledger_dir / "sub" / "f.json")],
                                capture_output=True, text=True, env=env)
        self.assertNotEqual(nested.returncode, 0, "retention clears only files directly in the ledger folder")
        inside = subprocess.run(cmd + ["--include-private"], capture_output=True, text=True, env=env)
        self.assertEqual(inside.returncode, 0, inside.stderr)
        self.assertEqual(stat.S_IMODE(os.stat(v.ledger_dir / "frontier.json").st_mode), 0o600)


class SamplingErrorTests(AudioFixtures, unittest.TestCase):
    # Fix 9: one recording failing (audio vanished mid-sample) is logged by salted hash only; the rest go on.
    def test_a_vanished_recording_is_skipped_by_hash(self):
        rids = [fx.add_recording(self.library, self.short) for _ in range(3)]
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, exclude=False)
        victim = v.hid(rids[1])
        real = V.sha256_file

        def vanishes(path, *a, **k):
            if v.hid(Path(path).parent.name) == victim:
                raise FileNotFoundError(2, "No such file", str(path))
            return real(path, *a, **k)
        messages = []
        with mock.patch.object(V, "sha256_file", side_effect=vanishes):
            counts = v.sample(excerpt_s=20, progress=messages.append)
        self.assertEqual((counts["new excerpts"], counts["skipped: error (FileNotFoundError)"]), (2, 1))
        self.assertEqual(messages, [f"sample: source {victim[:8]} skipped (FileNotFoundError)"])
        for rid in rids:
            self.assertNotIn(rid.lower(), " ".join(messages).lower())


class FrontierTierTests(AudioFixtures, unittest.TestCase):
    # Fix 12: timing only from the accuracy suite's privacy tier (private: the same suite version), and public
    # runs never into a vault ledger.
    def test_public_frontier_never_uses_private_timing(self):
        runs = [frontier_run("acc", "accuracy", "e", errors=5),
                frontier_run("lat-private", "latency", "e", 100.0, privacy="private")]
        doc = frontier.build(runs, fake_scores, draws=100, include_private=True)
        self.assertEqual(doc["frontiers"], [])
        self.assertTrue(doc["accuracy_without_timing"])
        runs.append(frontier_run("lat-public", "latency", "e", 120.0))
        doc = frontier.build(runs, fake_scores, draws=100, include_private=True)
        self.assertEqual(doc["frontiers"][0]["points"][0]["latency_run"], "lat-public")

    def test_private_timing_must_match_the_private_suite_version(self):
        acc = frontier_run("acc", "accuracy", "e", errors=5, privacy="private", suite_sha="a" * 64)
        other = frontier_run("lat-other", "latency", "e", 100.0, privacy="private", suite_sha="b" * 64)
        same = frontier_run("lat-same", "latency", "e", 100.0, privacy="private", suite_sha="a" * 64)
        self.assertEqual(frontier.build([acc, other], fake_scores, draws=100, include_private=True)["frontiers"], [])
        doc = frontier.build([acc, other, same], fake_scores, draws=100, include_private=True)
        self.assertEqual(doc["frontiers"][0]["points"][0]["latency_run"], "lat-same")

    def test_public_runs_never_write_into_a_vault_ledger(self):
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, exclude=False)
        public = suite([row("a", "x")])
        with self.assertRaisesRegex(SystemExit, "public suite"):
            run.ledger_for(public, str(v.ledger_dir))
        self.assertEqual(run.ledger_for(public, str(self.tmp / "hub-ledger"))[0], str(self.tmp / "hub-ledger"))


if __name__ == "__main__":
    unittest.main()
