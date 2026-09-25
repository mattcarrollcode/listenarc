"""Focused decoder, calibration-isolation and frozen manual-review tests."""

import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads.calibrate import assert_role, calibrate, file_sha256, freeze_candidate, select_decoder
from text_ads.decode import DecodeConfig, Word, fit_duration_prior, hysteresis, semi_markov
from text_ads.evaluate import _aggregate, _coverage, _episode, _matching, evaluate_frozen


class DecoderTests(unittest.TestCase):
    def words(self, scores, *, gap_at=None):
        return [Word(str(i), i + (10 if gap_at is not None and i >= gap_at else 0),
                     i + 0.8 + (10 if gap_at is not None and i >= gap_at else 0), score,
                     1 if score > 0 else 0, 1 if score > 0 else 0)
                for i, score in enumerate(scores)]

    def test_all_content_episode_edges_and_adjacent_ads(self):
        config = DecodeConfig(segment_penalty=1, duration_weight=0, boundary_weight=0, max_seconds=3)
        self.assertEqual(semi_markov(self.words([-2] * 7), config=config), [])
        self.assertEqual([(s.first_word_id, s.last_word_id) for s in semi_markov(
            self.words([2, 2, -5, 2, 2]), config=config)], [("0", "1"), ("3", "4")])
        self.assertEqual([(s.first_word_id, s.last_word_id) for s in semi_markov(
            self.words([2] * 5), config=DecodeConfig(segment_penalty=1, duration_weight=0,
                                                     boundary_weight=0, max_seconds=10))], [("0", "4")])

    def test_silence_gap_and_hysteresis(self):
        words = self.words([3, 3, 3, 3], gap_at=2)
        config = DecodeConfig(segment_penalty=1, duration_weight=0, boundary_weight=0, max_gap_seconds=2)
        self.assertEqual(len(semi_markov(words, config=config)), 2)
        self.assertEqual(len(hysteresis(words, config)), 2)

    def test_short_long_and_adjacent_creatives(self):
        config = DecodeConfig(segment_penalty=1, duration_weight=0, boundary_weight=0)
        self.assertEqual(len(semi_markov(self.words([3]), config=config)), 1)
        self.assertEqual(len(semi_markov(self.words([3] * 120), config=config)), 1)
        adjacent = [Word("a", 0, 1, 3, 1, 0), Word("b", 1, 2, 3, 0, 20),
                    Word("c", 2, 3, 3, 20, 0), Word("d", 3, 4, 3, 0, 1)]
        split = semi_markov(adjacent, config=DecodeConfig(segment_penalty=1, duration_weight=0,
                                                          boundary_weight=1))
        self.assertEqual([(s.first_word_id, s.last_word_id) for s in split], [("a", "b"), ("c", "d")])

    def test_invalid_and_training_prior_boundary(self):
        with self.assertRaises(ValueError):
            semi_markov([Word("a", 0, 1, 1), Word("a", 1, 2, 1)])
        row = {"episode_id": "train", "role": "train", "transcript": {"segments": [{"words": [
            {"id": "w0", "start": 0, "end": 1}, {"id": "w1", "start": 1, "end": 2}]}]},
            "annotation": {"complete": True, "ads": [{"first_word_id": "w0", "last_word_id": "w1"}]}}
        self.assertEqual(fit_duration_prior([row], benchmark_ids={"human"}, allowed_ids={"train"}).count, 1)
        row["episode_id"] = "human"
        with self.assertRaises(ValueError):
            fit_duration_prior([row], benchmark_ids={"human"}, allowed_ids={"train"})


class CalibrationTests(unittest.TestCase):
    def setUp(self):
        self.benchmark = {"kind": "listenarc_human32_benchmark", "training_allowed": False,
                          "records": [{"episode_id": "human"}]}

    def example(self, role="selection", eid="dev"):
        return {"episode_id": eid, "role": role, "words": [Word("w", 0, 1, 3)],
                "duration_seconds": 2, "ads": [{"start": 0, "end": 1}]}

    def test_selection_calibration_roles_and_determinism(self):
        grid = [DecodeConfig(segment_penalty=0, duration_weight=0), DecodeConfig(segment_penalty=100)]
        result = select_decoder([self.example()], grid, None, self.benchmark, allowed_ids={"dev"})
        self.assertTrue(result["safety_constraint_met"])
        self.assertEqual(result["selected"]["config"], grid[0].__dict__)
        calibrated = calibrate([self.example("calibration")], grid[0], None, self.benchmark,
                               allowed_ids={"dev"}, temperatures=(1,), thresholds=(0,))
        self.assertEqual(calibrated["selected"]["config"], grid[0].__dict__)

    def test_benchmark_never_fits_even_when_role_spoofed(self):
        for role in ("train", "selection", "calibration"):
            with self.assertRaises(ValueError):
                assert_role([self.example(role, "human")], role, self.benchmark, allowed_ids={"human"})
        with self.assertRaises(ValueError):
            select_decoder([self.example("selection", "human")], [DecodeConfig()], None,
                           self.benchmark, allowed_ids={"human"})


