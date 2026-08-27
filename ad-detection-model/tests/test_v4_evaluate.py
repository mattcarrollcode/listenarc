from pathlib import Path

from admodel.v3_evaluate import load_frozen_manifest
from admodel.v4_evaluate import verify_no_benchmark_leakage


ROOT = Path(__file__).resolve().parents[1]


def test_v4_curated_training_has_zero_frozen_v3_benchmark_overlap():
    manifest = load_frozen_manifest(ROOT / "data/manifests/splits-v3.json")
    assert verify_no_benchmark_leakage(ROOT, manifest) == {
        "train": 0, "dev": 0, "calibration": 0, "test": 0, "hard_negative": 0,
    }

