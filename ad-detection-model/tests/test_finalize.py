import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads.finalize import finalize


class FinalizeTests(unittest.TestCase):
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
