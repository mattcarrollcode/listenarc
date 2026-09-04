from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import os
import sys
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from .artifacts import atomic_write_json, file_sha256
from .v3_evaluate_validation import (
    SCHEMA_VERSION, FrozenManifest, OneShotViolation, V3EvaluationError,
    _is_sha256, canonical_json_sha256,
)

def _write_json_once(path: Path, payload: Mapping[str, Any]) -> None:
    try:
        atomic_write_json(path, payload, ensure_ascii=False, overwrite=False)
    except FileExistsError as exc:
        raise OneShotViolation(f"refusing to overwrite existing report {path}") from exc


def _file_sha256(path: Path) -> str:
    return file_sha256(path)


def _write_report_once(path: Path, payload: Mapping[str, Any]) -> None:
    _write_json_once(path, payload)
    _write_json_once(
        Path(str(path) + ".integrity.json"),
        {"schemaVersion": SCHEMA_VERSION, "reportSha256": _file_sha256(path)},
    )


def _verify_report_integrity(path: Path) -> None:
    sidecar = Path(str(path) + ".integrity.json")
    try:
        payload = json.loads(sidecar.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3EvaluationError(f"B0 integrity sidecar is missing or invalid: {sidecar}") from exc
    if not isinstance(payload, Mapping) or payload.get("reportSha256") != _file_sha256(path):
        raise V3EvaluationError("B0 report integrity hash does not match")


def _verify_frozen_gold(manifest: FrozenManifest, supplied: str | os.PathLike[str]) -> None:
    expected_path = manifest.payload.get("goldManifest")
    expected_sha = str(manifest.payload.get("goldSha256", "")).casefold()
    if not expected_path or not _is_sha256(expected_sha):
        raise V3EvaluationError("frozen manifest must bind goldManifest and goldSha256")
    bound = Path(str(expected_path))
    if not bound.is_absolute():
        bound = manifest.path.parent / bound
    supplied_path = Path(supplied).resolve()
    if supplied_path != bound.resolve():
        raise V3EvaluationError("gold path is not the one bound by the frozen manifest")
    try:
        payload = json.loads(supplied_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3EvaluationError("frozen gold file is missing or invalid") from exc
    if canonical_json_sha256(payload) != expected_sha:
        raise V3EvaluationError("frozen gold hash does not match")


def _canonical_receipt(manifest: FrozenManifest, stage: str) -> Path:
    return manifest.path.parent / ".v3-one-shot" / f"{manifest.content_sha256}-{stage}.json"


def claim_one_shot(receipt_path: str | os.PathLike[str], *, manifest_sha256: str, stage: str) -> dict[str, Any]:
    """Atomically claim a B0 or final test read.

    B0 and final intentionally use separate receipt paths: B0 is the
    pre-training reference read required by the plan, while the final model is
    the one-shot end-of-run read.  Re-running either stage with the same
    receipt is a protocol violation; there is no ``--force`` escape hatch.
    """

    normalized_manifest_sha = str(manifest_sha256).strip().casefold()
    if not _is_sha256(normalized_manifest_sha):
        raise V3EvaluationError("one-shot receipt requires a SHA-256 manifest hash")
    normalized_stage = str(stage).strip().casefold()
    if normalized_stage not in {"b0", "final"}:
        raise V3EvaluationError("one-shot receipt stage must be b0 or final")
    path = Path(receipt_path).resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "schemaVersion": SCHEMA_VERSION,
        "stage": normalized_stage,
        "manifestSha256": normalized_manifest_sha,
        "claimedAt": datetime.now(timezone.utc).isoformat(),
    }
    try:
        atomic_write_json(path, payload, ensure_ascii=False, overwrite=False)
    except FileExistsError as exc:
        raise OneShotViolation(f"test receipt already exists: {path}") from exc
    return payload
