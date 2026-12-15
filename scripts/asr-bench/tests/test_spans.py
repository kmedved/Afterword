"""Disagreement-span drafts: alignment, span extraction, anonymized shuffle, timing, and the audit's shared-miss math."""

import json
import os
import random
import unittest
from unittest import mock

from asrbench import drafting, spans
from asrbench import vault as V
from asrbench.suite import UNSURE_TOKEN
from tests import vault_fixtures as fx
from tests.helpers import FakeNormalizer
from tests.test_vault_sampler import SALT, AudioFixtures

# Engine and model names that must never reach the labeling page or the label task (generic words like "engines"
# are fine; the page says where "the engines disagreed").
ENGINE_WORDS = ("cohere", "parakeet", "whisper", "apple-speech", "apple speech", "speechanalyzer", "fluid", "large-v3",
                "turbo", "nano", "tdt")


def keys(words):
    return [w.lower().strip(".,!?") for w in words]


def tokens(text, segments=None, dur=10.0):
    return spans.hyp_tokens(text, segments, dur, keys)


def draft_of(*texts, seed=1):
    return spans.build_draft([tokens(t) for t in texts], 10.0, random.Random(seed))


class DraftTests(unittest.TestCase):
    def test_agreement_regions_and_spans(self):
        d = draft_of("so we met on tuesday at nine", "so we met on thursday at nine", "So we met on Tuesday at nine.")
        kinds = [(i["type"], i.get("text"), sorted(i.get("options", []))) for i in d["items"]]
        # The pivot (closest to the others; first on ties) supplies the agreement text as written.
        # Options are the engines' words as written (the third family's "Tuesday" kept its capital).
        self.assertEqual(kinds, [("text", "so we met on", []), ("span", None, ["Tuesday", "thursday", "tuesday"]),
                                 ("text", "at nine", [])])
        self.assertEqual(d["stats"]["spans"], 1)
        self.assertEqual(d["stats"]["agreed_words"], 6)

    def test_insertions_and_deletions_make_spans(self):
        d = draft_of("a b c d", "a b x c d", "a c d")
        spans_ = [i for i in d["items"] if i["type"] == "span"]
        self.assertEqual(len(spans_), 1)
        self.assertEqual(sorted(spans_[0]["options"]), ["", "b", "b x"])
        # A word only one family inserted between agreed words is a span of its own (gap-only).
        d = draft_of("a b c", "a b z c", "a b c")
        self.assertEqual([i["type"] for i in d["items"]], ["text", "span", "text"])
        self.assertEqual(sorted(d["items"][1]["options"]), ["", "z"])

    def test_options_are_raw_variants_only_exact_duplicates_collapse(self):
        # Fix 11: no normalized stand-ins; "$5" and "5 dollars" stay apart and keep their symbols.
        d = draft_of("it costs $5, ok", "it costs 5 dollars ok", "it costs $5, ok", "it costs fine ok")
        span = [i for i in d["items"] if i["type"] == "span"][0]
        self.assertEqual(sorted(span["options"]), ["$5,", "5 dollars", "fine"])
        d = draft_of("Hello, Bob.", "hello bob", "hello rob")
        span = [i for i in d["items"] if i["type"] == "span"][0]
        self.assertEqual(sorted(span["options"]), ["Bob.", "bob", "rob"])

    def test_a_picked_raw_option_is_saved_verbatim(self):
        from asrbench.vault import compose_span_reference
        d = draft_of("it costs $5, ok", "it costs 5 dollars ok", "it costs fine ok")
        k = d["items"][1]["options"].index("$5,")
        text, _ = compose_span_reference(d, [{"text": d["items"][0]["text"]}, {"choice": "option", "option": k},
                                             {"text": d["items"][2]["text"]}])
        self.assertEqual(text, "it costs $5, ok")

    def test_shuffle_is_seeded(self):
        texts = ("one two three", "one too three", "one to three", "one 2 three")
        a = draft_of(*texts, seed=5)
        self.assertEqual(a, draft_of(*texts, seed=5))
        orders = {tuple(draft_of(*texts, seed=s)["items"][1]["options"]) for s in range(20)}
        self.assertGreater(len(orders), 1, "options are shuffled, not in family order")

    def test_identical_transcripts_have_no_spans(self):
        d = draft_of("all the same", "all the same", "All the same.")
        self.assertEqual([i["type"] for i in d["items"]], ["text"])

    def test_times_from_segments_or_position(self):
        segs = [{"s": 1000, "e": 3000, "text": "one two"}, {"s": 5000, "e": 6000, "text": "three"}]
        timed = tokens("one two three", segs)
        self.assertEqual([(t.start, t.end) for t in timed], [(1.0, 2.0), (2.0, 3.0), (5.0, 6.0)])
        # Segments that don't spell the transcript fall back to position x duration.
        fallback = tokens("one two three four", segs, dur=8.0)
        self.assertEqual([(t.start, t.end) for t in fallback], [(0.0, 2.0), (2.0, 4.0), (4.0, 6.0), (6.0, 8.0)])
        d = spans.build_draft([tokens("a b c", [{"s": 0, "e": 3000, "text": "a b c"}], 3.0),
                               tokens("a x c", [{"s": 0, "e": 3000, "text": "a x c"}], 3.0),
                               tokens("a b c", [{"s": 0, "e": 3000, "text": "a b c"}], 3.0)], 3.0, random.Random(0))
        span = d["items"][1]
        self.assertEqual((span["start_s"], span["end_s"]), (1.0, 2.0))

    def test_fillers_and_punctuation_drop_out(self):
        kb = drafting.keyboard_keys()
        toks = spans.hyp_tokens("Um, so — twenty 20 uh okay.", None, 6.0, kb)
        self.assertEqual([t.key for t in toks], ["so", "twenty", "twenty", "okay"])


