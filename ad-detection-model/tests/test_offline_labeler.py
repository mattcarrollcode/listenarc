import json
from pathlib import Path

from admodel.offline_labeler import infer_category


def test_offline_category_distinguishes_show_promotion_from_sponsor_copy():
    assert infer_category("Join us on Patreon for bonus episodes at patreon.com/show") == "selfPromo"
    assert infer_category("This message comes from Acme. Visit acme.com and use code SHOW.") == "programmaticSpot"
    assert infer_category("This is the love story of a real couple. Listen to the free audiobook now.") == "networkCrossPromo"


def test_offline_labeling_covers_all_silver_episodes():
    # The integration command writes to the project root, so this test only
    # checks the already-generated contract and avoids copying benchmark data.
    root = Path(__file__).parents[1]
    payload = json.loads((root / "data/manifests/labels-v1.json").read_text())
    episodes = json.loads((root / "data/manifests/episodes.json").read_text())
    expected = {
        row["slug"]
        for row in episodes
        if row.get("source") == "top100" and row.get("split") in {"train", "dev"}
    }
    assert len(payload) == 99
    assert {row["slug"] for row in payload} == expected
    assert all(row["labeler"].startswith("codex-offline-v1#") for row in payload)
    assert all("rationale" in block and block["rationale"] for row in payload for block in row["blocks"])
