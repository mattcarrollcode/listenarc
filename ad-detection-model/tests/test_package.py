"""Candidate packaging binds actual export bytes and never marks a release qualified."""

import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads.package import artifact_digest, package, sha256, swift_resource_sha256


class PackageTests(unittest.TestCase):
    def test_swift_directory_hash_and_artifact_digest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "sub").mkdir()
            (root / "sub/a").write_bytes(b"A")
            (root / "b").write_bytes(b"B")
            import hashlib
            expected = hashlib.sha256(b"/b\0B\0/sub/a\0A\0").hexdigest()
            self.assertEqual(swift_resource_sha256(root), expected)
            manifest = {"schemaVersion": 1, "artifactID": "candidate", "runtime": "modernbert",
                        "model": {"path": "model.mlpackage", "sha256": expected},
                        "tokenizer": {"path": "tokenizer.json", "sha256": "a" * 64},
                        "configuration": {"path": "config.json", "sha256": "b" * 64},
                        "maxSequenceLength": 2048}
            self.assertEqual(len(artifact_digest(manifest)), 64)

    def test_fp16_requires_development_spans_no_worse_than_fp32(self):
        from text_ads.package import check_fp16_comparison
        fp32 = {"content_loss_fraction": 0.002, "ad_time_recall": 0.90}
        check_fp16_comparison({"episodes": 199, "fp32": fp32, "fp16": dict(fp32)})
        with self.assertRaisesRegex(ValueError, "worse"):
            check_fp16_comparison({"episodes": 199, "fp32": fp32,
                                   "fp16": {"content_loss_fraction": 0.003, "ad_time_recall": 0.90}})
        with self.assertRaisesRegex(ValueError, "too few"):
            check_fp16_comparison({"episodes": 3, "fp32": fp32, "fp16": dict(fp32)})

    def test_smoke_export_cannot_be_packaged_as_release_candidate(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            checkpoint = root / "best-model.safetensors"
            checkpoint.write_bytes(b"checkpoint")
            model = root / "model.mlpackage"
            model.mkdir()
            (model / "weights.bin").write_bytes(b"weights")
            export = root / "export.json"
            export.write_text(json.dumps({"kind": "modernbert-coreml-export",
                "smoke_only": True, "checkpoint_sha256": sha256(checkpoint),
                "sequence_length": 2048, "max_absolute_error": 0,
                "mean_absolute_error": 0, "files": {"weights.bin": sha256(model / "weights.bin")}}))
            calibration = root / "calibration.json"
            calibration.write_text(json.dumps({"stage": "calibration",
                "checkpoint_sha256": sha256(checkpoint),
                "selected": {"config": {"temperature": 1.0}},
                "duration_prior": {"count": 1}}))
            training = root / "config.json"
            training.write_text(json.dumps({"max_length": 2048, "overlap": 512}))
            policy = root / "policy.json"
            policy.write_text("{}")
            with self.assertRaisesRegex(ValueError, "export does not satisfy"):
                package(checkpoint=checkpoint, model_package=model, export_receipt=export,
                        calibration=calibration, training_config=training,
                        destination=root / "candidate", policy=policy)
            self.assertFalse((root / "candidate").exists())

    def test_timed_candidate_declares_time_features(self):
        import torch
        from unittest.mock import patch
        from safetensors.torch import save_file
        from text_ads import time_features
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            checkpoint = root / "best-model.safetensors"
            save_file({"w": torch.zeros(1)}, str(checkpoint), metadata={"schema": "modernbert-time-v1"})
            model = root / "model.mlpackage"
            model.mkdir()
            (model / "weights.bin").write_bytes(b"weights")
            spec = {"schema": time_features.SCHEMA, "digest": time_features.DIGEST,
                    "count": time_features.COUNT}
            def write_export(**overrides):
                (root / "export.json").write_text(json.dumps({"kind": "modernbert-coreml-export",
                    "smoke_only": False, "checkpoint_sha256": sha256(checkpoint),
                    "sequence_length": 2048, "max_absolute_error": 0, "mean_absolute_error": 0,
                    "schema": "modernbert-time-v1", "time_features": spec,
                    "files": {"weights.bin": sha256(model / "weights.bin")}, **overrides}))
            (root / "calibration.json").write_text(json.dumps({"stage": "calibration",
                "checkpoint_sha256": sha256(checkpoint),
                "selected": {"config": {"temperature": 1.0}}, "duration_prior": {"count": 1}}))
            (root / "config.json").write_text(json.dumps({"max_length": 2048, "overlap": 512}))
            (root / "policy.json").write_text("{}")
            backbone = root / "backbone"
            backbone.mkdir()
            (backbone / "tokenizer.json").write_text("{}")
            arguments = dict(checkpoint=checkpoint, model_package=model,
                             export_receipt=root / "export.json", calibration=root / "calibration.json",
                             training_config=root / "config.json", policy=root / "policy.json")
            with patch("text_ads.model.cached_backbone_path", return_value=backbone):
                write_export(schema="modernbert-text-v1")
                with self.assertRaisesRegex(ValueError, "architecture differs"):
                    package(destination=root / "wrong", **arguments)
                self.assertFalse((root / "wrong").exists())
                write_export()
                package(destination=root / "candidate", **arguments)
            runtime = json.loads((root / "candidate/config.json").read_text())
            self.assertEqual(runtime["schemaVersion"], 2)
            self.assertEqual(runtime["timeFeatures"], spec)


if __name__ == "__main__":
    unittest.main()
