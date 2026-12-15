"""Private gold set: the deletion cascade (tombstone, missing, unmarked, Trash < 30 d hidden, >= 30 d deleted)."""

import datetime
import json
import os
import shutil
import unittest

from asrbench import vault as V
from asrbench.suite import Suite
from tests import vault_fixtures as fx
from tests.test_vault_sampler import SALT, AudioFixtures

NOW = datetime.datetime(2026, 12, 14, 12, 0, tzinfo=datetime.timezone.utc)


class Clock:
    def __init__(self, moment=NOW):
        self.moment = moment

    def __call__(self):
        return self.moment


def labeled_vault(test, count=1):
    """A vault with `count` sampled, drafted and labeled excerpts (one per recording), a built suite and a fake
    private ledger run. Returns (vault, [recording ids], clock)."""
    clock = Clock()
    rids = [fx.add_recording(test.library, test.short) for _ in range(count)]
    v = V.Vault(test.tmp / "vault", test.library, salt=SALT, now=clock, exclude=False)
    v.sample(excerpt_s=20)
    for meta in v.excerpts():
        excerpt_id = meta["excerpt_id"]
        v.write(excerpt_id, "hyps/cohere.json", {"hyp": "private words", "family": "cohere"})
        v.write(excerpt_id, "draft.json", {"items": [{"type": "text", "text": "private words", "start_s": 0, "end_s": 1}]})
        v.write(excerpt_id, "draft-meta.json", {"families": ["cohere", "parakeet", "whisper"]})
        v.save_span_reference(excerpt_id, [{"text": "private words"}], "owner", 5)
    v.build_suite()
    run = v.ledger_dir / "runs" / "20261214T000000Z_aaaa"
    run.mkdir(parents=True)
    (run / "rows.jsonl").write_text("".join(json.dumps({"id": m["excerpt_id"], "hyp": "private"}) + "\n" for m in v.excerpts()))
    (run / "scores.json").write_text(json.dumps({"clips": {m["excerpt_id"]: {} for m in v.excerpts()}}))
    (run / "run.json").write_text("{}")
    os.chmod(run / "rows.jsonl", 0o444)
    (v.cache_dir / "norm-cache").mkdir()
    (v.cache_dir / "norm-cache" / "x.jsonl").write_text("private text\n")
    return v, rids, clock


