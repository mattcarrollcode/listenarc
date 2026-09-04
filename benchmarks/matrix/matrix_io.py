"""Artifact and path helpers shared by matrix orchestration stages."""

from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path
from typing import Any


MATRIX_ROOT = Path(__file__).resolve().parent
REPOSITORY = MATRIX_ROOT.parents[1]
MODEL_ROOT = REPOSITORY / "ad-detection-model"
MODEL_SOURCE = MODEL_ROOT / "src"
GENERATED = MATRIX_ROOT / "generated"
RESULTS = MATRIX_ROOT / "results"
MANIFEST = MODEL_ROOT / "data/manifests/splits-v3.json"
GOLD = MODEL_ROOT / "data/manifests/v3-gold.json"
SHIPPED_POLICY = REPOSITORY / "app/ListenArc/Resources/AdModel/engine-policy.json"

PARSERS = ("none", "v1", "v2", "v3")
MODELS = ("none", "v1", "v2", "v3", "v4")
POLICIES = ("passthrough", "semicrf")
THRESHOLDS = (0.50, 0.60, 0.70, 0.80, 0.88, 0.92, 0.96, 0.98, 0.99)
FITTED_SLUGS = ("indicator", "everyday-things", "p1-matt-tommy", "waveform")
PARSER_COMMITS = {"v1": "8e79591", "v2": "ed2e26a", "v3": "709a5ae"}
MODEL_CHECKPOINTS = {
    "v1": "models/minilm-aug",
    "v2": "models/minilm-aug-v2",
    "v3": "models/minilm-v3",
    "v4": "models/minilm-v4",
}
MODEL_CALIBRATION = {"v3": "models/minilm-v3/calibration.json"}


class MatrixError(RuntimeError):
    """A matrix stage could not preserve the benchmark contract."""


def import_admodel() -> None:
    source = str(MODEL_SOURCE)
    if source not in sys.path:
        sys.path.insert(0, source)


def read_json(path: Path) -> Any:
    import_admodel()
    from admodel.artifacts import read_json as read_artifact

    return read_artifact(path)


def write_json(path: Path, value: Any) -> None:
    import_admodel()
    from admodel.artifacts import atomic_write_json

    atomic_write_json(path, value)


def sha256(path: Path) -> str:
    import_admodel()
    from admodel.artifacts import file_sha256

    return file_sha256(path)


def stable_hash(value: Any) -> str:
    payload = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(payload).hexdigest()


def relative(path: Path) -> str:
    import_admodel()
    from admodel.paths import display_path

    return display_path(path, REPOSITORY)
