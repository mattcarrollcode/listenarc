"""Pod source bundle: git archive + receipt, verified before setup, and commit identity."""

import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads import bundle, source


class BundleTests(unittest.TestCase):
    def test_create_extract_verify_and_detect_tampering(self):
        if not (bundle.REPOSITORY / ".git").exists():
            self.skipTest("needs a git checkout (Pods receive a git archive)")
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=bundle.REPOSITORY, text=True,
                              capture_output=True, check=True).stdout.strip()
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "bundle"
            receipt = bundle.create("HEAD", out)
            self.assertEqual(receipt["commit"], head)
            self.assertIn("ad-detection-model/text_ads/train.py", receipt["files"])
            self.assertFalse(any(name.startswith(".git") for name in receipt["files"]))
            root = Path(directory) / "listenarc"
            with tarfile.open(out / "source.tar.gz") as archive:
                archive.extractall(root, filter="data")
            bundle.verify(out / "SOURCE-RECEIPT.json", root, out / "source.tar.gz")
            (root / "ad-detection-model/corpus.py").write_text("changed")
            with self.assertRaisesRegex(ValueError, "missing or changed"):
                bundle.verify(out / "SOURCE-RECEIPT.json", root)
            with self.assertRaises(FileExistsError):
                bundle.create("HEAD", out)

    def test_source_commit_prefers_bundle_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "SOURCE-RECEIPT.json"
            path.write_text(json.dumps({"commit": "a" * 40}))
            with patch.dict("os.environ", {"LISTENARC_SOURCE_RECEIPT": str(path)}):
                self.assertEqual(source.source_commit(), "a" * 40)
            path.write_text(json.dumps({"commit": "short"}))
            with patch.dict("os.environ", {"LISTENARC_SOURCE_RECEIPT": str(path)}):
                with self.assertRaisesRegex(ValueError, "invalid commit"):
                    source.source_commit()


if __name__ == "__main__":
    unittest.main()
