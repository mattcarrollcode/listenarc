from __future__ import annotations

import json
from pathlib import Path

from admodel.v3_evaluate import load_frozen_manifest


def test_checked_in_v3_manifest_is_frozen_and_powered() -> None:
    root = Path(__file__).resolve().parents[1]
    frozen = load_frozen_manifest(root / "data/manifests/splits-v3.json")
    assert frozen.payload["power"]["actualTestBlocks"] >= 75
    assert len(frozen.rows("test")) >= 4
    assert frozen.rows("calibration")
    assert frozen.rows("hard_negative")


def test_calibration_inputs_are_present_but_disjoint_from_training() -> None:
    root = Path(__file__).resolve().parents[1]
    episodes = json.loads((root / "data/manifests/v3-episodes.json").read_text())["rows"]
    labels = json.loads((root / "data/manifests/v3-labels.json").read_text())["episodes"]
    frozen = load_frozen_manifest(root / "data/manifests/splits-v3.json")
    by_partition = {
        name: {str(row["slug"]) for row in episodes if row["partition"] == name}
        for name in ("train", "dev", "calibration", "hard_negative")
    }
    assert by_partition["calibration"] == set(frozen.slugs("calibration"))
    assert by_partition["calibration"].isdisjoint(by_partition["train"] | by_partition["dev"])
    assert by_partition["calibration"] <= {str(row["slug"]) for row in labels}

