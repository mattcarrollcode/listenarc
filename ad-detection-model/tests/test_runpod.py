import io
import json
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads.runpod import digest, extract_training_archive, export, verify_return


class RunpodTests(unittest.TestCase):
    def archive(self, root, names):
        archive = root / "fixture.tar.gz"
        with tarfile.open(archive, "w:gz") as bundle:
            for name in names:
                member = tarfile.TarInfo(name)
                member.size = 2
                bundle.addfile(member, io.BytesIO(b"{}"))
        return archive

    def test_human_labels_and_originals_never_extracted(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = self.archive(root, ["human32/manifest.json", "human32/SHA256SUMS.json",
                "human32/transcripts/one.json", "human32/annotations/one.json",
                "human32/originals/private-review.json"])
            destination = root / "out"
            extract_training_archive(archive, destination, benchmark=True)
            self.assertEqual(sorted(str(p.relative_to(destination)) for p in destination.rglob("*.json")),
                ["human32/SHA256SUMS.json", "human32/manifest.json", "human32/transcripts/one.json"])

    def test_archive_traversal_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = self.archive(root, ["text-corpus-v1/../../escape"])
            with self.assertRaisesRegex(ValueError, "unsafe archive"):
                extract_training_archive(archive, root / "out")

    def test_archive_link_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "link.tar.gz"
            with tarfile.open(archive, "w:gz") as bundle:
                member = tarfile.TarInfo("text-corpus-v1/link")
                member.type = tarfile.SYMTYPE
                member.linkname = "/tmp"
                bundle.addfile(member)
            with self.assertRaisesRegex(ValueError, "non-regular"):
                extract_training_archive(archive, root / "out")

    def test_export_roundtrip_excludes_optimizer_states(self):
        with tempfile.TemporaryDirectory() as directory:
            campaign = Path(directory) / "campaign"
            campaign.mkdir()
            rows = []
            for index in range(4):
                run = campaign / f"seed-{index}"
                run.mkdir()
                (run / "best-model.safetensors").write_bytes(b"fixture")
                (run / "training-state.pt").write_bytes(b"optimizer")
                (run / "training-result.json").write_text(json.dumps({
                    "checkpoint_sha256": digest(run / "best-model.safetensors")}))
                rows.append({"path": str(run)})
            (campaign / "campaign-result.json").write_text(json.dumps({
                "runs": rows, "selected_run": rows[0]["path"]}))
            with patch("text_ads.runpod.tarfile.open", side_effect=OSError("interrupted export")):
                with self.assertRaisesRegex(OSError, "interrupted export"):
                    export(campaign)
            self.assertTrue((campaign / "return-SHA256SUMS.json").exists())
            export(campaign)  # Reuses the verified inventory after interruption.
            verify_return(campaign)
            with tarfile.open(campaign.parent / "campaign-return.tar.gz") as bundle:
                self.assertFalse(any(name.endswith(".pt") for name in bundle.getnames()))
                self.assertEqual(sum(name.endswith(".safetensors") for name in bundle.getnames()), 4)
            (campaign / "seed-0/best-model.safetensors").write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                verify_return(campaign)


if __name__ == "__main__":
    unittest.main()
