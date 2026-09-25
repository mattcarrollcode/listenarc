import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from text_ads.campaign import _rank


class CampaignTests(unittest.TestCase):
    def test_selection_rank_is_safety_constrained_and_uses_selected_epoch(self):
        with tempfile.TemporaryDirectory() as directory:
            run = Path(directory)
            result = {"best_epoch": 2, "history": [
                {"epoch": 1, "selection_safety_met": False, "selection_loss": 0.1,
                 "selection_metrics": {"ad_time_recall": 1.0, "complete_ad_rate": 1.0,
                                       "content_loss_fraction": 0.2}},
                {"epoch": 2, "selection_safety_met": True, "selection_loss": 0.9,
                 "selection_metrics": {"ad_time_recall": 0.8, "complete_ad_rate": 0.7,
                                       "content_loss_fraction": 0.0001}}]}
            (run / "training-result.json").write_text(json.dumps(result))
            rank = _rank(run)
            self.assertEqual(rank, (True, 0.8, 0.7, -0.0001, -0.9))


if __name__ == "__main__":
    unittest.main()
