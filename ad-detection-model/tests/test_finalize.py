import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads.finalize import finalize
from text_ads.package import artifact_digest, sha256


class FinalizeTests(unittest.TestCase):
    def make_campaign(self, directory, selected):
        campaign = Path(directory).resolve() / "campaign"
        campaign.mkdir()
        run = campaign / "winner"
        run.mkdir()
        (campaign / "campaign-result.json").write_text(json.dumps({"selected_run": selected}))
        (run / "config.json").write_text(json.dumps({"max_length": 128}))
        (run / "best-model.safetensors").write_bytes(b"checkpoint")
        (run / "training-result.json").write_text(json.dumps({
            "checkpoint_sha256": sha256(run / "best-model.safetensors")}))
        return campaign, run

    def test_relocated_relative_absolute_and_basename_select_local_child(self):
        for selected in ("winner", "runs/old-campaign/winner", "/old/cloud/campaign/winner"):
            with self.subTest(selected=selected), tempfile.TemporaryDirectory() as directory:
                campaign, run = self.make_campaign(directory, selected)
                before = (campaign / "campaign-result.json").read_bytes()
                with patch("text_ads.finalize._invoke", side_effect=RuntimeError("export reached")) as invoke:
                    with self.assertRaisesRegex(RuntimeError, "export reached"):
                        finalize(campaign)
                self.assertEqual(invoke.call_args.args[3], str(run / "best-model.safetensors"))
                self.assertEqual((campaign / "campaign-result.json").read_bytes(), before)

    def test_bad_or_missing_checkpoint_digest_stops_before_export(self):
        for result in ({}, {"checkpoint_sha256": "0" * 64}):
            with self.subTest(result=result), tempfile.TemporaryDirectory() as directory:
                campaign, run = self.make_campaign(directory, "winner")
                (run / "training-result.json").write_text(json.dumps(result))
                with patch("text_ads.finalize._invoke") as invoke:
                    with self.assertRaisesRegex(ValueError, "checkpoint digest"):
                        finalize(campaign)
                invoke.assert_not_called()

    def test_rejects_traversal_and_symlinked_child(self):
        for selected in ("../winner", "nested/../winner", ".", "", "/"):
            with self.subTest(selected=selected), tempfile.TemporaryDirectory() as directory:
                campaign, _ = self.make_campaign(directory, selected)
                with self.assertRaisesRegex(ValueError, "completed campaign child"):
                    finalize(campaign)
        with tempfile.TemporaryDirectory() as directory:
            campaign, run = self.make_campaign(directory, "winner")
            moved = Path(directory) / "moved"
            run.rename(moved)
            run.symlink_to(moved, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "completed campaign child"):
                finalize(campaign)

    def test_relocated_finalization_preserves_existing_receipts(self):
        with tempfile.TemporaryDirectory() as directory:
            campaign, run = self.make_campaign(directory, "/old/cloud/winner")
            (campaign / "selected-model.mlpackage").mkdir()
            (campaign / "selected-export.json").write_text("{}")
            grade = campaign / "human32-grade"
            grade.mkdir()
            (grade / "metrics.json").write_text("{}")
            candidate = campaign / "candidate"
            candidate.mkdir()
            manifest = {"schemaVersion": 1, "artifactID": "test", "runtime": "test",
                        "maxSequenceLength": 128, "qualification": {"qualified": False}}
            for name in ("model", "tokenizer", "configuration"):
                (candidate / name).write_text(name)
                manifest[name] = {"path": name, "sha256": sha256(candidate / name)}
            manifest["qualification"]["artifactDigest"] = artifact_digest(manifest)
            (candidate / "manifest.json").write_text(json.dumps(manifest))
            with patch("text_ads.finalize._invoke") as invoke:
                first = finalize(campaign)
                receipt = campaign / "finalize-result.json"
                old = {key: value.replace(str(campaign), "/old/cloud/campaign")
                       if isinstance(value, str) else value for key, value in first.items()}
                receipt.write_text(json.dumps(old))
                before = {p: p.read_bytes() for p in campaign.rglob("*.json")}
                self.assertEqual(finalize(campaign), first)
                self.assertEqual({p: p.read_bytes() for p in before}, before)
                invoke.assert_not_called()

    def test_refuses_debug_limited_run_before_export_or_benchmark_access(self):
        with tempfile.TemporaryDirectory() as directory:
            campaign = Path(directory)
            run = campaign / "seed-20260924-lr-1e-05"
            run.mkdir()
            (campaign / "campaign-result.json").write_text(json.dumps({"selected_run": str(run)}))
            (run / "training-result.json").write_text("{}")
            (run / "config.json").write_text(json.dumps({
                "train_limit": 1, "selection_limit": None, "max_length": 128}))
            (run / "best-model.safetensors").write_bytes(b"test")
            with self.assertRaisesRegex(ValueError, "debug-limited"):
                finalize(campaign)
            self.assertFalse((campaign / "selected-model.mlpackage").exists())

    def test_timing_campaign_refuses_text_ablation(self):
        for architecture, rejected in (("text", True), ("timed", False)):
            with self.subTest(architecture=architecture), tempfile.TemporaryDirectory() as directory:
                campaign, run = self.make_campaign(directory, "winner")
                (campaign / "campaign-result.json").write_text(json.dumps({
                    "kind": "modernbert-timing-campaign-v1", "selected_run": "winner"}))
                (run / "config.json").write_text(json.dumps({"max_length": 128,
                                                             "architecture": architecture}))
                with patch("text_ads.finalize._invoke", side_effect=RuntimeError("export reached")):
                    if rejected:
                        with self.assertRaisesRegex(ValueError, "timed baseline"):
                            finalize(campaign)
                    else:
                        with self.assertRaisesRegex(RuntimeError, "export reached"):
                            finalize(campaign)

    def test_refuses_selected_run_outside_campaign(self):
        with tempfile.TemporaryDirectory() as directory:
            campaign = Path(directory) / "campaign"
            campaign.mkdir()
            outside = Path(directory) / "outside"
            outside.mkdir()
            (outside / "training-result.json").write_text("{}")
            (campaign / "campaign-result.json").write_text(json.dumps({"selected_run": str(outside)}))
            with self.assertRaisesRegex(ValueError, "completed campaign child"):
                finalize(campaign)


if __name__ == "__main__":
    unittest.main()
