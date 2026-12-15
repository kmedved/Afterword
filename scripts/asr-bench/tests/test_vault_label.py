"""Private gold set: label saves and their provenance, the blind labeling page and server, and audit assignment."""

import http.client
import json
import shutil
import threading
import unittest

from asrbench import audit, labelui
from asrbench import vault as V
from asrbench.suite import UNSURE_TOKEN
from tests import vault_fixtures as fx
from tests.helpers import FakeNormalizer
from tests.test_spans import ENGINE_WORDS
from tests.test_vault_sampler import SALT, AudioFixtures

DRAFT = {"items": [{"type": "text", "text": "so we met on", "start_s": 0.0, "end_s": 1.0},
                   {"type": "span", "n": 0, "options": ["tuesday", "thursday"], "start_s": 1.0, "end_s": 1.5},
                   {"type": "text", "text": "at nine", "start_s": 1.5, "end_s": 2.0},
                   {"type": "span", "n": 1, "options": ["", "sharp"], "start_s": 2.0, "end_s": 2.4}]}


def make_vault(test, recordings=1, drafts=True):
    for _ in range(recordings):
        fx.add_recording(test.library, test.short)
    v = V.Vault(test.tmp / "vault", test.library, salt=SALT, exclude=False)
    v.sample(excerpt_s=20)
    if drafts:
        for meta in v.excerpts():
            v.write(meta["excerpt_id"], "draft.json", DRAFT)
            v.write(meta["excerpt_id"], "draft-meta.json", {"families": ["whisper", "cohere", "parakeet"]})
    return v


class ReferenceTests(AudioFixtures, unittest.TestCase):
    def test_span_reference_provenance_and_composition(self):
        v = make_vault(self)
        (excerpt_id,) = [m["excerpt_id"] for m in v.excerpts()]
        answers = [{"text": "so we met on"}, {"choice": "option", "option": 1, "text": "IGNORED"},
                   {"text": "at nine"}, {"choice": "unsure"}]
        ref = v.save_span_reference(excerpt_id, answers, "owner", 42.4)
        self.assertEqual(ref["text"], f"so we met on thursday at nine {UNSURE_TOKEN}")
        self.assertEqual((ref["provenance"], ref["label_method"]), ("human-checked", "disagreement-spans"))
        self.assertEqual(ref["seed_families"], ["cohere", "parakeet", "whisper"])
        self.assertEqual((ref["reviewer"], ref["time_spent_s"]), ("owner", 42.4))
        self.assertEqual((ref["spans_picked"], ref["spans_unsure"], ref["unsure_marks"]), (1, 1, 1))
        self.assertTrue(ref["draft_sha256"])
        # Typed spans and edited agreement text.
        ref = v.save_span_reference(excerpt_id, [{"text": "so we met in"}, {"choice": "typed", "typed": "Wednesday"},
                                                 {"text": "at nine"}, {"choice": "option", "option": 0}], "owner", 1)
        self.assertEqual(ref["text"], "so we met in Wednesday at nine")
        self.assertEqual((ref["edited_agreement_items"], ref["spans_typed"]), (1, 1))

    def test_unresolved_spans_and_bad_answers_are_refused(self):
        v = make_vault(self)
        (excerpt_id,) = [m["excerpt_id"] for m in v.excerpts()]
        with self.assertRaisesRegex(V.VaultError, "2 spans not resolved"):
            v.save_span_reference(excerpt_id, [{}, {}, {}, {}], "owner", 1)
        with self.assertRaisesRegex(V.VaultError, "1 spans not resolved"):
            v.save_span_reference(excerpt_id, [{}, {"choice": "option", "option": 9}, {}, {"choice": "unsure"}], "owner", 1)
        with self.assertRaisesRegex(V.VaultError, "don't match"):
            v.save_span_reference(excerpt_id, [{}], "owner", 1)
        self.assertFalse(v.has(excerpt_id, "reference.json"))

    def test_scratch_reference_only_on_audit_excerpts(self):
        v = make_vault(self)
        (meta,) = v.excerpts()
        with self.assertRaisesRegex(V.VaultError, "only audit"):
            v.save_scratch_reference(meta["excerpt_id"], "hello", "owner", 1)
        meta["audit"] = True
        v.save_excerpt(meta)
        with self.assertRaisesRegex(V.VaultError, "audit"):
            v.save_span_reference(meta["excerpt_id"], [{}, {"choice": "unsure"}, {}, {"choice": "unsure"}], "owner", 1)
        ref = v.save_scratch_reference(meta["excerpt_id"], "so we met [?] at nine [?] [?]", "owner", 90)
        self.assertEqual(ref["text"], f"so we met {UNSURE_TOKEN} at nine {UNSURE_TOKEN}")
        self.assertEqual((ref["provenance"], ref["label_method"], ref["seed_families"]),
                         ("human-transcribed", "from-scratch", []))
        revised = v.revise_reference(meta["excerpt_id"], "so we met on Tuesday at nine", "owner", 10)
        self.assertEqual((revised["label_method"], revised["revisions"], revised["time_spent_s"]), ("from-scratch", 1, 100.0))


