"""Reproducibility metadata shared by every artifact-producing stage."""

from __future__ import annotations

import hashlib
import json
import os
import subprocess
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


def git_sha(project_root: str | os.PathLike[str]) -> str:
    try:
        return subprocess.check_output(
            ["git", "-C", str(project_root), "rev-parse", "HEAD"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return "unknown"


def stable_hash(value: Any) -> str:
    payload = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def file_sha256(path: str | os.PathLike[str]) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def manifest_hash(project_root: str | os.PathLike[str]) -> str:
    root = Path(project_root) / "data" / "manifests"
    digest = hashlib.sha256()
    if not root.exists():
        return "missing"
    for path in sorted(root.glob("*.json")):
        digest.update(path.name.encode("utf-8"))
        digest.update(path.read_bytes())
    return digest.hexdigest()


def config_hash(config: Any) -> str:
    if isinstance(config, (str, os.PathLike)):
        path = Path(config)
        if path.exists():
            return file_sha256(path)
    return stable_hash(config)


def metadata(project_root: str | os.PathLike[str], config: Any = None) -> dict[str, str]:
    return {
        "gitSha": git_sha(project_root),
        "configHash": config_hash(config if config is not None else {}),
        "manifestSha": manifest_hash(project_root),
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }


def write_sidecar(
    artifact: str | os.PathLike[str],
    project_root: str | os.PathLike[str],
    config: Any = None,
    extra: dict[str, Any] | None = None,
) -> Path:
    path = Path(artifact)
    sidecar = Path(str(path) + ".meta.json")
    payload: dict[str, Any] = metadata(project_root, config)
    if extra:
        payload.update(extra)
    sidecar.parent.mkdir(parents=True, exist_ok=True)
    sidecar.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return sidecar
