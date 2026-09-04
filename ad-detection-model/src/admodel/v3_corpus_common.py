from __future__ import annotations

import argparse
import csv
import hashlib
import html
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict, deque
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Protocol, Sequence

try:
    import yaml
except ImportError:  # pragma: no cover
    yaml = None

V3_VERSION = "v3-corpus-1"
YOUTUBE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{11}$")
SPONSOR_SIMILARITY_THRESHOLD = 0.80
SPONSOR_MERGE_GAP_SECONDS = 1.0
DEFAULT_IGNORE_SECONDS = 10.0
DEFAULT_COVERAGE_TOLERANCE_SECONDS = 5.0
DEFAULT_MIN_ACCEPTED = 100
VALID_PARTITIONS = {"train", "calibration", "test", "hard_negative", "diagnostic"}

class V3Error(RuntimeError):
    """An acquisition or corpus contract failure."""


class ImmutableCacheError(V3Error):
    """Raised when a caller attempts to overwrite raw response bytes."""


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _json_safe(value: Any) -> Any:
    """Make extractor metadata serialisable without silently changing text."""
    if isinstance(value, Mapping):
        return {str(key): _json_safe(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [_json_safe(item) for item in value]
    if isinstance(value, float) and not math.isfinite(value):
        return None
    if isinstance(value, (str, int, float, bool)) or value is None:
        return value
    return str(value)


def canonical_json_bytes(value: Any) -> bytes:
    return json.dumps(
        _json_safe(value),
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
        allow_nan=False,
    ).encode("utf-8")


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256_file(path: str | os.PathLike[str]) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _atomic_write(path: Path, data: bytes, *, overwrite: bool = True) -> None:
    """Write bytes atomically, fsyncing both file and containing directory."""
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists() and not overwrite:
        if path.read_bytes() == data:
            return
        raise ImmutableCacheError(f"refusing to overwrite immutable file: {path}")
    fd, temporary_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    temporary = Path(temporary_name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
        try:
            directory_fd = os.open(path.parent, os.O_RDONLY)
        except OSError:  # pragma: no cover - unusual filesystem.
            directory_fd = None
        if directory_fd is not None:
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
    finally:
        temporary.unlink(missing_ok=True)


def _write_json(path: Path, value: Any, *, overwrite: bool = True) -> None:
    _atomic_write(path, canonical_json_bytes(value) + b"\n", overwrite=overwrite)


def _read_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3Error(f"invalid JSON cache/artifact {path}: {exc}") from exc


def _safe_key(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]", "_", str(value))


@dataclass(frozen=True)
class VideoCandidate:
    youtube_id: str
    channel: str
    partition: str = "train"
    title: str | None = None
    expected_sponsorblock: bool = True
    enabled: bool = True
    diagnosis: str = ""
    diagnosis_ref: str | None = None

    @classmethod
    def from_mapping(cls, raw: Mapping[str, Any]) -> "VideoCandidate":
        return cls(
            youtube_id=str(raw.get("youtube_id", raw.get("id", ""))).strip(),
            channel=str(raw.get("channel", "")).strip(),
            partition=str(raw.get("partition", "train")).strip(),
            title=(str(raw["title"]) if raw.get("title") is not None else None),
            expected_sponsorblock=bool(raw.get("expected_sponsorblock", True)),
            enabled=bool(raw.get("enabled", True)),
            diagnosis=str(raw.get("diagnosis", "")).strip(),
            diagnosis_ref=(str(raw["diagnosis_ref"]) if raw.get("diagnosis_ref") else None),
        )

    def as_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass(frozen=True)
class TranscriptSegment:
    start: float
    end: float
    text: str
    model_text: str | None = None
    source_index: int = 0

    @property
    def duration(self) -> float:
        return max(0.0, self.end - self.start)

    def as_dict(self) -> dict[str, Any]:
        return {
            "index": self.source_index,
            "start": self.start,
            "end": self.end,
            "text": self.text,
            "model_text": self.model_text if self.model_text is not None else self.text,
        }


@dataclass(frozen=True)
class SponsorInterval:
    start: float
    end: float
    source_ids: tuple[str, ...] = ()

    @property
    def duration(self) -> float:
        return max(0.0, self.end - self.start)

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {"start": self.start, "end": self.end}
        if self.source_ids:
            result["source_ids"] = list(self.source_ids)
        return result


@dataclass(frozen=True)
class TimelineInterval:
    start: float
    end: float
    label: str

    def as_dict(self) -> dict[str, Any]:
        return {"start": self.start, "end": self.end, "label": self.label}


@dataclass(frozen=True)
class CacheRecord:
    kind: str
    key: str
    sha256: str
    path: str
    retrieved_at: str
    source: str
    content_type: str = "application/json"
    active: bool = True

    def as_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass(frozen=True)
class ReferenceRead:
    show: str
    slug: str
    split: str
    start: float
    end: float
    text: str


@dataclass(frozen=True)
class CollisionCheck:
    candidate_id: str
    reference_show: str
    reference_slug: str
    reference_split: str
    name_match: bool = False
    sponsor_similarity: float | None = None
    candidate_start: float | None = None
    reference_start: float | None = None
    fatal: bool = False
    reason: str | None = None

    def as_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class PreflightResult:
    candidate: VideoCandidate
    accepted: bool = False
    rejection_reasons: list[str] = field(default_factory=list)
    transcript_available: bool = False
    transcript_language: str | None = None
    transcript_generated: bool | None = None
    transcript_segment_count: int = 0
    transcript_last_timestamp: float = 0.0
    sponsor_segment_count: int = 0
    sponsor_duration_seconds: float = 0.0
    transcript_raw_sha256: str | None = None
    sponsorblock_raw_sha256: str | None = None
    metadata_raw_sha256: str | None = None
    metadata_title: str | None = None
    metadata_channel: str | None = None
    metadata_duration_seconds: float | None = None
    retrieved_at: str | None = None
    label_origin: str = "sponsorblock"
    collision_checks: list[CollisionCheck] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)

    @property
    def rejection_reason(self) -> str | None:
        return self.rejection_reasons[0] if self.rejection_reasons else None

    def reject(self, reason: str) -> None:
        if reason not in self.rejection_reasons:
            self.rejection_reasons.append(reason)
        self.accepted = False

    def as_dict(self) -> dict[str, Any]:
        result = {
            "youtube_id": self.candidate.youtube_id,
            "channel": self.candidate.channel,
            "partition": self.candidate.partition,
            "title": self.candidate.title,
            "metadata_title": self.metadata_title,
            "metadata_channel": self.metadata_channel,
            "metadata_duration_seconds": self.metadata_duration_seconds,
            "expected_sponsorblock": self.candidate.expected_sponsorblock,
            "enabled": self.candidate.enabled,
            "diagnosis": self.candidate.diagnosis,
            "diagnosis_ref": self.candidate.diagnosis_ref,
            "accepted": self.accepted,
            "rejection_reason": self.rejection_reason,
            "rejection_reasons": list(self.rejection_reasons),
            "transcript_available": self.transcript_available,
            "transcript_language": self.transcript_language,
            "transcript_generated": self.transcript_generated,
            "transcript_segment_count": self.transcript_segment_count,
            "transcript_last_timestamp": self.transcript_last_timestamp,
            "sponsor_segment_count": self.sponsor_segment_count,
            "sponsor_duration_seconds": self.sponsor_duration_seconds,
            "transcript_raw_sha256": self.transcript_raw_sha256,
            "sponsorblock_raw_sha256": self.sponsorblock_raw_sha256,
            "metadata_raw_sha256": self.metadata_raw_sha256,
            "retrieved_at": self.retrieved_at,
            "label_origin": self.label_origin,
            "warnings": list(self.warnings),
            "collision_checks": [item.as_dict() for item in self.collision_checks],
        }
        return result


def load_yaml_or_json(path: str | os.PathLike[str]) -> Any:
    source = Path(path).read_text(encoding="utf-8")
    if Path(path).suffix.lower() == ".json":
        return json.loads(source)
    if yaml is None:
        raise V3Error("PyYAML is required for YAML corpus manifests")
    return yaml.safe_load(source)


def load_config(path: str | os.PathLike[str]) -> dict[str, Any]:
    payload = load_yaml_or_json(path)
    if not isinstance(payload, Mapping):
        raise V3Error(f"{path}: expected a mapping")
    result = dict(payload)
    result.setdefault("version", V3_VERSION)
    result.setdefault("raw_dir", "data/raw/v3")
    result.setdefault("normalized_dir", "data/normalized/v3")
    result.setdefault("processed_dir", "data/processed/v3")
    result.setdefault("reports_dir", "data/reports/v3")
    result.setdefault("manifest", "data/manifests/v3-candidates.yaml")
    result.setdefault("splits", "data/manifests/splits-v2.json")
    result.setdefault("episodes", "data/manifests/episodes.json")
    result.setdefault("labels", "data/manifests/labels-v2.json")
    result.setdefault("ignore_boundary_seconds", DEFAULT_IGNORE_SECONDS)
    result.setdefault("coverage_tolerance_seconds", DEFAULT_COVERAGE_TOLERANCE_SECONDS)
    result.setdefault("sponsor_similarity_threshold", SPONSOR_SIMILARITY_THRESHOLD)
    result.setdefault("min_accepted_videos", DEFAULT_MIN_ACCEPTED)
    result.setdefault("seed", 42)
    return result


def resolve_path(root: Path, value: str | os.PathLike[str]) -> Path:
    path = Path(value)
    return path if path.is_absolute() else (root / path).resolve()


def load_candidates(path: str | os.PathLike[str]) -> list[VideoCandidate]:
    payload = load_yaml_or_json(path)
    if isinstance(payload, Mapping):
        raw_rows = payload.get("videos", payload.get("candidates", []))
    else:
        raw_rows = payload
    if not isinstance(raw_rows, list):
        raise V3Error(f"{path}: expected a list of candidate videos")
    rows = [VideoCandidate.from_mapping(item) for item in raw_rows if isinstance(item, Mapping)]
    if len(rows) != len(raw_rows):
        raise V3Error(f"{path}: every candidate must be an object")
    return sorted(rows, key=lambda row: (row.youtube_id, row.partition, row.channel.casefold()))


def manifest_hash(path: str | os.PathLike[str]) -> str:
    """Hash the semantic manifest, independent of YAML formatting/order."""
    payload = load_yaml_or_json(path)
    return sha256_bytes(canonical_json_bytes(payload))


def config_hash(path: str | os.PathLike[str]) -> str:
    """Hash configuration content while excluding no fields implicitly."""
    return manifest_hash(path)


def validate_candidates(rows: Sequence[VideoCandidate], *, require_diagnosis: bool = True) -> list[str]:
    errors: list[str] = []
    seen: set[str] = set()
    for row in rows:
        context = row.youtube_id or "<empty>"
        if not YOUTUBE_ID_RE.fullmatch(row.youtube_id):
            errors.append(f"{context}:invalid_youtube_id")
        if not row.channel:
            errors.append(f"{context}:missing_channel")
        if row.partition not in VALID_PARTITIONS:
            errors.append(f"{context}:invalid_partition:{row.partition}")
        if row.youtube_id in seen:
            errors.append(f"{context}:duplicate_youtube_id")
        seen.add(row.youtube_id)
        if row.enabled and require_diagnosis and not row.diagnosis:
            errors.append(f"{context}:missing_diagnosis")
        if row.partition == "hard_negative" and row.expected_sponsorblock:
            errors.append(f"{context}:hard_negative_expected_sponsorblock_must_be_false")
    return errors
