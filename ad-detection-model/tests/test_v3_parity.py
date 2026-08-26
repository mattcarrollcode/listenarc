from __future__ import annotations

import json
from pathlib import Path

import pytest

from export.v3_parity import V3ParityError, _manifest_content_sha256, _rows


def _write(path: Path, payload: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, sort_keys=True) + "\n", encoding="utf-8")


def _manifest(*, include_test: bool = False) -> dict:
    payload = {
        "schemaVersion": 3,
        "status": "frozen",
        "dev": [{"slug": "episode", "lineCount": 1}],
        "calibration": [],
        "hard_negative": [],
        "test": [{"slug": "held-out", "lineCount": 1}] if include_test else [],
    }
    payload["contentSha256"] = _manifest_content_sha256(payload)
    return payload


def test_rows_bind_to_frozen_manifest_and_resolve_transcript(tmp_path: Path) -> None:
    root = tmp_path / "ad-detection-model"
    _write(root / "data/manifests/splits-v3.json", _manifest())
    _write(root / "data/manifests/episodes.json", [{"slug": "episode", "transcript": "data/t.json"}])
    _write(root / "data/t.json", {"segments": []})
    manifest, rows = _rows(
        root,
        root / "data/manifests/splits-v3.json",
        ("dev",),
    )
    assert manifest["status"] == "frozen"
    assert rows[0]["partition"] == "dev"
    assert rows[0]["transcriptPath"] == str(root / "data/t.json")


def test_rows_reject_frozen_test_partition(tmp_path: Path) -> None:
    root = tmp_path / "ad-detection-model"
    _write(root / "data/manifests/splits-v3.json", _manifest(include_test=True))
    _write(root / "data/manifests/episodes.json", [])
    with pytest.raises(V3ParityError, match="excludes the frozen test"):
        _rows(root, root / "data/manifests/splits-v3.json", ("test",))

