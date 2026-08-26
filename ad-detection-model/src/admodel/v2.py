"""Shared helpers for the lexical-blind v2 corpus.

The v2 work order deliberately keeps its annotation contract separate from the
legacy labeler.  This module contains only local file/schema helpers: it never
loads detector output while an annotation is being prepared.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import re
from datetime import datetime
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from .provenance import write_sidecar
from .schema import AdBlock, SchemaError, Transcript, read_transcript, write_json


V2_LABELS = "data/manifests/labels-v2.json"
V2_NOVELTY = "data/manifests/novelty-v2.json"
V2_SPLITS = "data/manifests/splits-v2.json"
TOP100_COUNT = 99
CHUNK_LINES = 200
TIME_TOLERANCE_SEC = 0.05
NOVELTY_IOU = 0.5
V2_CATEGORIES = {
    "hostReadSponsor",
    "programmaticSpot",
    "selfPromo",
    "networkCrossPromo",
}


def project_root(value: str | os.PathLike[str] = ".") -> Path:
    return Path(value).resolve()


def resolve_path(root: Path, value: str | os.PathLike[str]) -> Path:
    path = Path(value)
    return path if path.is_absolute() else (root / path).resolve()


def read_episode_manifest(root: Path) -> list[dict[str, Any]]:
    path = root / "data" / "manifests" / "episodes.json"
    payload = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(payload, list):
        raise SchemaError(f"{path}: expected an episode list")
    result = [dict(row) for row in payload if isinstance(row, Mapping)]
    if len(result) != len(payload):
        raise SchemaError(f"{path}: every episode must be an object")
    return result


def episode_rows(
    root: Path,
    *,
    source: str = "top100",
    include_gold: bool = False,
) -> list[dict[str, Any]]:
    """Return the annotation catalog in deterministic rank order.

    The normal labeling catalog is the 99 silver/top100 episodes.  Calibration
    can opt into the four gold episodes without changing the default status
    denominator or the order of the silver corpus.
    """

    rows = read_episode_manifest(root)
    if source not in {"top100", "gold", "all"}:
        raise ValueError("source must be top100, gold, or all")
    selected: list[dict[str, Any]] = []
    for row in rows:
        tier = str(row.get("tier", ""))
        if source == "top100" and tier != "silver":
            continue
        if source == "gold" and tier != "gold":
            continue
        if source == "all" and tier not in {"silver", "gold"}:
            continue
        if not include_gold and source == "all" and tier == "gold":
            continue
        if str(row.get("source", "")) == "top100" and row.get("status") not in {None, "ready"}:
            continue
        selected.append(row)
    return sorted(
        selected,
        key=lambda row: (
            0 if row.get("tier") == "silver" else 1,
            int(row.get("rank") or 10**9),
            str(row.get("slug", "")),
        ),
    )


def episode_by_slug(root: Path, slug: str) -> dict[str, Any]:
    for row in read_episode_manifest(root):
        if str(row.get("slug")) == slug:
            return row
    raise SchemaError(f"unknown episode slug: {slug}")


def transcript_for_row(root: Path, row: Mapping[str, Any]) -> Transcript:
    slug = str(row.get("slug", ""))
    if not slug:
        raise SchemaError("episode row has no slug")
    transcript_path = resolve_path(root, str(row.get("transcript", "")))
    return read_transcript(transcript_path, slug)


def labels_path(root: Path, value: str | os.PathLike[str] | None = None) -> Path:
    return resolve_path(root, value or V2_LABELS)


def read_v2_labels(root: Path, value: str | os.PathLike[str] | None = None) -> list[dict[str, Any]]:
    path = labels_path(root, value)
    if not path.exists():
        return []
    payload = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(payload, list):
        raise SchemaError(f"{path}: labels-v2 must be a JSON list")
    result: list[dict[str, Any]] = []
    seen: set[str] = set()
    for number, row in enumerate(payload):
        if not isinstance(row, Mapping):
            raise SchemaError(f"{path}: entry {number} is not an object")
        copied = dict(row)
        slug = str(copied.get("slug", ""))
        if not slug:
            raise SchemaError(f"{path}: entry {number} has no slug")
        if slug in seen:
            raise SchemaError(f"{path}: duplicate slug {slug}")
        seen.add(slug)
        result.append(copied)
    return result


def labels_by_slug(root: Path, value: str | os.PathLike[str] | None = None) -> dict[str, dict[str, Any]]:
    return {str(row["slug"]): row for row in read_v2_labels(root, value)}


def protocol_text(plan_path: str | os.PathLike[str]) -> str:
    """Extract the exact labeling section used for the protocol hash."""

    text = Path(plan_path).read_text(encoding="utf-8")
    match = re.search(r"(?ms)^## 3\. Ground rules for labeling\n.*?(?=^## 4\. Data formats\n)", text)
    if not match:
        raise SchemaError(f"{plan_path}: could not locate section 3")
    return match.group(0)


def protocol_sha(root: Path, plan_path: str | os.PathLike[str] | None = None) -> str:
    candidate = resolve_path(root, plan_path) if plan_path else (root.parent / "plans" / "AD-DETECTION-MODEL-FIX.md")
    if not candidate.exists():
        return ""
    return hashlib.sha256(protocol_text(candidate).encode("utf-8")).hexdigest()


def _finite_number(value: Any, field: str, context: str) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError) as exc:
        raise SchemaError(f"{context}: {field} must be numeric") from exc
    if not math.isfinite(result):
        raise SchemaError(f"{context}: {field} must be finite")
    return result


def interval_iou(a_start: float, a_end: float, b_start: float, b_end: float) -> float:
    intersection = max(0.0, min(a_end, b_end) - max(a_start, b_start))
    union = max(a_end, b_end) - min(a_start, b_start)
    return intersection / union if union > 0.0 else 0.0


def block_from_v2(raw: Mapping[str, Any], *, context: str = "block") -> AdBlock:
    return AdBlock(
        start=_finite_number(raw["startSec"], "startSec", context),
        end=_finite_number(raw["endSec"], "endSec", context),
        start_line=int(raw["startLine"]),
        end_line=int(raw["endLine"]),
        category=str(raw.get("category", "")),
        advertisers=tuple(str(value) for value in raw.get("advertisers", [])),
        confidence=_finite_number(raw["confidence"], "confidence", context)
        if raw.get("confidence") is not None
        else None,
        rationale=str(raw.get("rationale", "")),
    )


def validate_label_entry(
    entry: Mapping[str, Any],
    transcript: Transcript,
    *,
    expected_slug: str | None = None,
    expected_protocol: str | None = None,
    tolerance: float = TIME_TOLERANCE_SEC,
) -> dict[str, Any]:
    """Validate and normalize one manual annotation entry.

    ``startLine`` and ``endLine`` are inclusive.  The timestamp fields are
    intentionally checked against the transcript rather than trusted from the
    submitted JSON; this is the projection-bug guard used by W1 and W5.
    """

    if not isinstance(entry, Mapping):
        raise SchemaError("label entry must be an object")
    slug = str(entry.get("slug", ""))
    if expected_slug is not None and slug != expected_slug:
        raise SchemaError(f"label entry slug {slug!r} does not match {expected_slug!r}")
    if not slug:
        raise SchemaError("label entry: missing slug")
    if str(entry.get("labeler", "")).strip() == "":
        raise SchemaError(f"{slug}: labeler is required")
    submitted_protocol = str(entry.get("protocolSha", ""))
    if not re.fullmatch(r"[0-9a-fA-F]{64}", submitted_protocol):
        raise SchemaError(f"{slug}: protocolSha must be a SHA-256 hex digest")
    if expected_protocol and submitted_protocol.casefold() != expected_protocol.casefold():
        raise SchemaError(f"{slug}: protocolSha does not match the labeling protocol")
    labeled_at = str(entry.get("labeledAt", ""))
    if not labeled_at:
        raise SchemaError(f"{slug}: labeledAt is required")
    try:
        datetime.fromisoformat(labeled_at.replace("Z", "+00:00"))
    except ValueError as exc:
        raise SchemaError(f"{slug}: labeledAt must be ISO-8601") from exc
    ad_free = entry.get("adFree")
    if not isinstance(ad_free, bool):
        raise SchemaError(f"{slug}: adFree must be boolean")
    try:
        lines_read = int(entry["linesRead"])
    except (KeyError, TypeError, ValueError) as exc:
        raise SchemaError(f"{slug}: linesRead must be an integer") from exc
    if lines_read != len(transcript.lines):
        raise SchemaError(f"{slug}: linesRead={lines_read} but transcript has {len(transcript.lines)} lines")
    try:
        pass_b_findings = int(entry["passBFindings"])
    except (KeyError, TypeError, ValueError) as exc:
        raise SchemaError(f"{slug}: passBFindings must be an integer") from exc
    if pass_b_findings < 0:
        raise SchemaError(f"{slug}: passBFindings must be non-negative")
    raw_blocks = entry.get("blocks")
    if not isinstance(raw_blocks, list):
        raise SchemaError(f"{slug}: blocks must be a list")
    if ad_free and raw_blocks:
        raise SchemaError(f"{slug}: an ad-free episode cannot contain blocks")
    if ad_free and not str(entry.get("adFreeReason", "")).strip():
        raise SchemaError(f"{slug}: adFreeReason is required for an ad-free episode")

    normalized_blocks: list[dict[str, Any]] = []
    previous_end = -1
    pass_b_count = 0
    for number, raw in enumerate(raw_blocks):
        context = f"{slug}.blocks[{number}]"
        if not isinstance(raw, Mapping):
            raise SchemaError(f"{context}: expected an object")
        missing = [
            field for field in (
                "startLine", "endLine", "startSec", "endSec", "category",
                "advertisers", "announced", "foundInPass", "confidence", "rationale",
            ) if field not in raw
        ]
        if missing:
            raise SchemaError(f"{context}: missing required fields {', '.join(missing)}")
        try:
            start_line = int(raw["startLine"])
            end_line = int(raw["endLine"])
        except (TypeError, ValueError) as exc:
            raise SchemaError(f"{context}: line indices must be integers") from exc
        if not (0 <= start_line <= end_line < len(transcript.lines)):
            raise SchemaError(f"{context}: line range is outside transcript")
        if start_line <= previous_end:
            raise SchemaError(f"{context}: blocks must be sorted and non-overlapping")
        previous_end = end_line
        expected_start = transcript.lines[start_line].start
        expected_end = transcript.lines[end_line].end
        start_sec = _finite_number(raw["startSec"], "startSec", context)
        end_sec = _finite_number(raw["endSec"], "endSec", context)
        if abs(start_sec - expected_start) > tolerance or abs(end_sec - expected_end) > tolerance:
            raise SchemaError(
                f"{context}: seconds do not match referenced lines "
                f"(start error {abs(start_sec - expected_start):.3f}, "
                f"end error {abs(end_sec - expected_end):.3f}; tolerance {tolerance:.3f})"
            )
        if end_sec < start_sec:
            raise SchemaError(f"{context}: endSec precedes startSec")
        category = str(raw["category"]).strip()
        if not category:
            raise SchemaError(f"{context}: category is required")
        if category not in V2_CATEGORIES:
            allowed = ", ".join(sorted(V2_CATEGORIES))
            raise SchemaError(f"{context}: unsupported category {category!r}; use one of: {allowed}")
        advertisers = raw["advertisers"]
        if not isinstance(advertisers, list) or any(not isinstance(value, str) for value in advertisers):
            raise SchemaError(f"{context}: advertisers must be a list of strings")
        if not isinstance(raw["announced"], bool):
            raise SchemaError(f"{context}: announced must be boolean")
        found_in_pass = str(raw["foundInPass"])
        if found_in_pass not in {"A", "B"}:
            raise SchemaError(f"{context}: foundInPass must be A or B")
        if found_in_pass == "B":
            pass_b_count += 1
        confidence = _finite_number(raw["confidence"], "confidence", context)
        if not 0.0 <= confidence <= 1.0:
            raise SchemaError(f"{context}: confidence must be between 0 and 1")
        rationale = str(raw["rationale"]).strip()
        if not rationale:
            raise SchemaError(f"{context}: rationale is required")
        normalized = dict(raw)
        normalized.update({
            "startLine": start_line,
            "endLine": end_line,
            "startSec": start_sec,
            "endSec": end_sec,
            "category": category,
            "advertisers": list(advertisers),
            "confidence": confidence,
            "rationale": rationale,
        })
        normalized_blocks.append(normalized)
    if pass_b_findings != pass_b_count:
        raise SchemaError(
            f"{slug}: passBFindings={pass_b_findings} but {pass_b_count} blocks have foundInPass B"
        )
    if not ad_free and not normalized_blocks:
        raise SchemaError(f"{slug}: empty blocks must be marked adFree with a reason")

    normalized_entry = dict(entry)
    normalized_entry["slug"] = slug
    normalized_entry["linesRead"] = lines_read
    normalized_entry["passBFindings"] = pass_b_findings
    normalized_entry["blocks"] = normalized_blocks
    return normalized_entry


def validate_all_labels(root: Path, *, labels: str | os.PathLike[str] | None = None) -> list[dict[str, Any]]:
    rows = read_v2_labels(root, labels)
    catalog = {str(row["slug"]): row for row in read_episode_manifest(root)}
    expected_protocol = protocol_sha(root)
    for row in rows:
        slug = str(row["slug"])
        if slug not in catalog:
            raise SchemaError(f"labels-v2: unknown episode {slug}")
        transcript = transcript_for_row(root, catalog[slug])
        validate_label_entry(
            row,
            transcript,
            expected_slug=slug,
            expected_protocol=expected_protocol or None,
        )
    return rows


def append_label_atomically(root: Path, entry: Mapping[str, Any], *, labels: str | os.PathLike[str] | None = None) -> Path:
    path = labels_path(root, labels)
    existing = read_v2_labels(root, labels)
    slug = str(entry["slug"])
    if any(str(row["slug"]) == slug for row in existing):
        raise SchemaError(f"labels-v2 already contains {slug}")
    write_json(path, [*existing, dict(entry)])
    write_sidecar(
        path,
        root,
        {"stage": "W1 labels-v2", "protocolSha": protocol_sha(root)},
        {"episode": slug, "atomicAppend": True},
    )
    return path


def as_ad_blocks(entry: Mapping[str, Any]) -> list[AdBlock]:
    return [block_from_v2(block, context=f"{entry.get('slug', 'episode')}.blocks[{i}]") for i, block in enumerate(entry.get("blocks", []))]


def label_stats(rows: Iterable[Mapping[str, Any]]) -> dict[str, Any]:
    values = list(rows)
    blocks = [block for row in values for block in row.get("blocks", [])]
    by_pass = {"A": 0, "B": 0}
    announced = {"true": 0, "false": 0}
    for block in blocks:
        by_pass[str(block.get("foundInPass", ""))] = by_pass.get(str(block.get("foundInPass", "")), 0) + 1
        key = "true" if block.get("announced") is True else "false"
        announced[key] += 1
    return {
        "episodes": len(values),
        "blocks": len(blocks),
        "adFreeEpisodes": sum(bool(row.get("adFree")) for row in values),
        "adFreeRate": sum(bool(row.get("adFree")) for row in values) / len(values) if values else 0.0,
        "passBFindings": sum(int(row.get("passBFindings", 0)) for row in values),
        "foundInPass": by_pass,
        "announced": announced,
    }


def write_v2_artifact(
    path: str | os.PathLike[str],
    payload: Any,
    root: Path,
    config: Any = None,
    extra: Mapping[str, Any] | None = None,
) -> Path:
    destination = resolve_path(root, path)
    write_json(destination, payload)
    write_sidecar(destination, root, config, dict(extra or {}))
    return destination
