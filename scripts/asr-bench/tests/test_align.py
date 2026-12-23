import random
import unittest
from unittest import mock

from asrbench import align, scoring


class AlignTests(unittest.TestCase):
    def test_long_recordings_align_the_same_on_every_core(self):
        rng = random.Random(3)
        texts = [[f"w{rng.randint(0, 400)}" for _ in range(300)] for _ in range(6)]
        pairs = [(ref, [w for w in ref if rng.random() > 0.1]) for ref in texts]
        alone = scoring.align_all(pairs)
        with mock.patch.object(scoring, "PARALLEL_ALIGNMENT", 0):
            self.assertEqual(scoring.align_all(pairs), alone)

    def test_matches_naive_dynamic_programming(self):
        rng = random.Random(11)
        vocab = [f"w{i}" for i in range(12)]
        for _ in range(400):
            ref = [rng.choice(vocab) for _ in range(rng.randint(0, 40))]
            hyp = [rng.choice(vocab) for _ in range(rng.randint(0, 40))]
            result = align.align(ref, hyp)
            cost = result.substitutions + result.deletions + result.insertions
            self.assertEqual(cost, align.naive_alignment_cost(ref, hyp))
            self.assertEqual(cost, align.distance(ref, hyp))
            self.assertEqual(result.hits + result.substitutions + result.deletions, len(ref))
            self.assertEqual(result.hits + result.substitutions + result.insertions, len(hyp))

    def test_long_transcript_with_a_dropout(self):
        ref = [f"w{i}" for i in range(3000)]
        hyp = ref[:1000] + ref[1500:]
        result = align.align(ref, hyp)
        self.assertEqual((result.deletions, result.substitutions, result.insertions), (500, 0, 0))
        self.assertIn("D" * 500, result.ops)

    def test_edges(self):
        self.assertEqual(align.align([], []).ops, "")
        self.assertEqual(align.align(["a"], []).deletions, 1)
        self.assertEqual(align.align([], ["a", "b"]).insertions, 2)



class WildcardAlignTests(unittest.TestCase):
    def test_without_wildcards_it_is_the_exact_alignment(self):
        rng = random.Random(11)
        for _ in range(200):
            ref = [rng.choice("abcd") for _ in range(rng.randint(0, 12))]
            hyp = [rng.choice("abcd") for _ in range(rng.randint(0, 12))]
            got = align.align_wildcards(ref, hyp, "*")
            self.assertEqual(got.substitutions + got.deletions + got.insertions, align.naive_alignment_cost(ref, hyp))
            self.assertEqual(got.hits + got.substitutions + got.deletions, len(ref))

    def test_wildcards_absorb_any_run_at_no_cost(self):
        result = align.align_wildcards("we met * at nine".split(), "we met on tuesday at nine".split(), "*")
        self.assertEqual((result.substitutions, result.deletions, result.insertions, result.hits), (0, 0, 0, 4))
        result = align.align_wildcards("the cat sat on the mat".split(), "the hat * the mat".split(), "*")
        self.assertEqual((result.substitutions, result.deletions, result.insertions), (1, 0, 0))
        self.assertEqual(align.align_wildcards(["*"], [], "*").ops, "w")


if __name__ == "__main__":
    unittest.main()
