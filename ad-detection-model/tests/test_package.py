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


if __name__ == "__main__":
    unittest.main()
