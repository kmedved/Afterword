import unittest

from asrbench import scoring
from tests.helpers import normalizers, row, suite


def score(rows, hyps, **kwargs):
    kwargs.setdefault("meeteval", False)
    return scoring.score_run(suite(rows), hyps, normalizers(), **kwargs)


class FailureAccountingTests(unittest.TestCase):
    def test_missing_error_and_hypless_rows_are_full_deletions(self):
        rows = [row("a", "one two three"), row("b", "four five", cluster="c2"), row("c", "six", cluster="c3"),
                row("d", "seven eight", cluster="c4")]
        hyps = [{"id": "a", "hyp": "one two three"}, {"id": "b", "error": "decoder crashed"}, {"id": "d"}]
        s = score(rows, hyps)
        overall = s["groups"]["human-checked"]["keyboard-bench"]["overall"]
        self.assertEqual((overall["ref_words"], overall["D"], overall["S"], overall["I"]), (8, 5, 0, 0))
        self.assertAlmostEqual(overall["wer"], 62.5)
        self.assertEqual(overall["failed_clips"], 3)
        self.assertEqual({f["id"]: f["error"] for f in s["failures"]},
                         {"b": "decoder crashed", "c": "missing row", "d": "row has no hyp"})
        self.assertEqual(s["clips"]["c"]["counts"]["whisper-en"], [1, 0, 1, 0])

    def test_duplicate_rows_are_an_error(self):
        with self.assertRaisesRegex(scoring.ScoreError, "duplicate"):
            score([row("a", "x")], [{"id": "a", "hyp": "x"}, {"id": "a", "hyp": "y"}])

    def test_rows_outside_the_selection_are_an_error(self):
        with self.assertRaisesRegex(scoring.ScoreError, "not in this run's selection"):
            score([row("a", "x"), row("b", "y")], [{"id": "b", "hyp": "y"}], selection=["a"])
        with self.assertRaisesRegex(scoring.ScoreError, "not in the suite"):
            score([row("a", "x")], [], selection=["zzz"])

    def test_selection_limits_the_denominator(self):
        s = score([row("a", "x y"), row("b", "z")], [{"id": "a", "hyp": "x y"}], selection=["a"])
        self.assertEqual(s["clips_selected"], 1)
        self.assertEqual(s["groups"]["human-checked"]["keyboard-bench"]["overall"]["wer"], 0.0)


class NormalizerAndProvenanceTests(unittest.TestCase):
    def test_every_normalizer_is_scored_separately(self):
        s = score([row("a", "the colour red")], [{"id": "a", "hyp": "the color red"}])
        group = s["groups"]["human-checked"]
        self.assertEqual(group["keyboard-bench"]["overall"]["S"], 1)
        self.assertEqual(group["whisper-en"]["overall"]["S"], 0)
        self.assertEqual(s["normalizers"], {"keyboard-bench": "keyboard-bench/test", "whisper-en": "whisper-en/test"})

    def test_provenances_are_never_blended(self):
        rows = [row("a", "one two", provenance="human-checked"), row("b", "three four", provenance="silver", cluster="c2")]
        s = score(rows, [{"id": "a", "hyp": "one two"}, {"id": "b", "hyp": "three"}])
        self.assertEqual(set(s["groups"]), {"human-checked", "silver"})
        self.assertEqual(s["groups"]["human-checked"]["keyboard-bench"]["overall"]["wer"], 0.0)
        self.assertEqual(s["groups"]["silver"]["keyboard-bench"]["overall"]["wer"], 50.0)

    def test_engine_family_that_made_the_reference_is_excluded(self):
        rows = [row("a", "one", ref_produced_by="whisper", provenance="silver"), row("b", "two", cluster="c2")]
        hyps = [{"id": "a", "hyp": "one"}, {"id": "b", "hyp": "two"}]
        s = score(rows, hyps, engine_family="whisperkit")
        self.assertEqual(s["excluded"]["ids"], ["a"])
        self.assertIn("whisper", s["excluded"]["reason"])
        self.assertNotIn("silver", s["groups"])
        other = score(rows, hyps, engine_family="cohere")
        self.assertIsNone(other["excluded"])
        self.assertIn("silver", other["groups"])

    def test_mean_cluster_wer_weighs_clusters_equally(self):
        rows = [row("a", "w " * 9 + "w", cluster="big"), row("b", "x", cluster="small")]
        s = score(rows, [{"id": "a", "hyp": "w " * 9 + "w"}, {"id": "b", "hyp": "y"}])
        overall = s["groups"]["human-checked"]["keyboard-bench"]["overall"]
        self.assertAlmostEqual(overall["wer"], 100 / 11, places=2)
        self.assertAlmostEqual(overall["mean_cluster_wer"], 50.0)

    def test_strata_are_reported(self):
        rows = [row("a", "x", stratum="far"), row("b", "y", stratum="near", cluster="c2")]
        s = score(rows, [{"id": "a", "hyp": "x"}, {"id": "b", "hyp": "z"}])
        strata = s["groups"]["human-checked"]["keyboard-bench"]["strata"]
        self.assertEqual((strata["far"]["wer"], strata["near"]["wer"]), (0.0, 100.0))


