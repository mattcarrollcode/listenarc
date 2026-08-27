import json
from pathlib import Path

from admodel.v4_runtime import _selected_rows, directory_size, release, tree_sha256, validate_release


ROOT = Path(__file__).resolve().parents[1]


def test_parity_selection_covers_each_curated_channel_once():
    rows = _selected_rows(ROOT)
    assert len(rows) == 6
    assert len({row["channel"] for row in rows}) == 6


def test_tree_hash_is_deterministic(tmp_path):
    (tmp_path / "value.json").write_text(json.dumps({"v": 4}))
    assert tree_sha256(tmp_path) == tree_sha256(tmp_path)
    assert directory_size(tmp_path) > 0


def test_release_is_explicitly_engineering_ready_but_not_quality_validated(tmp_path):
    checkpoint = tmp_path / "models/minilm-v4"
    artifact = checkpoint / "AdClassifier.mlpackage"
    reports = tmp_path / "reports"
    checkpoint.mkdir(parents=True)
    artifact.mkdir()
    reports.mkdir()
    (artifact / "model.mlmodel").write_text("fixture")
    (checkpoint / "training.json").write_text(json.dumps({
        "modelVersion": "v4", "curatedVideosUsed": 66, "previousCorpusRowsUsed": 0,
    }))
    (checkpoint / "vocab.txt").write_text("fixture")
    (reports / "020-v4-parity.json").write_text(json.dumps({"pass": True, "summary": {"maxAbsDiff": 0.001}}))
    (reports / "021-v4-benchmark.json").write_text(json.dumps({"pass": True, "latencySecPer60Min": 1.0}))
    (reports / "022-final-eval-v4.json").write_text(json.dumps({
        "status": "measured", "qualityValidated": True, "qualityGatePassed": False,
        "comparison": {"v4": {"adRecall": 0.8}},
    }))
    result = release(tmp_path)
    config = json.loads((tmp_path / "releases/adclassifier-v4/config.json").read_text())
    calibration = json.loads((tmp_path / "releases/adclassifier-v4/calibration.json").read_text())
    assert result["status"] == "released"
    assert config["engineeringReady"] is True
    assert config["qualityValidated"] is True
    assert config["qualityGatePassed"] is False
    assert calibration["calibration"]["knots"] == [[0.0, 0.0], [1.0, 1.0]]
    assert validate_release(tmp_path)["filesVerified"] == 9
