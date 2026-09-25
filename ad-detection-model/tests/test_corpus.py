"""Isolated stdlib tests: python -m unittest discover -s tests -v."""

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


MODULE = Path(__file__).resolve().parents[1] / "corpus.py"
SPEC = importlib.util.spec_from_file_location("standalone_corpus", MODULE)
corpus = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(corpus)


class CorpusTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.train = self.root / "text-corpus-v1"
        self.human = self.root / "human32"
        self.make_fixture()

    def write(self, base, relative, value):
        path = base / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(value if isinstance(value, bytes) else json.dumps(value).encode())
        return {"path": relative, "sha256": corpus.sha256(path)}

    def seal(self):
        self.write(self.train, "manifest.json", self.tm)
        self.write(self.human, "manifest.json", self.hm)
        for base in (self.train, self.human):
            self.write(base, "SHA256SUMS.json", {
                p.relative_to(base).as_posix(): corpus.sha256(p)
                for p in base.rglob("*") if p.is_file() and p.name != "SHA256SUMS.json"})

    def make_fixture(self):
        transcript = {"episode_id": "train", "audio_sha256": "a" * 64,
                      "status": "complete", "duration_seconds": 2,
                      "segments": [{"words": [
                          {"id": "train:s0:w0", "text": "hello", "start": 0, "end": 1},
                          {"id": "train:s0:w1", "text": "world", "start": 1, "end": 2}]}]}
        identity = corpus.transcript_identity(transcript)
        transcript["transcript_sha256"] = identity
        files = {"transcript": self.write(self.train, "transcripts/train.json", transcript)}
        for slot in ("primary", "independent"):
            files[slot + "_review"] = self.write(self.train, f"reviews/{slot}.json", {
                "episode_id": "train", "complete": True, "ads": []})
        self.annotation = {"episode_id": "train", "complete": True, "training_accepted": False,
                           "ads": [{"first_word_id": "train:s0:w0", "last_word_id": "train:s0:w1"}],
                           "transcript_sha256": identity,
                           "transcript_file_sha256": files["transcript"]["sha256"],
                           "source_review_sha256": {s: files[s + "_review"]["sha256"]
                                                    for s in ("primary", "independent")}}
        files["annotation"] = self.write(self.train, "annotations/train.json", self.annotation)
        files["asr_job"] = self.write(self.train, "asr/train.job.json", {
            "episode_id": "train", "status": "complete", "audio_sha256": "a" * 64,
            "transcript_sha256": identity})
        files["audio_deletion_receipt"] = self.write(self.train, "deleted/train.json", {
            "episode_id": "train", "status": "deleted", "audio_sha256": "a" * 64,
            "transcript_sha256": identity, "transcript_file_sha256": files["transcript"]["sha256"],
            "apple_job_file_sha256": files["asr_job"]["sha256"]})
        self.tm = {"schema_version": 1, "kind": "listenarc_text_corpus", "expected_episodes": 1,
                   "expected_shows": 1, "training_sources": ["this_manifest_only"], "records": [{
                       "episode_id": "train", "show": "Training Show", "episode_guid": "train-guid",
                       "audio_sha256": "a" * 64, "transcript_content_sha256": identity,
                       "source_metadata": {}, "quality_flags": [], "files": files}]}
        self.write(self.train, "provenance/file-map.json", [])
        audio = self.write(self.human, "reference-audio/human/episode.mp3", b"original audio")
        text = self.write(self.human, "transcripts/human.json", {"segments": []})
        source = {"id": "human", "audio": {"sha256": audio["sha256"]},
                  "transcript": {"sha256": text["sha256"]}}
        source_file = self.write(self.human, "originals/files/human/source.json", source)
        review = {"episode_id": "human", "complete": True, "audio_reviewed": True,
                  "audio_sha256": audio["sha256"], "transcript_sha256": text["sha256"],
                  "source_record_sha256": source_file["sha256"], "spans": [{"start": 0, "end": 1}]}
        review_file = self.write(self.human, "originals/files/human/review.json", review)
        original_row = {"episode_id": "human", "show": "Benchmark Show", "episode_guid": "human-guid",
                        "audio_sha256": audio["sha256"], "transcript_sha256": text["sha256"],
                        "source_sha256": source_file["sha256"], "review_sha256": review_file["sha256"]}
        original = {"training_allowed": False, "calibration_allowed": False, "future_use": "test_only",
                    "pristine_holdout": False, "records": {"human": original_row}}
        mf = self.write(self.human, "originals/human32-test-manifest.json", original)
        self.write(self.human, "originals/preservation-report.json", {
            "kind": "human32_recovery_copy", "count": 1, "manifest_sha256": mf["sha256"],
            "files": {f["path"].removeprefix("originals/"): f["sha256"]
                      for f in (mf, source_file, review_file)}})
        self.hm = {"schema_version": 1, "kind": "listenarc_human32_benchmark", "expected_episodes": 1,
                   "training_allowed": False, "calibration_allowed": False, "historically_exposed": True,
                   "label_authority": "user_manual_reviews", "records": [{
                       "episode_id": "human", "show": "Benchmark Show", "episode_guid": "human-guid",
                       "audio_sha256": audio["sha256"], "duration_seconds": 2,
                       "files": {"source_record": source_file, "annotation": review_file,
                                 "transcript": text, "reference_audio": audio}}]}
        self.seal()

    def validate(self):
        return corpus.validate(self.root, expected_episodes=1, expected_shows=1, expected_benchmark=1)

    def validate_training(self):
        return corpus.validate_training(self.root, expected_episodes=1,
                                        expected_shows=1, expected_benchmark=1)

    def test_training_scope_and_default_catalog_never_open_benchmark_labels(self):
        sys.path.insert(0, str(MODULE.parent))
        from text_ads.data import Catalog
        self.write(self.train, "provenance/full-1000-v3-roles.jsonl",
                   {"episode_id": "train", "split": "train"})
        self.seal()
        original_open = Path.open
        opened = set()

        def input_only(path, *args, **kwargs):
            if path.resolve().is_relative_to(self.human.resolve()):
                relative = path.resolve().relative_to(self.human.resolve()).as_posix()
                self.assertIn(relative, {"manifest.json", "transcripts/human.json"})
                opened.add(relative)
            return original_open(path, *args, **kwargs)

        with patch.object(Path, "open", input_only):
            self.assertTrue(self.validate_training()["ok"])
            Catalog(self.root, expected_episodes=1, expected_shows=1, expected_benchmark=1)
        self.assertEqual(opened, {"manifest.json", "transcripts/human.json"})

    def test_training_scope_accepts_only_restored_benchmark_inputs(self):
        for path in self.human.rglob("*"):
            if path.is_file() and path.relative_to(self.human).as_posix() not in {
                    "manifest.json", "SHA256SUMS.json", "transcripts/human.json"}:
                path.unlink()
        self.assertTrue(self.validate_training()["ok"])
        self.assertFalse(self.validate()["ok"])

    def test_training_scope_checks_training_inventory_and_provenance(self):
        for relative in ("annotations/train.json", "reviews/primary.json",
                         "provenance/file-map.json", "SHA256SUMS.json"):
            with self.subTest(relative=relative):
                path = self.train / relative
                before = path.read_bytes()
                path.write_text("{}")
                self.assertFalse(self.validate_training()["ok"])
                path.write_bytes(before)

    def test_training_scope_checks_benchmark_transcripts_and_isolation(self):
        path = self.human / "transcripts/human.json"
        before = path.read_bytes()
        path.write_text("{}")
        self.assertFalse(self.validate_training()["ok"])
        path.write_bytes(before)
        self.hm["records"][0]["show"] = "Training Show"
        self.seal()
        self.assertFalse(self.validate_training()["ok"])

    def test_training_scope_rejects_label_disguised_as_transcript_before_open(self):
        self.hm["records"][0]["files"]["transcript"] = self.hm["records"][0]["files"]["annotation"]
        self.seal()
        result = self.validate_training()
        self.assertFalse(result["ok"])
        self.assertTrue(any("transcript location" in e["message"] for e in result["errors"]))

    def change_annotation(self):
        self.tm["records"][0]["files"]["annotation"] = self.write(
            self.train, "annotations/train.json", self.annotation)
        self.seal()

    def test_valid_and_read_only(self):
        before = {str(p): (corpus.sha256(p), p.stat().st_mtime_ns)
                  for p in self.root.rglob("*") if p.is_file()}
        result = self.validate()
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["warnings"], [])
        self.assertEqual(before, {str(p): (corpus.sha256(p), p.stat().st_mtime_ns)
                                  for p in self.root.rglob("*") if p.is_file()})

    def test_corrupt_file_and_inventory(self):
        (self.train / "annotations/train.json").write_text("{}")
        self.assertFalse(self.validate()["ok"])

    def test_uninventoried_file(self):
        self.write(self.train, "unlisted.json", {})
        self.assertFalse(self.validate()["ok"])

    def test_historical_missing_and_mismatch_warn(self):
        del self.annotation["transcript_sha256"]
        self.annotation["source_review_sha256"]["primary"] = "b" * 64
        self.change_annotation()
        result = self.validate()
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["warning_counts"]["historical_review_hash_mismatch"], 1)
        self.assertEqual(result["warning_counts"]["historical_missing_binding"], 1)

    def test_wrong_present_transcript_binding_fails(self):
        self.annotation["transcript_sha256"] = "b" * 64
        self.change_annotation()
        self.assertFalse(self.validate()["ok"])

    def test_word_spans(self):
        for spans in ([{"first_word_id": "unknown", "last_word_id": "train:s0:w1"}],
                      [{"first_word_id": "train:s0:w1", "last_word_id": "train:s0:w0"}],
                      self.annotation["ads"] * 2):
            with self.subTest(spans=spans):
                self.annotation["ads"] = spans
                self.change_annotation()
                self.assertFalse(self.validate()["ok"])

    def test_semantic_hash_even_when_file_resealed(self):
        desc = self.tm["records"][0]["files"]["transcript"]
        t = corpus.read_json(self.train / desc["path"])
        t["segments"][0]["words"][0]["text"] = "altered"
        desc.update(self.write(self.train, desc["path"], t))
        self.seal()
        self.assertFalse(self.validate()["ok"])

    def test_missing_audio_warns_present_corrupt_audio_fails(self):
        path = self.human / self.hm["records"][0]["files"]["reference_audio"]["path"]
        path.unlink()
        result = self.validate()
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["warning_counts"]["reference_audio_missing"], 1)
        path.write_bytes(b"wrong audio")
        self.assertFalse(self.validate()["ok"])

    def test_benchmark_show_disjoint(self):
        self.tm["records"][0]["show"] = "BENCHMARK---SHOW"
        self.seal()
        self.assertFalse(self.validate()["ok"])

    def test_counts_cannot_be_weakened_by_manifest(self):
        self.tm["expected_episodes"] = 0
        self.seal()
        self.assertFalse(self.validate()["ok"])

    def test_recovery_hashes(self):
        (self.human / "originals/files/human/review.json").write_text("{}")
        self.seal()
        self.assertFalse(self.validate()["ok"])

    def test_file_map_hash(self):
        self.write(self.train, "provenance/file-map.json", [{"original_path": "/old/file",
                   "path": "annotations/train.json", "sha256": "b" * 64}])
        self.seal()
        self.assertFalse(self.validate()["ok"])

    def test_raw_asr_provenance_links(self):
        files = self.tm["records"][0]["files"]
        mapping = []
        raw_files = {}
        for suffix in (".json", ".metrics.json", ".state.json"):
            raw_files[suffix] = self.write(self.train, "raw/train" + suffix, {})
            mapping.append({"original_path": "/old/train" + suffix, **raw_files[suffix]})
        receipt = self.write(self.train, "raw/train.receipt.json", {
            "harness_output_sha256": raw_files[".json"]["sha256"],
            "metrics_sha256": raw_files[".metrics.json"]["sha256"],
            "state_sha256": raw_files[".state.json"]["sha256"]})
        mapping.append({"original_path": "/old/train.receipt.json", **receipt})
        self.write(self.train, "provenance/file-map.json", mapping)
        transcript = corpus.read_json(self.train / files["transcript"]["path"])
        transcript["harness_output_sha256"] = raw_files[".json"]["sha256"]
        files["transcript"].update(self.write(self.train, files["transcript"]["path"], transcript))
        job = corpus.read_json(self.train / files["asr_job"]["path"])
        job["harness_output_path"] = "/old/train.json"
        files["asr_job"].update(self.write(self.train, files["asr_job"]["path"], job))
        deletion = corpus.read_json(self.train / files["audio_deletion_receipt"]["path"])
        deletion.update(transcript_file_sha256=files["transcript"]["sha256"],
                        apple_job_file_sha256=files["asr_job"]["sha256"])
        files["audio_deletion_receipt"].update(self.write(
            self.train, files["audio_deletion_receipt"]["path"], deletion))
        self.annotation["transcript_file_sha256"] = files["transcript"]["sha256"]
        self.change_annotation()
        result = self.validate()
        self.assertTrue(result["ok"], result)
        mapping.pop()
        self.write(self.train, "provenance/file-map.json", mapping)
        self.seal()
        result = self.validate()
        self.assertFalse(result["ok"])
        self.assertTrue(any("ASR receipt" in e["message"] for e in result["errors"]))

    def test_required_file_missing(self):
        (self.train / "deleted/train.json").unlink()
        self.assertFalse(self.validate()["ok"])

    def test_invalid_json_is_machine_readable_failure(self):
        (self.train / "manifest.json").write_text('{"schema_version": 1, "schema_version": 1}')
        result = self.validate()
        self.assertFalse(result["ok"])
        self.assertIn("duplicate JSON key", result["errors"][0]["message"])

    def test_path_escape_and_symlink(self):
        self.tm["records"][0]["files"]["annotation"]["path"] = "../outside.json"
        self.seal()
        self.assertFalse(self.validate()["ok"])
        self.make_fixture()
        path = self.train / "annotations/train.json"
        path.unlink()
        path.symlink_to(self.train / "transcripts/train.json")
        self.assertFalse(self.validate()["ok"])

    def test_cli_json_and_exit_code(self):
        run = subprocess.run([sys.executable, "-B", str(MODULE), "--root", str(self.root)],
                             text=True, capture_output=True, check=False)
        self.assertEqual(run.returncode, 1)  # fixture is smaller than production counts
        self.assertFalse(json.loads(run.stdout)["ok"])
        self.assertEqual(run.stderr, "")
        with patch.object(corpus, "validate", return_value={"ok": True, "warnings": []}):
            with contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(corpus.main(["--root", str(self.root)]), 0)
            self.assertTrue(json.loads(output.getvalue())["ok"])


if __name__ == "__main__":
    unittest.main()
