"""CLI orchestration tests; small fixtures use the real human32 transcript shape."""

import json
import math
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads import grade
from text_ads.calibrate import file_sha256
from text_ads.decode import DecodeConfig, DurationPrior
from text_ads.package import swift_resource_sha256
import hashlib


class GradeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.root = self.home / "data"
        self.run = self.home / "run"
        self.out = self.home / "grade"
        self.human = self.root / "human32"
        self.corpus = self.root / "text-corpus-v1"
        self.tokenizer = self.home / "backbone" / "tokenizer.json"
        self.write(self.tokenizer, "tokenizer")
        checkpoint = self.write(self.run / "best-model.safetensors", "trained weights")
        self.write(self.run / "training-result.json", {"best_epoch": 1,
            "checkpoint_sha256": file_sha256(checkpoint)})
        self.write(self.run / "config.json", {"max_length": 2048, "overlap": 512})
        self.write(self.run / "calibration.json", {"stage": "calibration",
            "selected": {"config": DecodeConfig().__dict__}})
        corpus_rows = [{"episode_id": f"train-{i:04d}", "show": f"Training {i}",
                        "audio_sha256": f"training-audio-{i}", "episode_guid": f"training-guid-{i}"}
                       for i in range(1000)]
        for i in (0, 800, 900):
            row = corpus_rows[i]
            eid = row["episode_id"]
            word_ids = [f"{eid}:s0:w0", f"{eid}:s0:w1"]
            transcript = {"episode_id": eid, "segments": [{"words": [
                {"id": word_ids[0], "start": 0, "end": 1, "text": "Sponsor"},
                {"id": word_ids[1], "start": 1, "end": 2, "text": " message"}]}],
                "duration_seconds": 3}
            t = self.write(self.corpus / "transcripts" / f"{eid}.json", transcript)
            a = self.write(self.corpus / "annotations" / f"{eid}.json", {
                "episode_id": eid, "complete": True,
                "ads": [{"first_word_id": word_ids[0], "last_word_id": word_ids[1]}]})
            row["files"] = {"transcript": {"path": f"transcripts/{eid}.json", "sha256": file_sha256(t)},
                            "annotation": {"path": f"annotations/{eid}.json", "sha256": file_sha256(a)}}
        cm = self.write(self.corpus / "manifest.json", {"kind": "listenarc_text_corpus",
                                                            "records": corpus_rows})
        rows = []
        for i in range(32):
            eid = f"human-{i:02d}"
            transcript = {"audioDurationSec": 3.0, "segmentCount": 1, "segments": [{
                "index": 0, "start": 0, "end": 1, "text": "A sponsor",
                "words": [{"s": 0, "e": 0.5, "t": "A"},
                          {"s": 0.5, "e": 1, "t": " sponsor"}]}]}
            t = self.write(self.human / "transcripts" / f"{eid}.json", transcript)
            review = {"episode_id": eid, "complete": True, "audio_reviewed": True,
                      "audio_sha256": f"audio-{i}", "transcript_sha256": file_sha256(t),
                      "reviewed_ranges": [[0, 3]], "spans": [
                          {"id": f"ad-{i}", "break_id": "b1", "category": "host_read",
                           "start": 0, "end": 1}]}
            a = self.write(self.human / "reviews" / f"{eid}.json", review)
            rows.append({"episode_id": eid, "show": f"Show {i}", "duration_seconds": 3,
                         "audio_sha256": f"audio-{i}", "files": {
                             "transcript": {"path": f"transcripts/{eid}.json", "sha256": file_sha256(t)},
                             "annotation": {"path": f"reviews/{eid}.json", "sha256": file_sha256(a)}}})
        hm = self.write(self.human / "manifest.json", {"kind": "listenarc_human32_benchmark",
            "training_allowed": False, "calibration_allowed": False, "historically_exposed": True,
            "label_authority": "user_manual_reviews", "records": rows})
        frozen_roles = {"train": [r["episode_id"] for r in corpus_rows[:800]],
                        "selection": [r["episode_id"] for r in corpus_rows[800:900]],
                        "calibration": [r["episode_id"] for r in corpus_rows[900:]]}
        eligible_roles = {"train": ["train-0000"], "selection": ["train-0800"],
                          "calibration": ["train-0900"]}
        self.write(self.run / "split-audit.json", {
            "corpus_manifest_sha256": file_sha256(cm), "benchmark_manifest_sha256": file_sha256(hm),
            "frozen_roles": frozen_roles, "eligible_roles": eligible_roles})
        self.write(self.run / "inputs.json", {"kind": "modernbert-train-v1",
            "corpus_manifest_sha256": file_sha256(cm), "benchmark_manifest_sha256": file_sha256(hm),
            "eligible_roles": eligible_roles, "tokenizer_sha256": file_sha256(self.tokenizer)})
        self.write(self.run / "calibration.json", {"stage": "calibration",
            "selected": {"config": DecodeConfig().__dict__},
            "checkpoint_sha256": file_sha256(checkpoint),
            "corpus_manifest_sha256": file_sha256(cm),
            "benchmark_manifest_sha256": file_sha256(hm),
            "selection_ids": eligible_roles["selection"],
            "calibration_ids": eligible_roles["calibration"],
            "duration_prior": DurationPrior(math.log(2), 0.5, 1).__dict__,
            "benchmark_labels_used": False})

    def write(self, path, value):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value if isinstance(value, str) else json.dumps(value), encoding="utf-8")
        return path

    @staticmethod
    def fake_predict(model, episode, tokenizer, **options):
        return {"episode_id": episode.episode_id, "words": [
            {"id": w.id, "start": w.start, "end": w.end,
             "adness_logit": 6, "start_logit": 1, "end_logit": 1}
            for w in episode.words]}

    def freeze(self, calibration=True, **options):
        with patch.object(grade, "_tokenizer_path", return_value=self.tokenizer), \
             patch.object(grade, "_load_model", return_value=(object(), object(), "cpu")), \
             patch.object(grade, "_predict_episode", side_effect=self.fake_predict):
            return grade.freeze(root=self.root, run=self.run,
                                calibration_path=self.run / "calibration.json" if calibration else None,
                                out=self.out, **options)

    def test_prediction_receipt_precedes_review_access_and_scores_all_32(self):
        original_read = grade._read
        def guarded(path):
            if "reviews" in Path(path).parts:
                self.fail("freeze opened a manual review")
            return original_read(path)
        with patch.object(grade, "_read", side_effect=guarded):
            receipt_path = self.freeze()
        receipt = json.loads(receipt_path.read_text())
        self.assertEqual(len(receipt["prediction_ids"]), 32)
        self.assertEqual(receipt["inputs"]["predictions"]["sha256"], file_sha256(self.out / "predictions.json"))
        self.assertEqual(receipt["inputs"]["duration_prior"]["sha256"], file_sha256(self.out / "duration-prior.json"))
        self.assertEqual(json.loads((self.out / "export-status.json").read_text())["status"], "not_exported")
        result = grade.grade(receipt_path, root=self.root, out=self.out, bootstrap_samples=10)
        self.assertTrue(result["evaluation_complete"])
        self.assertEqual(result["micro"]["episodes"], 32)
        self.assertTrue((self.out / "metrics.json").exists())
        with self.assertRaises(FileExistsError):
            grade.grade(receipt_path, root=self.root, out=self.out)

    def test_missing_prediction_aborts_before_receipt(self):
        def partial(model, episode, tokenizer, **options):
            value = self.fake_predict(model, episode, tokenizer, **options)
            if episode.episode_id == "human-31":
                value["words"] = []
            return value
        with patch.object(grade, "_tokenizer_path", return_value=self.tokenizer), \
             patch.object(grade, "_load_model", return_value=(object(), object(), "cpu")), \
             patch.object(grade, "_predict_episode", side_effect=partial):
            with self.assertRaisesRegex(ValueError, "omitted episode words"):
                grade.freeze(root=self.root, run=self.run,
                             calibration_path=self.run / "calibration.json", out=self.out)
        self.assertFalse((self.out / "candidate-receipt.json").exists())
        self.assertFalse((self.out / "predictions.json").exists())

    def test_changed_checkpoint_or_calibration_blocks_freeze(self):
        (self.run / "best-model.safetensors").write_text("different")
        with self.assertRaisesRegex(ValueError, "checkpoint differs"):
            self.freeze()
        self.assertFalse(self.out.exists())
        self.write(self.run / "training-result.json", {"best_epoch": 1,
            "checkpoint_sha256": file_sha256(self.run / "best-model.safetensors")})
        self.write(self.run / "calibration.json", {"stage": "calibration",
            "selected": {"config": {"threshold": 99}}})
        with self.assertRaisesRegex(ValueError, "complete frozen decoder"):
            self.freeze()

    def test_debug_limited_training_run_cannot_be_graded(self):
        path = self.run / "config.json"
        config = json.loads(path.read_text())
        config["train_limit"] = 10
        self.write(path, config)
        with self.assertRaisesRegex(ValueError, "debug-limited"):
            self.freeze()

    def test_external_calibration_must_bind_roles_and_training_prior(self):
        path = self.run / "calibration.json"
        original = json.loads(path.read_text())
        wrong = dict(original, selection_ids=["human-00"])
        self.write(path, wrong)
        with self.assertRaisesRegex(ValueError, "calibration role membership"):
            self.freeze()
        self.write(path, dict(original, duration_prior={"count": 999}))
        with self.assertRaisesRegex(ValueError, "calibration duration prior"):
            self.freeze()
        self.write(path, original)
        with self.assertRaisesRegex(ValueError, "artifact points inside benchmark"):
            grade.freeze(root=self.root, run=self.run, out=self.home / "other-grade",
                         calibration_path=self.human / "reviews" / "human-00.json")

    def test_optional_corpus_provenance_can_be_absent(self):
        manifest_path = self.corpus / "manifest.json"
        manifest = json.loads(manifest_path.read_text())
        for row in manifest["records"]:
            row.pop("audio_sha256", None)
            row.pop("episode_guid", None)
        self.write(manifest_path, manifest)
        checksum = file_sha256(manifest_path)
        for path in (self.run / "inputs.json", self.run / "split-audit.json",
                     self.run / "calibration.json"):
            value = json.loads(path.read_text())
            value["corpus_manifest_sha256"] = checksum
            self.write(path, value)
        self.assertEqual(len(json.loads(self.freeze().read_text())["prediction_ids"]), 32)

    def test_export_receipt_binds_actual_coreml_files(self):
        package = self.home / "model.mlpackage"
        model_file = self.write(package / "Data" / "weights.bin", "weights")
        export = self.write(self.home / "export.json", {
            "kind": "modernbert-coreml-export", "smoke_only": False,
            "checkpoint_sha256": file_sha256(self.run / "best-model.safetensors"),
            "files": {"Data/weights.bin": file_sha256(model_file)}})
        receipt = self.freeze(export_receipt=export, model_package=package)
        self.assertEqual(json.loads(receipt.read_text())["model_package"]["files"],
                         {"Data/weights.bin": file_sha256(model_file)})
        model_file.write_text("changed")
        with self.assertRaisesRegex(ValueError, "changed benchmark file|Core ML package"):
            grade.grade(receipt, root=self.root, out=self.out)

    def test_same_show_under_different_id_blocks_benchmark(self):
        path = self.human / "manifest.json"
        manifest = json.loads(path.read_text())
        manifest["records"][0]["show"] = "TRAINING---0"
        self.write(path, manifest)
        with self.assertRaisesRegex(ValueError, "show identity overlap"):
            self.freeze()

    def test_input_conversion_uses_manual_asr_word_schema(self):
        row = json.loads((self.human / "manifest.json").read_text())["records"][0]
        episode = grade.benchmark_episode(row, self.human)
        self.assertEqual(episode.role, "benchmark")
        self.assertEqual(episode.words[1].text, " sponsor")
        self.assertEqual(episode.words[1].char_start, 2)
        self.assertEqual(episode.words[1].id, "human-00:s0:w1")
        self.assertEqual(sum(w.ad for w in episode.words), 0)

    def test_frozen_receipt_rejects_changed_prediction(self):
        receipt = self.freeze()
        (self.out / "predictions.json").chmod(0o644)
        (self.out / "predictions.json").write_text("[]")
        with self.assertRaisesRegex(ValueError, "changed frozen artifact"):
            grade.grade(receipt, root=self.root, out=self.out)

    def test_auto_calibrates_only_development_before_benchmark(self):
        original_read = grade._read
        def guarded(path):
            if "reviews" in Path(path).parts:
                self.fail("calibration/freeze opened a manual review")
            return original_read(path)
        with patch.object(grade, "_read", side_effect=guarded):
            receipt_path = self.freeze(calibration=False)
        calibration = json.loads((self.out / "calibration.json").read_text())
        self.assertEqual(calibration["stage"], "calibration")
        self.assertEqual(calibration["selection_ids"], ["train-0800"])
        self.assertEqual(calibration["calibration_ids"], ["train-0900"])
        self.assertFalse(calibration["benchmark_labels_used"])
        self.assertEqual(json.loads(receipt_path.read_text())["inputs"]["calibration_receipt"]["sha256"],
                         file_sha256(self.out / "calibration.json"))
        self.assertEqual(grade.grade(receipt_path, root=self.root, out=self.out,
                                     bootstrap_samples=10)["micro"]["episodes"], 32)

    def test_cli_run_orders_freeze_then_evaluate(self):
        receipt = self.out / "candidate-receipt.json"
        events = []
        def fake_freeze(**options):
            events.append("freeze")
            return receipt
        def fake_grade(receipt_path, **options):
            self.assertEqual(receipt_path, receipt)
            events.append("evaluate")
            return {"evaluation_complete": True, "benchmark_qualified": False,
                    "release_qualified": False}
        with patch.object(grade, "freeze", side_effect=fake_freeze), \
             patch.object(grade, "grade", side_effect=fake_grade):
            self.assertEqual(grade.main(["run", "--root", str(self.root), "--run", str(self.run),
                                         "--calibration", str(self.run / "calibration.json"),
                                         "--out", str(self.out)]), 0)
        self.assertEqual(events, ["freeze", "evaluate"])

    def shipping_fixture(self):
        package = self.home / "model.mlpackage"
        model_file = self.write(package / "Data" / "weights.bin", "weights")
        export = self.write(self.home / "export.json", {
            "kind": "modernbert-coreml-export", "smoke_only": False,
            "checkpoint_sha256": file_sha256(self.run / "best-model.safetensors"),
            "files": {"Data/weights.bin": file_sha256(model_file)}})
        source = self.freeze(export_receipt=export, model_package=package)
        harness_dir = self.home / "swift-harness"
        rows = json.loads((self.human / "manifest.json").read_text())["records"]
        original_predictions = {p["episode_id"]: p for p in json.loads((self.out / "predictions.json").read_text())}
        hashes = {}
        episode_entries = []
        for row in rows:
            eid = row["episode_id"]
            # Match EpisodeOutput.CodingKeys and ModernBERTDetectedInterval.CodingKeys.
            # Neither the new output nor the grader has legacy audio/freeze fields.
            swift = {"schema": "modernbert-swift-human32-prediction-v1",
                     "episode_id": eid, "source_candidate_receipt_sha256": file_sha256(source),
                     "artifact_digest": "artifact-1",
                     "transcript_sha256": row["files"]["transcript"]["sha256"],
                     "model_sha256": swift_resource_sha256(package),
                     "tokenizer_sha256": file_sha256(self.tokenizer),
                     "configuration_sha256": "config-1",
                     "prediction": {"textSHA256": "text-hash", "words": [], "tokens": [],
                                    "windows": [], "logits": {"adness": [], "starts": [], "ends": []},
                                    "adness": [], "intervals": [
                                        {"start": span["start"], "end": span["end"],
                                         "start_score": 0.9, "end_score": 0.9,
                                         "start_uncertainty": 0.1, "end_uncertainty": 0.1}
                                        for span in original_predictions[eid]["spans"]]}}
            filename = hashlib.sha256(eid.encode()).hexdigest() + ".json"
            path = self.write(harness_dir / "episodes" / filename, swift)
            hashes[eid] = file_sha256(path)
            episode_entries.append({"episode_id": eid, "path": str(path), "sha256": hashes[eid]})
        self.write(harness_dir / "predictions.json", list(original_predictions.values()))
        complete = self.write(harness_dir / "complete.json", {
            "schema": "modernbert-swift-human32-complete-v1",
            "source_candidate_receipt_sha256": file_sha256(source),
            "artifact_digest": "artifact-1", "episode_sha256": hashes})
        harness = self.write(harness_dir / "harness-receipt.json", {
            "kind": "listenarc-swift-coreml-human32-preview-v1", "schema_version": 1,
            "source_candidate_receipt_sha256": file_sha256(source),
            "predictions_sha256": file_sha256(harness_dir / "predictions.json"),
            "artifact_digest": "artifact-1",
            "device": {"physical": False, "model": "simulator", "os_version": "test"},
            "episodes": episode_entries})
        return source, harness

    def test_exact_swift_codable_schema_freezes_then_grades_without_legacy_fields(self):
        source, complete = self.shipping_fixture()
        shipping_out = self.home / "shipping-grade"
        original = grade._read
        def no_reviews(path):
            if "reviews" in Path(path).parts:
                self.fail("shipping freeze opened reviews")
            return original(path)
        with patch.object(grade, "_read", side_effect=no_reviews):
            receipt = grade.freeze_shipping(root=self.root, candidate_receipt=source,
                                            harness_receipt=complete, out=shipping_out)
        self.assertEqual(json.loads(receipt.read_text())["inference"]["path"], "Swift/CoreML")
        frozen_swift = json.loads((shipping_out / "swift-episodes" / "human-00.json").read_text())
        self.assertNotIn("audio_sha256", frozen_swift)
        self.assertNotIn("freeze_sha256", frozen_swift)
        self.assertEqual(frozen_swift["episode_id"], "human-00")
        result = grade.grade(receipt, root=self.root, out=shipping_out, bootstrap_samples=10)
        self.assertEqual(result["inference_path"], "Swift/CoreML")
        self.assertEqual(result["micro"]["episodes"], 32)
        self.assertFalse(result["release_qualified"])

    def test_shipping_tamper_and_missing_episode_rejected(self):
        source, complete = self.shipping_fixture()
        complete_path = complete.parent / "complete.json"
        value = json.loads(complete_path.read_text())
        value["episode_sha256"].pop("human-31")
        self.write(complete_path, value)
        with self.assertRaisesRegex(ValueError, "incomplete or unbound"):
            grade.freeze_shipping(root=self.root, candidate_receipt=source,
                                  harness_receipt=complete, out=self.home / "shipping-grade")
        self.assertFalse((self.home / "shipping-grade").exists())
        value["episode_sha256"]["human-31"] = file_sha256(complete.parent / "episodes" /
            (hashlib.sha256(b"human-31").hexdigest() + ".json"))
        self.write(complete_path, value)
        receipt = grade.freeze_shipping(root=self.root, candidate_receipt=source,
                                        harness_receipt=complete, out=self.home / "shipping-grade")
        frozen_path = self.home / "shipping-grade" / "swift-episodes" / "human-00.json"
        frozen_path.chmod(0o644)
        frozen_path.write_text("{}")
        with self.assertRaisesRegex(ValueError, "changed Swift episode receipt"):
            grade.grade(receipt, root=self.root, out=self.home / "shipping-grade")

    def test_shipping_rejects_compact_interval_disagreement_before_reviews(self):
        source, harness = self.shipping_fixture()
        predictions_path = harness.parent / "predictions.json"
        predictions = json.loads(predictions_path.read_text())
        predictions[0]["spans"] = [{"start": 1.0, "end": 2.0}]
        self.write(predictions_path, predictions)
        receipt = json.loads(harness.read_text())
        receipt["predictions_sha256"] = file_sha256(predictions_path)
        self.write(harness, receipt)
        with self.assertRaisesRegex(ValueError, "Swift intervals differ"):
            grade.freeze_shipping(root=self.root, candidate_receipt=source,
                                  harness_receipt=harness, out=self.home / "shipping-grade")
        self.assertFalse((self.home / "shipping-grade" / "candidate-receipt.json").exists())

    def test_shipping_rejects_wrong_source_receipt(self):
        source, harness = self.shipping_fixture()
        receipt = json.loads(harness.read_text())
        receipt["source_candidate_receipt_sha256"] = "0" * 64
        self.write(harness, receipt)
        with self.assertRaisesRegex(ValueError, "incomplete or unbound"):
            grade.freeze_shipping(root=self.root, candidate_receipt=source,
                                  harness_receipt=harness, out=self.home / "shipping-grade")


if __name__ == "__main__":
    unittest.main()
