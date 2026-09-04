from __future__ import annotations

import hashlib
import json
from pathlib import Path

import pytest

from admodel.artifacts import (
    atomic_write_json,
    directory_size,
    file_sha256,
    tree_sha256_v3,
)
from admodel.paths import display_path, project_root, resolve_path


def test_paths_resolve_relative_inputs_and_keep_absolute_inputs(tmp_path: Path) -> None:
    root = project_root(tmp_path / "project")
    assert resolve_path(root, "data/input.json") == root / "data/input.json"
    absolute = (tmp_path / "outside.json").resolve()
    assert resolve_path(root, absolute) == absolute
    assert display_path(root / "data/input.json", root) == "data/input.json"
    assert display_path(absolute, root) == str(absolute)


def test_atomic_json_replaces_complete_artifact_and_cleans_staging(tmp_path: Path) -> None:
    destination = tmp_path / "nested/artifact.json"
    destination.parent.mkdir()
    destination.write_text('{"old": true}\n', encoding="utf-8")

    atomic_write_json(destination, {"new": "✓"}, ensure_ascii=False)

    assert json.loads(destination.read_text(encoding="utf-8")) == {"new": "✓"}
    assert list(destination.parent.glob(".*.part")) == []


def test_exclusive_atomic_json_never_overwrites_receipt(tmp_path: Path) -> None:
    receipt = tmp_path / "receipt.json"
    atomic_write_json(receipt, {"claim": 1}, overwrite=False)

    with pytest.raises(FileExistsError):
        atomic_write_json(receipt, {"claim": 2}, overwrite=False)

    assert json.loads(receipt.read_text(encoding="utf-8")) == {"claim": 1}
    assert list(tmp_path.glob(".*.part")) == []


def test_v3_tree_hash_retains_historical_encoding(tmp_path: Path) -> None:
    tree = tmp_path / "artifact"
    (tree / "sub").mkdir(parents=True)
    (tree / "b.txt").write_bytes(b"second")
    (tree / "sub/a.txt").write_bytes(b"first")
    expected = hashlib.sha256()
    for relative in ("b.txt", "sub/a.txt"):
        expected.update(relative.encode("utf-8"))
        expected.update(b"\0")
        expected.update(file_sha256(tree / relative).encode("ascii"))
        expected.update(b"\n")

    assert tree_sha256_v3(tree) == expected.hexdigest()
    assert directory_size(tree) == len(b"secondfirst")
    assert tree_sha256_v3(tree / "b.txt") == file_sha256(tree / "b.txt")
