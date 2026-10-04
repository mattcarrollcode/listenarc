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


def _fixture_repository(root: Path) -> str:
    """A two-file checkout, so the test archives kilobytes, not the real tree."""
    for name, text in {"ad-detection-model/text_ads/train.py": "print('train')\n",
                       "ad-detection-model/corpus.py": "print('corpus')\n",
                       "app/outside.txt": "not in the subtree\n"}.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)
    git = ["git", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
    subprocess.run(git + ["init", "-q"], cwd=root, check=True)
    subprocess.run(git + ["add", "."], cwd=root, check=True)
    subprocess.run(git + ["commit", "-q", "-m", "fixture"], cwd=root, check=True)
    return subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, text=True,
                          capture_output=True, check=True).stdout.strip()


class BundleTests(unittest.TestCase):
    def test_verify_rejects_a_symlinked_source_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            root = base / "listenarc"
            root.mkdir()
            outside = base / "outside"
            outside.mkdir()
            source_file = outside / "train.py"
            source_file.write_text("print('train')\n")
            (root / "ad-detection-model").symlink_to(outside, target_is_directory=True)
            receipt = base / "SOURCE-RECEIPT.json"
            receipt.write_text(json.dumps({"kind": "listenarc-source-bundle-v1", "commit": "a" * 40,
                "files": {"ad-detection-model/train.py": bundle._sha256(source_file)}}))
            with self.assertRaisesRegex(ValueError, "missing or changed"):
                bundle.verify(receipt, root)

    def test_create_extract_verify_and_detect_tampering(self):
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory) / "repository"
            repository.mkdir()
            head = _fixture_repository(repository)
            out = Path(directory) / "bundle"
            with patch.object(bundle, "REPOSITORY", repository):
                receipt = bundle.create("HEAD", out)
            self.assertEqual(receipt["commit"], head)
            self.assertEqual(set(receipt["files"]), {"ad-detection-model/text_ads/train.py",
                                                     "ad-detection-model/corpus.py"})
            root = Path(directory) / "listenarc"
            with tarfile.open(out / "source.tar.gz") as archive:
                archive.extractall(root, filter="data")
            bundle.verify(out / "SOURCE-RECEIPT.json", root, out / "source.tar.gz")
            (root / "ad-detection-model/corpus.py").write_text("changed")
            with self.assertRaisesRegex(ValueError, "missing or changed"):
                bundle.verify(out / "SOURCE-RECEIPT.json", root)
            with self.assertRaises(FileExistsError), patch.object(bundle, "REPOSITORY", repository):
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