class PruneTests(AudioFixtures, unittest.TestCase):
    def assert_gone(self, v, excerpt_id):
        self.assertFalse(v.excerpt_dir(excerpt_id).exists())
        self.assertFalse(v.suite_dir.exists(), "suite rows go with the excerpt")
        self.assertEqual(list((v.ledger_dir / "runs").iterdir()), [], "private runs go with the excerpt")
        self.assertFalse((v.cache_dir / "norm-cache" / "x.jsonl").exists())
        self.assertEqual(v.index(), {})

    def test_tombstoned_recording_deletes_everything_derived(self):
        v, (rid,), _ = labeled_vault(self)
        (excerpt_id,) = [m["excerpt_id"] for m in v.excerpts()]
        fx.update_manifest(self.library, rid, deletedAt=NOW, audioSHA256="")
        result = v.prune()
        self.assertEqual(dict(result["deleted"]), {"recording deleted": 1})
        self.assert_gone(v, excerpt_id)
        self.assertEqual(V._read_json(v.root / "vault.json")["pruned"], {"recording deleted": 1})

    def test_missing_recording_deletes(self):
        v, (rid,), _ = labeled_vault(self)
        (excerpt_id,) = [m["excerpt_id"] for m in v.excerpts()]
        shutil.rmtree(self.library / "Recordings" / rid)
        self.assertEqual(dict(v.prune()["deleted"]), {"recording gone": 1})
        self.assert_gone(v, excerpt_id)

    def test_unmarked_recording_deletes(self):
        v, (rid,), _ = labeled_vault(self)
        (excerpt_id,) = [m["excerpt_id"] for m in v.excerpts()]
        fx.update_manifest(self.library, rid, testing=False)
        self.assertEqual(dict(v.prune()["deleted"]), {"no longer marked for testing": 1})
        self.assert_gone(v, excerpt_id)

    def test_changed_audio_deletes(self):
        v, (rid,), _ = labeled_vault(self)
        fx.update_manifest(self.library, rid, audioSHA256="f" * 64)
        self.assertEqual(dict(v.prune()["deleted"]), {"recording audio changed": 1})

    def test_trash_hides_then_deletes_after_30_days(self):
        v, (keep, trash), clock = labeled_vault(self, count=2)
        fx.update_manifest(self.library, trash, trashedAt=NOW - datetime.timedelta(days=29, hours=23))
        result = v.prune()
        self.assertEqual((result["visible"], result["hidden"], sum(result["deleted"].values())), (1, 1, 0))
        hidden = [m for m in v.excerpts() if m["visibility"] == "hidden"]
        self.assertEqual(len(hidden), 1)
        self.assertEqual(hidden[0]["hidden_reason"], "in Trash")
        self.assertTrue(v.has(hidden[0]["excerpt_id"], "reference.json"), "kept while in Trash")
        suite = Suite.load(v.suite_dir)
        self.assertEqual([r["id"] for r in suite.rows], [m["excerpt_id"] for m in v.excerpts() if m["visibility"] == "visible"])
        with self.assertRaisesRegex(V.VaultError, "hidden"):
            v.save_span_reference(hidden[0]["excerpt_id"], [{"text": "x"}], "owner", 1)
        # Restored from Trash: visible again, back in the suite.
        fx.update_manifest(self.library, trash, trashedAt=None)
        self.assertEqual(v.prune()["visible"], 2)
        self.assertEqual(len(Suite.load(v.suite_dir).rows), 2)
        # Trashed again and left 30 days: deleted.
        fx.update_manifest(self.library, trash, trashedAt=NOW)
        clock.moment = NOW + datetime.timedelta(days=30)
        result = v.prune()
        self.assertEqual(dict(result["deleted"]), {"in Trash 30+ days": 1})
        self.assertEqual(len(v.excerpts()), 1)
        self.assertEqual(len(Suite.load(v.suite_dir).rows), 1)
        self.assertEqual(result["runs_deleted"], 1)

    def test_unreadable_manifest_hides_instead_of_deleting(self):
        v, (rid,), _ = labeled_vault(self)
        (self.library / "Recordings" / rid / "manifest.json").write_text("{not json")
        result = v.prune()
        self.assertEqual((result["hidden"], sum(result["deleted"].values())), (1, 0))

    def test_fails_closed_without_a_readable_library(self):
        v, _, _ = labeled_vault(self)
        shutil.rmtree(self.library / "Recordings")
        with self.assertRaisesRegex(V.VaultError, "Recordings"):
            v.prune()
        self.assertEqual(len(v.excerpts()), 1, "nothing deleted on a guess")
        with self.assertRaisesRegex(V.VaultError, "Recordings"):
            V.prune_before_run(v.suite_dir, self.library)

    def test_orphans_and_stale_staging_are_swept(self):
        v, _, clock = labeled_vault(self)
        orphan = v.excerpts_dir / "x0123456789ab"
        (orphan / "hyps").mkdir(parents=True)
        (orphan / "hyps" / "cohere.json").write_text("{}")
        corrupt = v.excerpts_dir / "xba9876543210"
        corrupt.mkdir()
        (corrupt / "excerpt.json").write_text("{truncated")
        staging = v.excerpts_dir / ".new-abc"
        staging.mkdir()
        old = (NOW - datetime.timedelta(hours=2)).timestamp()
        os.utime(staging, (old, old))
        v.prune()
        self.assertFalse(orphan.exists())
        self.assertFalse(corrupt.exists())
        self.assertFalse(staging.exists())
        with self.assertRaisesRegex(V.VaultError, "not an excerpt id"):
            v.excerpt_dir("x0123456789ab\n")
        with self.assertRaisesRegex(V.VaultError, "deleted"):
            v.write("x0123456789ab", "hyps/late.json", {})
        self.assertFalse(orphan.exists(), "a late write never recreates a deleted excerpt")

    def test_index_forgets_unmarked_recordings(self):
        fx.add_recording(self.library, self.silent)
        rid = fx.add_recording(self.library, self.silent)
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, exclude=False)
        v.sample(excerpt_s=20)
        self.assertEqual(len(v.index()), 2)
        fx.update_manifest(self.library, rid, testing=False)
        v.prune()
        self.assertEqual(len(v.index()), 1)
        self.assertNotIn(v.hid(rid), v.index())


if __name__ == "__main__":
    unittest.main()
