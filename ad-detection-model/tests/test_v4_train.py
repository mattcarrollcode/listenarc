import copy
from pathlib import Path

import pytest

from admodel.v3_train import load_config
from admodel.v4_train import V4TrainingError, curated_ids, load_training_episodes, verify_clean_room


ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / "configs/minilm-v4.yaml"


@pytest.mark.corpus
def test_clean_room_manifest_matches_every_unique_curated_video():
    config = load_config(CONFIG)
    clean = verify_clean_room(ROOT, config)
    ids = curated_ids(clean["sourcePath"])
    assert len(ids) == 66
    assert clean["videoIds"] == ids
    episodes = load_training_episodes(ROOT, clean)
    assert {row["slug"] for row in episodes} == set(ids)
    assert all(row["partition"] == "train" for row in episodes)
    assert all(row["source"] == "youtube" for row in episodes)


def test_clean_room_rejects_previous_checkpoint():
    config = copy.deepcopy(load_config(CONFIG))
    config["base"] = "models/minilm-v3"
    with pytest.raises(V4TrainingError, match="stock"):
        verify_clean_room(ROOT, config)


def test_clean_room_missing_source_has_actionable_diagnostic(tmp_path: Path):
    config = copy.deepcopy(load_config(CONFIG))
    config["sourceList"] = str(tmp_path / "missing.txt")
    with pytest.raises(V4TrainingError, match="source list is missing or unreadable"):
        verify_clean_room(ROOT, config)