class AuditAssignmentTests(AudioFixtures, unittest.TestCase):
    def test_deterministic_minimum_one_and_ten_percent(self):
        v = make_vault(self, recordings=2)
        self.assertEqual(v.assign_audit(), 0, "fewer than 3 excerpts: no audit yet")
        fx.add_recording(self.library, self.short)
        v.sample(excerpt_s=20)
        self.assertEqual(v.assign_audit(), 1)
        chosen = [m["excerpt_id"] for m in v.excerpts() if m["audit"]]
        # Same salt, same excerpts: the same choice in a fresh copy.
        copy = self.tmp / "copy"
        shutil.copytree(v.root, copy)
        for path in (copy / "excerpts").glob("*/excerpt.json"):
            meta = json.loads(path.read_text())
            meta["audit"] = False
            path.write_text(json.dumps(meta))
        again = V.Vault(copy, self.library, exclude=False)
        again.assign_audit()
        self.assertEqual([m["excerpt_id"] for m in again.excerpts() if m["audit"]], chosen)
        self.assertEqual(chosen, [min((m["excerpt_id"] for m in v.excerpts()), key=v.audit_score)])
        self.assertEqual(v.assign_audit(), 0, "never re-assigns or demotes")

    def test_never_promotes_seen_or_labeled(self):
        v = make_vault(self, recordings=3)
        metas = v.excerpts()
        for meta in metas[:2]:
            v.mark_seen(meta["excerpt_id"])
        v.save_span_reference(metas[2]["excerpt_id"], [{}, {"choice": "unsure"}, {}, {"choice": "unsure"}], "owner", 1)
        self.assertEqual(v.assign_audit(), 0)

    def test_target_rounds_half_up(self):
        for n, target in ((3, 1), (14, 1), (15, 2), (25, 3)):
            self.assertEqual(0 if n < V.AUDIT_MIN_EXCERPTS else max(1, int(V.AUDIT_FRACTION * n + 0.5)), target)

    def test_audit_report_math(self):
        v = make_vault(self, recordings=3)
        v.assign_audit()
        (meta,) = [m for m in v.excerpts() if m["audit"]]
        # Agreement regions say "so we met on ... at nine"; the person heard "so we met in ... at nine".
        v.save_scratch_reference(meta["excerpt_id"], "so we met in Tuesday at nine", "owner", 60)
        result = audit.report(v, {"keyboard-bench": FakeNormalizer("keyboard-bench", "kb/test")}, draws=200)
        block = result["normalizers"]["keyboard-bench"]
        self.assertEqual((result["audit_scored"], block["errors"], block["S"], block["agreement_ref_words"]), (1, 1, 1, 6))
        self.assertAlmostEqual(block["miss_rate_pct"], 16.67, places=2)
        self.assertIsNone(block["ci95_pct"])
        per_cluster = {f"c{i}": [i % 2, 10] for i in range(6)}
        low, high = audit.ratio_ci(per_cluster, draws=500)
        self.assertTrue(0 <= low <= 5 <= high <= 10)