class ScoringTests(unittest.TestCase):
    def row(self):
        return {"episode_id": "human", "show": "Example", "duration_seconds": 100,
                "audio_sha256": "a", "files": {"transcript": {"sha256": "t"}}}

    def review(self):
        return {"episode_id": "human", "complete": True, "audio_reviewed": True,
                "audio_sha256": "a", "transcript_sha256": "t", "reviewed_ranges": [[0, 100]], "spans": [
                    {"id": "1", "break_id": "b1", "category": "host_read", "start": 10, "end": 20},
                    {"id": "2", "break_id": "b1", "category": "produced", "start": 20, "end": 30}]}

    def test_strict_completion_and_content_loss(self):
        ep = _episode(self.row(), {"spans": [{"start": 10, "end": 19}, {"start": 20, "end": 30},
                                               {"start": 40, "end": 45}]}, self.review())
        score = _aggregate([ep])
        self.assertEqual(score["ad_time_recall"], 19 / 20)
        self.assertEqual(score["content_loss_seconds"], 5)
        self.assertEqual(score["complete_ad_rate"], 0.5)
        self.assertEqual(score["complete_break_rate"], 0)
        self.assertEqual(score["false_skip_events_per_hour"], 36)
        self.assertEqual(score["unmatched_prediction_events"], 1)
        self.assertTrue(_coverage([ep], set())["blockers"])

    def test_fragmentation_and_missing_ad(self):
        ep = _episode(self.row(), {"spans": [{"start": 10, "end": 14}, {"start": 15, "end": 20}]}, self.review())
        score = _aggregate([ep])
        self.assertEqual(score["fragmented_ads"], 1)
        self.assertEqual(score["missed_ads"], 1)
        self.assertEqual(score["unmatched_truth_events"], 1)

    def test_chronological_matching_preserves_both_ads(self):
        truth = [{"start": 0, "end": 10}, {"start": 10, "end": 11}]
        self.assertEqual(_matching(truth, [(0, 1), (1, 11)]), ([(0, 0), (1, 1)], 0, 0))

    def test_coverage_requires_explicit_metadata_even_when_counts_pass(self):
        episodes = []
        for i in range(10):
            ads = []
            breaks = []
            if i < 5:
                for kind in ("host_read", "produced"):
                    ads.append({"episode_id": f"e{i}", "category": kind,
                                "creative_id": f"{kind}-{i}", "dynamic": kind == "host_read",
                                "seconds": 10 if kind == "host_read" else 30,
                                "covered_seconds": 10 if kind == "host_read" else 30})
                breaks.append({"ads": 2, "complete": True,
                               "missing_creative_ids": 0,
                               "creative_ids": [ad["creative_id"] for ad in ads]})
            episodes.append({"episode_id": f"e{i}", "show": f"New Show {i}", "ads": ads,
                             "breaks": breaks, "ad_free": not ads, "false_positive_episode": False,
                             "missing_break_id": 0})
        self.assertEqual(_coverage(episodes, set())["blockers"], [])
        episodes[0]["ads"][0]["creative_id"] = None
        episodes[0]["breaks"][0]["missing_creative_ids"] = 1
        self.assertTrue(any("lack explicit creative IDs" in item for item in _coverage(episodes, set())["blockers"]))
        episodes[0]["ads"][0]["creative_id"] = "host_read-0"
        episodes[0]["breaks"][0]["missing_creative_ids"] = 0
        episodes[0]["ads"][0]["dynamic"] = None
        self.assertTrue(any("boolean DAI status" in item for item in _coverage(episodes, set())["blockers"]))


class FrozenEvaluationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.base = self.root / "human32"
        self.base.mkdir()
        self.write("model.bin", "model")
        self.write("tokenizer.json", "tokenizer")
        self.write("export.bin", {"kind": "modernbert-export-status", "status": "not_exported",
                                  "checkpoint_sha256": file_sha256(self.root / "model.bin")})
        self.write("roles.json", {"roles": {"train": ["train"], "selection": [], "calibration": []},
                                  "eligible_roles": {"train": ["train"], "selection": [], "calibration": []}})
        self.write("code.py", "code")
        self.write("training.json", {"records": [{"episode_id": "train", "show": "Training"}]})
        transcript = self.write("human32/transcripts/human.json", {"segments": []})
        annotation = self.write("human32/review.json", {"episode_id": "human", "complete": True,
            "audio_reviewed": True, "audio_sha256": "audio", "transcript_sha256": file_sha256(transcript),
            "reviewed_ranges": [[0, 100]],
            "spans": [{"id": "ad", "break_id": "b", "category": "host_read", "start": 10, "end": 20}]})
        self.write("human32/manifest.json", {"kind": "listenarc_human32_benchmark",
            "training_allowed": False, "calibration_allowed": False, "historically_exposed": True,
            "label_authority": "user_manual_reviews", "records": [{"episode_id": "human", "show": "Example",
            "duration_seconds": 100, "audio_sha256": "audio", "files": {
                "transcript": {"path": "transcripts/human.json", "sha256": file_sha256(transcript)},
                "annotation": {"path": "review.json", "sha256": file_sha256(annotation)}}}]})
        self.write("calibration.json", {"stage": "calibration",
            "selected": {"config": DecodeConfig().__dict__},
            "checkpoint_sha256": file_sha256(self.root / "model.bin"),
            "corpus_manifest_sha256": file_sha256(self.root / "training.json"),
            "benchmark_manifest_sha256": file_sha256(self.base / "manifest.json"),
            "selection_ids": [], "calibration_ids": [], "benchmark_labels_used": False})
        self.write("predictions.json", [{"episode_id": "human", "transcript_sha256": file_sha256(transcript),
                                          "spans": [{"start": 10, "end": 20}]}])
        self.freeze()

    def write(self, relative, value):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return path

    def freeze(self):
        receipt = freeze_candidate(checkpoint=self.root / "model.bin", tokenizer=self.root / "tokenizer.json",
            export=self.root / "export.bin", corpus_manifest=self.root / "training.json",
            benchmark_manifest=self.base / "manifest.json", role_receipt=self.root / "roles.json",
            calibration_receipt=self.root / "calibration.json", decoder_config=DecodeConfig(),
            code_files=[self.root / "code.py"], predictions=self.root / "predictions.json", prediction_ids=["human"])
        self.write("receipt.json", receipt)

    def test_frozen_scoring_and_coverage_blockers(self):
        result = evaluate_frozen(self.root / "receipt.json", self.base, self.root / "training.json",
                                 output_dir=self.root / "report", expected_episodes=1, bootstrap_samples=20)
        self.assertTrue(result["evaluation_complete"])
        self.assertFalse(result["release_qualified"])
        self.assertEqual(result["micro"]["ad_time_recall"], 1)
        self.assertEqual(result["micro"]["complete_break_rate"], 1)
        self.assertTrue((self.root / "report" / "per-ad.json").exists())
        self.assertTrue((self.root / "report" / "per-episode.json").exists())
        self.assertEqual(json.loads((self.root / "report" / "per-episode.json").read_text())[0]["metrics"]["duration_seconds"], 100)
        self.assertIn("Ad ad", (self.root / "report" / "errors.md").read_text())
        self.assertIn("start_error_p95", result["bootstrap"]["confidence_95"])
        self.assertFalse(result["release_qualified"])

    def test_changed_prediction_or_review_rejected(self):
        self.write("predictions.json", [])
        with self.assertRaisesRegex(ValueError, "changed frozen artifact"):
            evaluate_frozen(self.root / "receipt.json", self.base, self.root / "training.json", expected_episodes=1)
        self.write("predictions.json", [{"episode_id": "human", "transcript_sha256": file_sha256(
            self.base / "transcripts/human.json"), "spans": []}])
        self.freeze()
        self.write("human32/review.json", {})
        with self.assertRaisesRegex(ValueError, "changed benchmark file"):
            evaluate_frozen(self.root / "receipt.json", self.base, self.root / "training.json", expected_episodes=1)

    def test_prediction_labels_and_missing_episode_rejected(self):
        data = json.loads((self.root / "predictions.json").read_text())
        data[0]["truth"] = []
        self.write("predictions.json", data)
        with self.assertRaisesRegex(ValueError, "contains labels"):
            self.freeze()
        del data[0]["truth"]
        data[0]["spans"][0]["manual_label"] = "ad"
        self.write("predictions.json", data)
        with self.assertRaisesRegex(ValueError, "unexpected fields or labels"):
            self.freeze()
        with self.assertRaises(ValueError):
            freeze_candidate(checkpoint=self.root / "model.bin", tokenizer=self.root / "tokenizer.json",
                export=self.root / "export.bin", corpus_manifest=self.root / "training.json",
                benchmark_manifest=self.base / "manifest.json", role_receipt=self.root / "roles.json",
                calibration_receipt=self.root / "calibration.json", decoder_config=DecodeConfig(),
                code_files=[self.root / "code.py"], predictions=self.root / "predictions.json", prediction_ids=[])

    def test_role_and_calibration_receipts_are_binding(self):
        self.write("roles.json", {"roles": {"train": ["human"], "selection": [], "calibration": []},
                                  "eligible_roles": {"train": ["human"], "selection": [], "calibration": []}})
        self.freeze()
        with self.assertRaisesRegex(ValueError, "role membership"):
            evaluate_frozen(self.root / "receipt.json", self.base, self.root / "training.json", expected_episodes=1)
        self.write("roles.json", {"roles": {"train": ["train"], "selection": [], "calibration": []},
                                  "eligible_roles": {"train": ["train"], "selection": [], "calibration": []}})
        self.write("calibration.json", {"selected": {"config": {"threshold": 99}}})
        self.freeze()
        with self.assertRaisesRegex(ValueError, "frozen decoder"):
            evaluate_frozen(self.root / "receipt.json", self.base, self.root / "training.json", expected_episodes=1)


if __name__ == "__main__":
    unittest.main()
