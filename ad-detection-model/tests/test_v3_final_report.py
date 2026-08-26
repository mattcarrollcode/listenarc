from __future__ import annotations

import json

from admodel.v3_final_report import _training_complete, build_report


def _training_metadata() -> dict[str, object]:
    return {
        "config": {"epochs": 3, "perDeviceBatch": 16, "gradientAccumulation": 2},
        "trainWindows": 2046,
        "devWindows": 1061,
        "metrics": {
            "global_steps": 192.0,
            "best_epoch": 2.0,
            "eval_loss": 0.1204476866,
            "eval_token_f1_ad": 0.8608407146,
            "train_loss": 0.0555709265,
            "optimizer": "adamw_torch",
        },
        "trainStats": {"windows": 2046},
        "devStats": {"windows": 1061},
    }


def test_training_metadata_requires_full_registered_update_count() -> None:
    metadata = _training_metadata()
    assert _training_complete(metadata)
    metadata["metrics"]["global_steps"] = 191.0  # type: ignore[index]
    assert not _training_complete(metadata)


def test_final_report_describes_completed_training(tmp_path) -> None:
    manifests = tmp_path / "data" / "manifests"
    manifests.mkdir(parents=True)
    (manifests / "splits-v3.json").write_text(
        json.dumps({"test": [], "power": {"actualTestBlocks": 0, "targetTestBlocks": 0}}),
        encoding="utf-8",
    )
    (manifests / "v3-accepted.json").write_text(json.dumps({"rows": []}), encoding="utf-8")
    checkpoint = tmp_path / "models" / "minilm-v3"
    checkpoint.mkdir(parents=True)
    (checkpoint / "training.json").write_text(
        json.dumps(_training_metadata()), encoding="utf-8"
    )

    report = build_report(tmp_path)

    assert "Epochs completed: 3/3" in report
    assert "Best development ad-token F1: 0.8608407146" in report
    assert "registered three-epoch run did not complete" not in report
    assert "subsequent registered run completed all configured epochs" in report
