"""Artifact and path helpers shared by matrix orchestration stages."""

from __future__ import annotations

import hashlib
import json
import os
import sys
import tempfile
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
    with Path(path).open(encoding="utf-8") as handle:
        return json.load(handle)


def write_json(path: Path, value: Any) -> None:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(dir=path.parent, prefix=path.name, suffix=".tmp")
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(value, handle, indent=2, sort_keys=True, allow_nan=False)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def sha256(path: Path) -> str:
    with Path(path).open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def stable_hash(value: Any) -> str:
    payload = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(payload).hexdigest()


def relative(path: Path) -> str:
    resolved = Path(path).resolve()
    try:
        return str(resolved.relative_to(REPOSITORY.resolve()))
    except ValueError:
        return str(resolved)