class BehaviorCheckTests(unittest.TestCase):
    def test_text_on_silence_is_counted(self):
        rows = [row("s1", "", provenance="script", dur=60.0), row("s2", "", provenance="script", cluster="c2", dur=60.0)]
        s = score(rows, [{"id": "s1", "hyp": "thank you thank you"}, {"id": "s2", "hyp": ""}])
        self.assertEqual(s["nonspeech"]["silence"]["clips_with_text"], 1)
        self.assertEqual(s["nonspeech"]["inserted_words_per_minute"], 2.0)

    def test_repetition_loop_is_flagged_only_beyond_the_reference(self):
        self.assertTrue(scoring.repetition_loops("so so so so so so so".split(), ["so"]))
        self.assertTrue(scoring.repetition_loops(("thank you " * 5).split(), ["thanks"]))
        self.assertFalse(scoring.repetition_loops("no no no".split(), ["no", "no", "no"]))
        self.assertFalse(scoring.repetition_loops(("a b " * 5).split(), ("a b " * 5).split()))

    def test_long_dropouts_survive_insertions(self):
        self.assertEqual(scoring.long_dropouts("C" + "D" * 12 + "I" + "D" * 10 + "C"), [{"start_word": 1, "words": 22}])
        self.assertEqual(scoring.long_dropouts("D" * 19 + "C"), [])

    def test_dropout_found_in_a_real_alignment(self):
        ref = " ".join(f"w{i}" for i in range(60))
        hyp = " ".join(f"w{i}" for i in range(20)) + " " + " ".join(f"w{i}" for i in range(45, 60))
        s = score([row("a", ref)], [{"id": "a", "hyp": hyp}])
        self.assertEqual(s["long_dropouts"]["words"], 25)

    def test_meeteval_gets_speaker_segments(self):
        seen = {}

        def runner(payload):
            seen.update(payload)
            return {"meeteval": "test", "sessions": {"a": {"cpwer": {"errors": 1, "length": 4}, "tcpwer": {"errors": 2, "length": 4}}}}
        segments = [{"speaker": "A", "start": 0.0, "end": 1.0, "text": "hello there"},
                    {"speaker": "B", "start": 1.0, "end": 2.0, "text": "general kenobi"}]
        hyp = {"id": "a", "hyp": "hello there general kenobi",
               "segments": [{"s": 0, "e": 1000, "text": "hello there", "spk": "S1"}, {"s": 1000, "e": 2000, "text": "general kenobi", "spk": "S2"}],
               "turns": [{"spk": "S1", "s": 0, "e": 1000}]}
        s = scoring.score_run(suite([row("a", "hello there general kenobi", segments=segments)]), [hyp], normalizers(),
                              meeteval=True, meeteval_runner=runner)
        group = s["meeteval"]["groups"]["human-checked"]
        self.assertEqual((group["totals_pct"], group["failed_sessions"]), ({"cpwer": 25.0, "tcpwer": 50.0}, []))
        self.assertEqual(len(seen["ref"]), 2)
        self.assertEqual(seen["hyp"][1]["speaker"], "S2")
        self.assertEqual(seen["turns"][0]["end_time"], 1.0)
        plain = scoring.score_run(suite([row("a", "x")]), [{"id": "a", "hyp": "x"}], normalizers(), meeteval=True,
                                  meeteval_runner=runner)
        self.assertIn("no speaker output", plain["meeteval"]["status"])

    def test_failed_meetings_count_as_all_deleted_and_provenances_never_pool(self):
        # Fix 6: a meeting that failed still goes to MeetEval, as an empty hypothesis; each reference provenance
        # is scored separately.
        calls = []

        def runner(payload):
            calls.append(payload)
            return {"meeteval": "test", "sessions": {}}
        seg = [{"speaker": "A", "start": 0.0, "end": 1.0, "text": "hello there"}]
        rows = [row("ok", "hello there", segments=seg), row("broken", "hello there", cluster="c2", segments=seg),
                row("other", "hello there", cluster="c3", provenance="silver", segments=seg)]
        hyps = [{"id": "ok", "hyp": "hello there", "segments": [{"s": 0, "e": 1000, "text": "hello there", "spk": "S1"}]},
                {"id": "broken", "error": "decoder crashed"},
                {"id": "other", "hyp": "hello", "segments": [{"s": 0, "e": 1000, "text": "hello", "spk": "S1"}]}]
        s = scoring.score_run(suite(rows), hyps, normalizers(), meeteval=True, meeteval_runner=runner)
        self.assertEqual(set(s["meeteval"]["groups"]), {"human-checked", "silver"})
        self.assertEqual(len(calls), 2)
        human = next(c for c in calls if any(r["session_id"] == "ok" for r in c["ref"]))
        self.assertEqual({r["session_id"] for r in human["ref"]}, {"ok", "broken"})
        empty = [h for h in human["hyp"] if h["session_id"] == "broken"]
        self.assertEqual(empty, [{"session_id": "broken", "speaker": "none", "start_time": 0.0, "end_time": 0.0, "words": ""}])
        self.assertEqual(s["meeteval"]["groups"]["human-checked"]["failed_sessions"], ["broken"])
        self.assertEqual(s["meeteval"]["groups"]["silver"]["failed_sessions"], [])

    def test_silence_stays_out_of_wer_and_cluster_counts(self):
        # Fix 5: a silent clip is judged by the silence check, not WER, and isn't an independent WER cluster.
        rows = [row("a", "one two"), row("quiet", "", cluster="c2", provenance="human-checked")]
        s = score(rows, [{"id": "a", "hyp": "one two"}, {"id": "quiet", "hyp": "thank you"}])
        overall = s["groups"]["human-checked"]["keyboard-bench"]["overall"]
        self.assertEqual((overall["clusters"], overall["clips_without_reference_words"], overall["I"]), (1, 1, 0))
        self.assertEqual((overall["wer"], overall["mean_cluster_wer"]), (0.0, 0.0))
        self.assertEqual(s["nonspeech"]["silence"]["clips_with_text"], 1)

    def test_latency_with_failed_clips_reports_no_percentiles(self):
        # Fix 10: a latency workload with holes can't supply p50/p95.
        rows = [row("a", "x"), row("b", "y", cluster="c2")]
        s = score(rows, [{"id": "a", "hyp": "x", "dur": 2.0, "times_s": [1.0, 0.1, 0.1]}, {"id": "b", "error": "boom"}],
                  latency=True)
        self.assertEqual((s["timing"]["p50_ms"], s["timing"]["p95_ms"]), (None, None))
        self.assertIn("1 clips failed", s["timing"]["incomplete"])

    def test_latency_timing_drops_the_warm_up_repeat(self):
        t = scoring.timing_summary([{"dur": 2.0, "times_s": [1.0, 0.1, 0.1, 0.1]}], latency=True)
        self.assertEqual((t["p50_ms"], t["samples"]), (100.0, 3))
        t = scoring.timing_summary([{"dur": 60.0, "proc_s": 6.0}])
        self.assertEqual(t["minutes_per_hour"], 6.0)


if __name__ == "__main__":
    unittest.main()