class SharedMissTests(unittest.TestCase):
    norm = FakeNormalizer("keyboard-bench", "kb/test")

    def test_agreed_errors_count_spans_absorb(self):
        d = draft_of("the cat sat on the mat", "the cat sat in the mat", "the cat sat on the mat")
        # Reference agrees everywhere outside the span: no shared misses.
        self.assertEqual(spans.shared_misses("the cat sat upon the mat", d, self.norm)["errors"], 0)
        # All families agreed on "cat" but it was "hat": a shared miss (S); the span word doesn't count.
        out = spans.shared_misses("the hat sat upon the mat", d, self.norm)
        self.assertEqual((out["errors"], out["S"], out["agreement_ref_words"], out["ref_words"]), (1, 1, 5, 6))
        # A word every family missed inside an agreement region (D), and one they all invented (I).
        out = spans.shared_misses("the black cat sat on the mat", d, self.norm)
        self.assertEqual((out["D"], out["errors"]), (1, 1))
        out = spans.shared_misses("the sat on the mat", d, self.norm)
        self.assertEqual((out["I"], out["errors"]), (1, 1))

    def test_spans_cannot_swallow_words_of_their_neighbors(self):
        # Fix 10 ("red car / blue car"): every family heard "i saw a [red|bed] car" and missed "and a blue car".
        # An unbounded span wildcard would absorb "red car and a blue" and let the agreed "car" match the last
        # word: 0 shared misses. Anchored, bounded spans count the 4 missed words.
        d = draft_of("i saw a red car", "i saw a bed car", "i saw a red car")
        self.assertEqual([i["type"] for i in d["items"]], ["text", "span", "text"])
        out = spans.shared_misses("i saw a red car and a blue car", d, self.norm)
        self.assertEqual((out["errors"], out["D"], out["S"], out["I"]), (4, 4, 0, 0))
        # A wrong agreed word next to a span is still a substitution.
        d = draft_of("the blue car stopped", "the blue cart stopped", "the blue car stopped")
        out = spans.shared_misses("the red car stopped", d, self.norm)
        self.assertEqual((out["errors"], out["S"]), (1, 1))

    def test_unsure_reference_parts_are_excluded(self):
        d = draft_of("one two three four", "one two three four", "one two three four")
        out = spans.shared_misses(f"one {UNSURE_TOKEN} four", d, self.norm)
        self.assertEqual((out["errors"], out["ref_words"]), (0, 2))


class DraftCommandTests(AudioFixtures, unittest.TestCase):
    def test_drafts_from_three_families_without_naming_them(self):
        fx.add_recording(self.library, self.short)
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, exclude=False)
        v.sample(excerpt_s=20)
        app, env = fx.fake_app(self.tmp, {"cohere-2b": "so we met on tuesday", "parakeet": "So we met on Thursday.",
                                          "large-v3-v20240930_turbo": "so we met tuesday", "apple-speech": "so we met on tuesday"})
        with mock.patch.dict(os.environ, dict(env, FAKE_NOT_INSTALLED="apple-speech")):
            counts = drafting.draft(v, app, progress=lambda _: None)
        self.assertEqual((counts["drafted"], counts["transcripts ok"]), (1, 3))
        self.assertEqual(counts["engine not installed: apple-speech"], 1)
        (meta,) = v.excerpts()
        folder = v.excerpt_dir(meta["excerpt_id"])
        draft_text = (folder / "draft.json").read_text().lower()
        self.assertEqual([w for w in ENGINE_WORDS if w in draft_text], [])
        self.assertEqual(json.loads((folder / "draft-meta.json").read_text())["families"], ["cohere", "parakeet", "whisper"])
        self.assertEqual(sorted(p.name for p in (folder / "hyps").iterdir()),
                         ["cohere_cohere-2.0.json", "parakeet_fluid-speech-pro.json", "whisperkit_large-v3-v20240930_turbo.json"])
        # Already drafted: nothing to do; redraft only untouched excerpts.
        with mock.patch.dict(os.environ, env):
            self.assertEqual(drafting.draft(v, app, progress=lambda _: None)["excerpts to draft"], 0)

    def test_two_families_are_not_enough(self):
        fx.add_recording(self.library, self.short)
        v = V.Vault(self.tmp / "vault", self.library, salt=SALT, exclude=False)
        v.sample(excerpt_s=20)
        app, env = fx.fake_app(self.tmp, {"cohere-2b": "a b", "parakeet": "a c", "large-v3-v20240930_turbo": None})
        with mock.patch.dict(os.environ, dict(env, FAKE_NOT_INSTALLED="apple-speech")):
            counts = drafting.draft(v, app, progress=lambda _: None)
        self.assertEqual(counts["not enough families (< 3)"], 1)
        self.assertEqual(counts["transcripts failed"], 1)
        self.assertFalse(v.has(v.excerpts()[0]["excerpt_id"], "draft.json"))


if __name__ == "__main__":
    unittest.main()