class LabelServerTests(AudioFixtures, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.v = make_vault(self, recordings=3)
        self.v.assign_audit()
        self.server, url = labelui.create_server(labelui.LabelApp(self.v, reviewer="owner"))
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.port = self.server.server_address[1]
        self.token = url.split("t=")[1]

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(5)
        super().tearDown()

    def request(self, path, method="GET", body=None, token=True, host=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        hdrs = {"Host": host or f"127.0.0.1:{self.port}"}
        if token:
            hdrs["X-Afterword-Token"] = self.token
        if body is not None:
            hdrs["Content-Type"] = "application/json"
        hdrs.update(headers or {})
        conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=hdrs)
        res = conn.getresponse()
        data = res.read()
        conn.close()
        return res, data

    def test_token_and_host_are_required(self):
        self.assertEqual(self.request("/api/queue", token=False)[0].status, 403)
        self.assertEqual(self.request("/api/queue", host="evil.example:80")[0].status, 403)
        self.assertEqual(self.request(f"/?t=wrong", token=False)[0].status, 403)
        res, data = self.request(f"/?t={self.token}", token=False)
        self.assertEqual(res.status, 200)
        self.assertIn("default-src 'none'", res.getheader("Content-Security-Policy"))
        page = data.decode().lower()
        self.assertEqual([w for w in ENGINE_WORDS if w in page], [])

    def test_queue_spans_audit_and_audio(self):
        queue = json.loads(self.request("/api/queue")[1])["queue"]
        self.assertEqual(sorted(q["mode"] for q in queue), ["scratch", "spans", "spans"])
        audit_id = next(q["id"] for q in queue if q["mode"] == "scratch")
        span_id = next(q["id"] for q in queue if q["mode"] == "spans")
        blind = json.loads(self.request(f"/api/excerpt/{audit_id}")[1])
        self.assertEqual(blind["mode"], "scratch")
        self.assertNotIn("items", blind)
        self.assertNotIn("tuesday", json.dumps(blind))
        payload = self.request(f"/api/excerpt/{span_id}")[1].decode()
        self.assertIn("tuesday", payload)
        self.assertEqual([w for w in ENGINE_WORDS if w in payload.lower()], [])
        self.assertTrue(self.v.read(span_id, "excerpt.json")["seen_at"], "opening a draft marks it seen")
        res, data = self.request(f"/audio/{span_id}", headers={"Range": "bytes=0-99"})
        self.assertEqual((res.status, len(data), data[:4]), (206, 100, b"RIFF"))
        self.assertTrue(res.getheader("Content-Range").startswith("bytes 0-99/"))
        res, _ = self.request(f"/audio/{span_id}?t={self.token}", token=False)
        self.assertEqual(res.status, 200)
        self.assertEqual(self.request("/audio/xnotanid")[0].status, 404)

    def test_save_through_the_api(self):
        queue = json.loads(self.request("/api/queue")[1])["queue"]
        span_id = next(q["id"] for q in queue if q["mode"] == "spans")
        bad = self.request(f"/api/save/{span_id}", "POST", {"mode": "spans", "items": [{}, {}, {}, {}]})
        self.assertEqual(bad[0].status, 400)
        self.assertIn("not resolved", json.loads(bad[1])["error"])
        body = {"mode": "spans", "time_spent_s": 12,
                "items": [{"text": "so we met on"}, {"choice": "option", "option": 0}, {"text": "at nine"}, {"choice": "unsure"}]}
        res, data = self.request(f"/api/save/{span_id}", "POST", body)
        self.assertEqual(res.status, 200, data)
        ref = self.v.read(span_id, "reference.json")
        self.assertEqual((ref["provenance"], ref["reviewer"], ref["time_spent_s"]), ("human-checked", "owner", 12.0))
        revise = json.loads(self.request(f"/api/excerpt/{span_id}")[1])
        self.assertEqual(revise["mode"], "revise")
        self.assertIn("[?]", revise["text"])
        self.assertNotIn(UNSURE_TOKEN, revise["text"])


if __name__ == "__main__":
    unittest.main()
