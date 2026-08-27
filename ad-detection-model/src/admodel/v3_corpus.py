"""V3 YouTube/SponsorBlock corpus acquisition and integrity helpers.

The V3 corpus is deliberately kept separate from the legacy podcast corpus.
This module owns the *data* boundary only: it never downloads audio or video,
and it does not train or evaluate a model.  Network access is behind the
``YTDlpProvider`` interface so every transformation can be tested from a
small, offline fixture.

The command line entry point is useful on its own::

    python -m admodel.v3_corpus discover --config configs/v3-corpus.yaml
    python -m admodel.v3_corpus fetch --config configs/v3-corpus.yaml
    python -m admodel.v3_corpus preflight --config configs/v3-corpus.yaml
    python -m admodel.v3_corpus build --config configs/v3-corpus.yaml

``data/raw/v3`` is an immutable response cache.  A forced refresh writes a
new, content-addressed response and leaves the original bytes untouched.
Processed rows are deterministic with respect to the selected cache hashes;
retrieval timestamps occur only in provenance/report metadata.
"""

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

try:  # PyYAML is already a project dependency, but keep import errors useful.
    import yaml
except ImportError:  # pragma: no cover - exercised only in an incomplete env.
    yaml = None  # type: ignore[assignment]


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


class RawProvider(Protocol):
    """Minimal network surface used by :func:`fetch_candidates`."""

    def metadata(self, youtube_id: str) -> Mapping[str, Any]: ...

    def sponsorblock(self, youtube_id: str) -> bytes: ...

    def captions(self, youtube_id: str, metadata: Mapping[str, Any]) -> tuple[Mapping[str, Any], bytes]: ...


class ImmutableRawCache:
    """Per-kind immutable cache with explicit active response pointers.

    The first fetch is stored at ``<kind>/<id>.json`` to match the dataset
    plan.  A ``--force`` refresh is stored as
    ``<id>.refresh-<sha256>.json``; no body is overwritten.  ``index.json``
    records the active hash, while processing can pin an exact hash from the
    preflight manifest.
    """

    def __init__(self, root: str | os.PathLike[str]) -> None:
        self.root = Path(root)

    def _directory(self, kind: str) -> Path:
        path = self.root / _safe_key(kind)
        path.mkdir(parents=True, exist_ok=True)
        return path

    def _index_path(self, kind: str) -> Path:
        return self._directory(kind) / "index.json"

    def _load_index(self, kind: str) -> dict[str, Any]:
        path = self._index_path(kind)
        if not path.exists():
            return {}
        value = _read_json(path)
        return dict(value) if isinstance(value, Mapping) else {}

    def _save_index(self, kind: str, index: Mapping[str, Any]) -> None:
        # Index metadata is mutable by design; response bodies remain immutable.
        _write_json(self._index_path(kind), dict(index), overwrite=True)

    def _path_for_hash(self, kind: str, key: str, digest: str, *, primary: bool = False) -> Path:
        directory = self._directory(kind)
        safe = _safe_key(key)
        if primary:
            return directory / f"{safe}.json"
        return directory / f"{safe}.refresh-{digest}.json"

    def _metadata_path(self, body_path: Path) -> Path:
        return body_path.with_name(body_path.name + ".meta.json")

    def read(self, kind: str, key: str, digest: str | None = None) -> tuple[bytes, CacheRecord] | None:
        index = self._load_index(kind)
        key_index = index.get(str(key), {}) if isinstance(index.get(str(key), {}), Mapping) else {}
        selected = str(digest or key_index.get("active_sha256", ""))
        path: Path | None = None
        if selected:
            candidate = self._path_for_hash(kind, key, selected, primary=False)
            if candidate.exists() and sha256_file(candidate) == selected:
                path = candidate
            primary = self._path_for_hash(kind, key, selected, primary=True)
            if path is None and primary.exists() and sha256_file(primary) == selected:
                path = primary
        if path is None and digest is None:
            primary = self._path_for_hash(kind, key, "", primary=True)
            if primary.exists():
                actual = sha256_file(primary)
                path = primary
                selected = actual
        if path is None:
            return None
        meta_path = self._metadata_path(path)
        raw_meta = _read_json(meta_path) if meta_path.exists() else {}
        meta = dict(raw_meta) if isinstance(raw_meta, Mapping) else {}
        record = CacheRecord(
            kind=kind,
            key=str(key),
            sha256=selected,
            path=str(path),
            retrieved_at=str(meta.get("retrieved_at", "")),
            source=str(meta.get("source", "cache")),
            content_type=str(meta.get("content_type", "application/json")),
            active=selected == str(key_index.get("active_sha256", selected)),
        )
        return path.read_bytes(), record

    def put(
        self,
        kind: str,
        key: str,
        body: bytes,
        *,
        source: str,
        content_type: str = "application/json",
        retrieved_at: str | None = None,
        force: bool = False,
    ) -> CacheRecord:
        digest = sha256_bytes(body)
        existing = self.read(kind, key)
        if existing is not None and existing[1].sha256 == digest:
            return existing[1]
        if existing is not None and not force:
            # Normal fetches must be cache hits.  This is deliberately loud so
            # a caller cannot accidentally process unpinned changed data.
            raise ImmutableCacheError(
                f"raw cache already contains a different response for {kind}/{key}; "
                "use force=True to append a refresh"
            )
        primary = self._path_for_hash(kind, key, digest, primary=existing is None)
        if primary.exists() and sha256_file(primary) != digest:
            raise ImmutableCacheError(f"cache path collision for {primary}")
        _atomic_write(primary, body, overwrite=False)
        metadata = {
            "kind": kind,
            "key": str(key),
            "sha256": digest,
            "retrieved_at": retrieved_at or utc_now(),
            "source": source,
            "content_type": content_type,
        }
        metadata_path = self._metadata_path(primary)
        if not metadata_path.exists():
            _atomic_write(metadata_path, canonical_json_bytes(metadata) + b"\n", overwrite=False)
        else:
            # A repeated forced refresh may hash to a response version already
            # present in the cache.  Keep the first provenance record for that
            # immutable body instead of failing merely because retrieval time
            # differs.
            existing_metadata = _read_json(metadata_path)
            if isinstance(existing_metadata, Mapping) and str(existing_metadata.get("sha256", "")) != digest:
                raise ImmutableCacheError(f"cache metadata/body hash mismatch for {primary}")
        index = self._load_index(kind)
        index[str(key)] = {
            "active_sha256": digest,
            "path": str(primary),
            "updated_at": metadata["retrieved_at"],
        }
        self._save_index(kind, index)
        return CacheRecord(
            kind=kind,
            key=str(key),
            sha256=digest,
            path=str(primary),
            retrieved_at=str(metadata["retrieved_at"]),
            source=source,
            content_type=content_type,
            active=True,
        )

    def put_json(self, kind: str, key: str, value: Any, **kwargs: Any) -> CacheRecord:
        return self.put(kind, key, canonical_json_bytes(value), content_type="application/json", **kwargs)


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


def _name_tokens(value: str) -> tuple[str, ...]:
    value = unicodedata.normalize("NFKD", str(value)).casefold()
    value = "".join(char for char in value if not unicodedata.combining(char))
    value = value.replace("&", " and ")
    value = re.sub(r"[^\w]+", " ", value, flags=re.UNICODE)
    return tuple(token for token in value.split() if token not in {"podcast", "show", "official"})


def normalized_name(value: str) -> str:
    return " ".join(_name_tokens(value))


def names_collide(candidate_channel: str, reference_show: str) -> bool:
    left = set(_name_tokens(candidate_channel))
    right = set(_name_tokens(reference_show))
    if not left or not right:
        return False
    return left == right or (len(left) >= 2 and (left <= right or right <= left))


def normalize_similarity_text(value: str) -> str:
    value = unicodedata.normalize("NFKC", html.unescape(str(value))).casefold()
    value = re.sub(r"(?:https?://|www\.)\S+", " <url> ", value)
    value = re.sub(r"\b(?:https?\s*:\s*/\s*/|www\s*\.?)\b", " <url> ", value)
    value = re.sub(r"\b\d+(?:[,.]\d+)?\b", " <num> ", value)
    value = re.sub(r"[^\w<>]+", " ", value, flags=re.UNICODE)
    return " ".join(value.split())


def word_shingles(value: str, size: int = 5) -> set[tuple[str, ...]]:
    tokens = normalize_similarity_text(value).split()
    if len(tokens) < size:
        return set()
    return {tuple(tokens[index : index + size]) for index in range(len(tokens) - size + 1)}


def sponsor_similarity(left: str, right: str, size: int = 5) -> float:
    left_normalized = normalize_similarity_text(left)
    right_normalized = normalize_similarity_text(right)
    if left_normalized == right_normalized and left_normalized:
        return 1.0
    left_shingles = word_shingles(left_normalized, size)
    right_shingles = word_shingles(right_normalized, size)
    if not left_shingles or not right_shingles:
        return 0.0
    return len(left_shingles & right_shingles) / len(left_shingles | right_shingles)


def _number(value: Any, context: str) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError) as exc:
        raise V3Error(f"{context}: expected a number") from exc
    if not math.isfinite(result):
        raise V3Error(f"{context}: expected a finite number")
    return result


def _raw_segments_from_caption(payload: Any, *, context: str = "caption") -> list[dict[str, Any]]:
    """Decode yt-dlp JSON3, a list of snippets, or WebVTT caption text."""
    if isinstance(payload, bytes):
        text = payload.decode("utf-8-sig", errors="replace")
    else:
        text = str(payload) if isinstance(payload, str) else ""
    value: Any = payload
    if isinstance(payload, (bytes, str)):
        try:
            value = json.loads(text)
        except json.JSONDecodeError:
            value = None
    if isinstance(value, Mapping) and isinstance(value.get("events"), list):
        rows: list[dict[str, Any]] = []
        for number, event in enumerate(value["events"]):
            if not isinstance(event, Mapping) or not isinstance(event.get("segs"), list):
                continue
            text_value = "".join(str(seg.get("utf8", "")) for seg in event["segs"] if isinstance(seg, Mapping))
            if not text_value.strip():
                continue
            start = _number(event.get("tStartMs", 0), f"{context}.events[{number}].tStartMs") / 1000.0
            duration = _number(event.get("dDurationMs", 0), f"{context}.events[{number}].dDurationMs") / 1000.0
            rows.append({"start": start, "duration": duration, "text": text_value})
        return rows
    if isinstance(value, list):
        return [dict(row) for row in value if isinstance(row, Mapping)]
    if isinstance(value, Mapping) and isinstance(value.get("segments"), list):
        return [dict(row) for row in value["segments"] if isinstance(row, Mapping)]
    if isinstance(value, Mapping) and ("start" in value or "startTime" in value) and "text" in value:
        return [dict(value)]
    # Minimal WebVTT parser.  We intentionally preserve the body as raw cache
    # bytes and only parse cue timing/text here.
    if text.lstrip().upper().startswith("WEBVTT") or "-->" in text:
        rows = []
        lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
        index = 0
        while index < len(lines):
            line = lines[index].strip()
            if "-->" not in line:
                index += 1
                continue
            left, right = [part.strip() for part in line.split("-->", 1)]
            right = right.split(" ", 1)[0]
            try:
                start = parse_caption_timestamp(left)
                end = parse_caption_timestamp(right)
            except V3Error:
                index += 1
                continue
            index += 1
            body: list[str] = []
            while index < len(lines) and lines[index].strip() and "-->" not in lines[index]:
                body.append(lines[index].strip())
                index += 1
            if body:
                rows.append({"start": start, "duration": max(0.0, end - start), "text": " ".join(body)})
        return rows
    raise V3Error(f"{context}: unsupported caption payload")


def parse_caption_timestamp(value: str) -> float:
    match = re.fullmatch(r"(?:(\d+):)?(\d{1,2}):(\d{2})[,.](\d{3})", value.strip())
    if not match:
        raise V3Error(f"invalid caption timestamp: {value!r}")
    hours = int(match.group(1) or 0)
    minutes = int(match.group(2))
    seconds = int(match.group(3))
    millis = int(match.group(4))
    if minutes >= 60 or seconds >= 60:
        raise V3Error(f"invalid caption timestamp: {value!r}")
    return hours * 3600 + minutes * 60 + seconds + millis / 1000.0


def normalize_transcript_text(value: str) -> str:
    value = unicodedata.normalize("NFKC", str(value))
    value = value.replace("\u200b", "").replace("\ufeff", "")
    value = value.replace("“", '"').replace("”", '"').replace("’", "'").replace("‘", "'")
    return " ".join(value.split()).strip()


def parse_transcript_payload(payload: Any, *, context: str = "transcript") -> list[TranscriptSegment]:
    rows = _raw_segments_from_caption(payload, context=context)
    segments: list[TranscriptSegment] = []
    last_start = -math.inf
    for index, row in enumerate(rows):
        if not isinstance(row, Mapping):
            raise V3Error(f"{context}[{index}]: expected an object")
        start = _number(row.get("start", row.get("startTime", 0)), f"{context}[{index}].start")
        duration_value = row.get("duration")
        if duration_value is None and row.get("end") is not None:
            end = _number(row["end"], f"{context}[{index}].end")
        else:
            duration = _number(duration_value if duration_value is not None else 0, f"{context}[{index}].duration")
            end = start + duration
        if start < 0 or end < start:
            raise V3Error(f"{context}[{index}]: invalid time range")
        if start + 0.25 < last_start:
            raise V3Error(f"{context}[{index}]: timestamps are not ordered")
        last_start = start
        text = normalize_transcript_text(str(row.get("text", row.get("utf8", ""))))
        if end == start and not text:
            continue
        segments.append(TranscriptSegment(start, end, text, text, index))
    if not segments:
        raise V3Error(f"{context}: no usable timestamped segments")
    if not any(segment.text and segment.end > segment.start for segment in segments):
        raise V3Error(f"{context}: no non-empty segment has positive duration")
    return segments


def normalize_transcript_segments(segments: Sequence[TranscriptSegment]) -> list[TranscriptSegment]:
    return [
        TranscriptSegment(
            start=float(segment.start),
            end=float(segment.end),
            text=normalize_transcript_text(segment.text),
            model_text=normalize_transcript_text(segment.model_text if segment.model_text is not None else segment.text),
            source_index=index,
        )
        for index, segment in enumerate(segments)
    ]


def transcript_coverage(segments: Sequence[TranscriptSegment]) -> tuple[float, float]:
    if not segments:
        raise V3Error("transcript has no segments")
    return min(segment.start for segment in segments), max(segment.end for segment in segments)


def _sponsor_rows(payload: Any) -> list[Mapping[str, Any]]:
    if isinstance(payload, bytes):
        try:
            payload = json.loads(payload.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise V3Error(f"SponsorBlock response is not JSON: {exc}") from exc
    if isinstance(payload, Mapping):
        payload = payload.get("segments", payload.get("sponsor_segments", []))
    if not isinstance(payload, list):
        raise V3Error("SponsorBlock response must be a list")
    return [row for row in payload if isinstance(row, Mapping)]


def normalize_sponsor_ranges(payload: Any, *, merge_gap: float = SPONSOR_MERGE_GAP_SECONDS) -> tuple[list[SponsorInterval], list[dict[str, Any]]]:
    ranges: list[SponsorInterval] = []
    actions: list[dict[str, Any]] = []
    for index, row in enumerate(_sponsor_rows(payload)):
        if str(row.get("category", "")) != "sponsor" or str(row.get("actionType", "")) != "skip":
            actions.append({"index": index, "action": "ignored_non_sponsor_skip", "category": row.get("category"), "actionType": row.get("actionType")})
            continue
        segment = row.get("segment")
        try:
            if isinstance(segment, (list, tuple)) and len(segment) >= 2:
                start = _number(segment[0], f"SponsorBlock[{index}].segment[0]")
                end = _number(segment[1], f"SponsorBlock[{index}].segment[1]")
            else:
                start = _number(row.get("start"), f"SponsorBlock[{index}].start")
                end = _number(row.get("end"), f"SponsorBlock[{index}].end")
            if start < 0 or end <= start:
                raise V3Error("non-positive range")
        except V3Error as exc:
            actions.append({"index": index, "action": "dropped_invalid", "reason": str(exc)})
            continue
        source_id = str(row.get("UUID", row.get("uuid", ""))).strip()
        ranges.append(SponsorInterval(start, end, (source_id,) if source_id else ()))
    ranges.sort(key=lambda item: (item.start, item.end, item.source_ids))
    merged: list[SponsorInterval] = []
    for item in ranges:
        if merged and item.start <= merged[-1].end + merge_gap:
            prior = merged[-1]
            merged[-1] = SponsorInterval(
                prior.start,
                max(prior.end, item.end),
                tuple(sorted(set(prior.source_ids + item.source_ids))),
            )
            actions.append({"action": "merged", "start": item.start, "end": item.end, "into_start": prior.start})
        else:
            merged.append(item)
    return merged, actions


def interval_text(segments: Sequence[TranscriptSegment], start: float, end: float) -> str:
    pieces = [segment.text for segment in segments if segment.end > start and segment.start < end and segment.text]
    return " ".join(pieces).strip()


def build_timeline(
    segments: Sequence[TranscriptSegment],
    sponsor_ranges: Sequence[SponsorInterval],
    *,
    ignore_seconds: float = DEFAULT_IGNORE_SECONDS,
) -> list[TimelineInterval]:
    """Build non-overlapping half-open intervals using AD > IGNORE > CONTENT."""
    # Downstream v3 windowing uses an episode clock rooted at zero.  Captions
    # occasionally begin a fraction of a second late, so preserve that gap as
    # CONTENT rather than emitting a timeline that starts at the first cue.
    _transcript_start, coverage_end = transcript_coverage(segments)
    coverage_start = 0.0
    if coverage_end <= coverage_start:
        raise V3Error("transcript coverage has no positive duration")
    events: set[float] = {coverage_start, coverage_end}
    clipped_ads: list[tuple[float, float]] = []
    for item in sponsor_ranges:
        start = max(coverage_start, item.start)
        end = min(coverage_end, item.end)
        if end > start:
            clipped_ads.append((start, end))
            events.update((start, end))
            events.update((max(coverage_start, start - ignore_seconds), min(coverage_end, end + ignore_seconds)))
    ignore_ranges = []
    for start, end in clipped_ads:
        ignore_ranges.append((max(coverage_start, start - ignore_seconds), min(coverage_end, end + ignore_seconds)))
    events.update(value for pair in ignore_ranges for value in pair)
    boundaries = sorted(events)
    result: list[TimelineInterval] = []
    for left, right in zip(boundaries, boundaries[1:]):
        if right <= left:
            continue
        label = "CONTENT"
        if any(start <= left and right <= end for start, end in ignore_ranges):
            label = "IGNORE"
        if any(start <= left and right <= end for start, end in clipped_ads):
            label = "AD"
        if result and result[-1].label == label and abs(result[-1].end - left) <= 1e-9:
            result[-1] = TimelineInterval(result[-1].start, right, label)
        else:
            result.append(TimelineInterval(left, right, label))
    validate_timeline(result, coverage_start=coverage_start, coverage_end=coverage_end)
    return result


def validate_timeline(
    intervals: Sequence[TimelineInterval],
    *,
    coverage_start: float | None = None,
    coverage_end: float | None = None,
) -> None:
    if not intervals:
        raise V3Error("timeline is empty")
    previous_end = intervals[0].start
    for index, item in enumerate(intervals):
        if item.label not in {"AD", "CONTENT", "IGNORE"}:
            raise V3Error(f"timeline[{index}] has invalid label {item.label!r}")
        if not math.isfinite(item.start) or not math.isfinite(item.end) or item.start < 0 or item.end <= item.start:
            raise V3Error(f"timeline[{index}] has an invalid range")
        if item.start < previous_end - 1e-9:
            raise V3Error(f"timeline[{index}] overlaps previous interval")
        if item.start > previous_end + 1e-9:
            raise V3Error(f"timeline has a gap before interval {index}")
        previous_end = item.end
    if coverage_start is not None and abs(intervals[0].start - coverage_start) > 1e-7:
        raise V3Error("timeline does not start at transcript coverage")
    if coverage_end is not None and abs(intervals[-1].end - coverage_end) > 1e-7:
        raise V3Error("timeline does not end at transcript coverage")


def build_reference_index(
    root: Path,
    *,
    splits_path: str | os.PathLike[str] = "data/manifests/splits-v2.json",
    episodes_path: str | os.PathLike[str] = "data/manifests/episodes.json",
    labels_path: str | os.PathLike[str] = "data/manifests/labels-v2.json",
) -> tuple[list[str], list[ReferenceRead]]:
    """Load every v2 dev/test show and its labelled reads.

    Missing labels/transcripts are not treated as a clean collision check.  A
    caller still receives all names, while the resulting report can state that
    a sponsor-text comparison was unavailable.
    """
    splits = _read_json_if_exists(resolve_path(root, splits_path), {})
    episodes_raw = _read_json_if_exists(resolve_path(root, episodes_path), [])
    labels_raw = _read_json_if_exists(resolve_path(root, labels_path), [])
    episodes = {str(row.get("slug")): row for row in episodes_raw if isinstance(row, Mapping)} if isinstance(episodes_raw, list) else {}
    labels = {str(row.get("slug")): row for row in labels_raw if isinstance(row, Mapping)} if isinstance(labels_raw, list) else {}
    test_slugs = {str(item) for item in splits.get("test", [])} if isinstance(splits, Mapping) else set()
    dev_shows = {str(item) for item in splits.get("dev", [])} if isinstance(splits, Mapping) else set()
    dev_show_names = {normalized_name(item) for item in dev_shows}
    selected: list[tuple[str, str, str]] = []
    for slug in sorted(test_slugs):
        show = str(episodes.get(slug, {}).get("show", slug))
        selected.append((slug, show, "test"))
    for slug, row in sorted(episodes.items()):
        show = str(row.get("show", ""))
        if normalized_name(show) in dev_show_names:
            selected.append((slug, show, "dev"))
    names = sorted({show for _slug, show, _split in selected}, key=normalized_name)
    reads: list[ReferenceRead] = []
    for slug, show, split in selected:
        transcript_path = resolve_path(root, str(episodes.get(slug, {}).get("transcript", "")))
        segments = _read_transcript_artifact(transcript_path)
        row = labels.get(slug, {})
        blocks = row.get("blocks", row.get("ads", [])) if isinstance(row, Mapping) else []
        if not segments or not isinstance(blocks, list):
            continue
        for block in blocks:
            if not isinstance(block, Mapping):
                continue
            try:
                start = _number(block.get("startSec", block.get("start")), f"{slug}.block.start")
                end = _number(block.get("endSec", block.get("end")), f"{slug}.block.end")
            except V3Error:
                continue
            text = interval_text(segments, start, end)
            if text:
                reads.append(ReferenceRead(show, slug, split, start, end, text))
    return names, reads


def reference_test_names(
    root: Path,
    *,
    splits_path: str | os.PathLike[str] = "data/manifests/splits-v2.json",
    episodes_path: str | os.PathLike[str] = "data/manifests/episodes.json",
) -> list[str]:
    """Return test-show names even when a test transcript has no labels.

    Name collision checks must still be complete when sponsor-read text cannot
    be loaded, so this is kept separate from :func:`build_reference_index`.
    """
    splits = _read_json_if_exists(resolve_path(root, splits_path), {})
    episodes_raw = _read_json_if_exists(resolve_path(root, episodes_path), [])
    episodes = {str(row.get("slug")): row for row in episodes_raw if isinstance(row, Mapping)} if isinstance(episodes_raw, list) else {}
    slugs = {str(value) for value in splits.get("test", [])} if isinstance(splits, Mapping) else set()
    return sorted({str(episodes.get(slug, {}).get("show", slug)) for slug in slugs}, key=normalized_name)


def _read_json_if_exists(path: Path, default: Any) -> Any:
    return _read_json(path) if path.exists() else default


def _read_transcript_artifact(path: Path) -> list[TranscriptSegment]:
    if not path.exists():
        return []
    try:
        payload = _read_json(path)
        if isinstance(payload, Mapping) and isinstance(payload.get("segments"), list):
            return parse_transcript_payload(payload["segments"], context=str(path))
        if isinstance(payload, list):
            return parse_transcript_payload(payload, context=str(path))
    except V3Error:
        pass
    rows: list[dict[str, Any]] = []
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            if line.strip():
                value = json.loads(line)
                if isinstance(value, Mapping):
                    rows.append(dict(value))
    except (OSError, json.JSONDecodeError):
        return []
    try:
        return parse_transcript_payload(rows, context=str(path))
    except V3Error:
        return []


def collision_checks(
    candidate: VideoCandidate,
    segments: Sequence[TranscriptSegment],
    sponsor_ranges: Sequence[SponsorInterval],
    reference_names: Sequence[str],
    reference_reads: Sequence[ReferenceRead],
    *,
    threshold: float = SPONSOR_SIMILARITY_THRESHOLD,
    test_reference_names: Sequence[str] = (),
) -> list[CollisionCheck]:
    checks: list[CollisionCheck] = []
    test_names = {
        normalized_name(value) for value in test_reference_names
    } | {
        normalized_name(value.show) for value in reference_reads if value.split == "test"
    }
    for reference_show in sorted(reference_names, key=normalized_name):
        match = names_collide(candidate.channel, reference_show)
        is_test = normalized_name(reference_show) in test_names
        checks.append(CollisionCheck(
            candidate_id=candidate.youtube_id,
            reference_show=reference_show,
            reference_slug="",
            reference_split="test" if is_test else "dev",
            name_match=match,
            fatal=match and is_test,
            reason="test_name_collision" if match and is_test else ("dev_name_overlap" if match else None),
        ))
    # Replace the synthetic split above with the actual per-show split where
    # possible, and compare every candidate sponsor interval with every read.
    for candidate_range in sponsor_ranges:
        candidate_text = interval_text(segments, candidate_range.start, candidate_range.end)
        if not candidate_text:
            continue
        for reference in reference_reads:
            similarity = sponsor_similarity(candidate_text, reference.text)
            if similarity < threshold:
                continue
            checks.append(CollisionCheck(
                candidate_id=candidate.youtube_id,
                reference_show=reference.show,
                reference_slug=reference.slug,
                reference_split=reference.split,
                sponsor_similarity=similarity,
                candidate_start=candidate_range.start,
                reference_start=reference.start,
                fatal=reference.split == "test",
                reason="test_sponsor_near_duplicate" if reference.split == "test" else "dev_sponsor_near_duplicate",
            ))
    return checks


def check_candidate_collisions(
    candidate: VideoCandidate,
    checks: Sequence[CollisionCheck],
) -> list[str]:
    reasons: list[str] = []
    if normalized_name(candidate.channel) == "waveform" or "waveform" in normalized_name(candidate.channel).split():
        reasons.append("waveform_excluded")
    for check in checks:
        if check.fatal and check.reason:
            if check.reason not in reasons:
                reasons.append(check.reason)
    return reasons


def _coverage_reasons(
    segments: Sequence[TranscriptSegment],
    sponsor_ranges: Sequence[SponsorInterval],
    tolerance: float,
) -> list[str]:
    start, end = transcript_coverage(segments)
    reasons = []
    for item in sponsor_ranges:
        if item.start < start - tolerance or item.end > end + tolerance:
            reasons.append("sponsor_outside_transcript_coverage")
            break
    return reasons


def preflight_candidate(
    candidate: VideoCandidate,
    *,
    transcript_payload: Any | None,
    sponsor_payload: Any | None,
    transcript_raw_sha256: str | None = None,
    sponsorblock_raw_sha256: str | None = None,
    metadata_raw_sha256: str | None = None,
    transcript_language: str | None = "en",
    transcript_generated: bool | None = None,
    retrieved_at: str | None = None,
    reference_names: Sequence[str] = (),
    reference_reads: Sequence[ReferenceRead] = (),
    test_reference_names: Sequence[str] = (),
    coverage_tolerance: float = DEFAULT_COVERAGE_TOLERANCE_SECONDS,
    similarity_threshold: float = SPONSOR_SIMILARITY_THRESHOLD,
) -> PreflightResult:
    result = PreflightResult(candidate=candidate, retrieved_at=retrieved_at)
    result.transcript_raw_sha256 = transcript_raw_sha256
    result.sponsorblock_raw_sha256 = sponsorblock_raw_sha256
    result.metadata_raw_sha256 = metadata_raw_sha256
    if not candidate.enabled:
        result.reject("disabled")
        return result
    if not YOUTUBE_ID_RE.fullmatch(candidate.youtube_id):
        result.reject("invalid_youtube_id")
    if not candidate.channel:
        result.reject("missing_channel")
    if not candidate.diagnosis:
        result.reject("missing_diagnosis")
    if normalized_name(candidate.channel) == "waveform" or "waveform" in normalized_name(candidate.channel).split():
        result.reject("waveform_excluded")
    if result.rejection_reasons and result.rejection_reason in {"invalid_youtube_id", "waveform_excluded"}:
        return result
    segments: list[TranscriptSegment] = []
    if transcript_payload is None:
        result.reject("transcript_unavailable")
    else:
        try:
            segments = normalize_transcript_segments(parse_transcript_payload(transcript_payload))
            result.transcript_available = True
            result.transcript_language = transcript_language
            result.transcript_generated = transcript_generated
            result.transcript_segment_count = len(segments)
            result.transcript_last_timestamp = transcript_coverage(segments)[1]
        except V3Error as exc:
            result.reject("transcript_unusable")
            result.warnings.append(str(exc))
            segments = []
    if sponsor_payload is None:
        result.reject("sponsorblock_unavailable")
        sponsor_ranges: list[SponsorInterval] = []
    else:
        try:
            sponsor_ranges, actions = normalize_sponsor_ranges(sponsor_payload)
            result.sponsor_segment_count = len(sponsor_ranges)
            result.sponsor_duration_seconds = sum(item.duration for item in sponsor_ranges)
            result.warnings.extend(action["action"] for action in actions if action.get("action") == "dropped_invalid")
            if candidate.partition == "hard_negative" and any(action.get("action") == "dropped_invalid" for action in actions):
                result.reject("malformed_sponsor_segment")
        except V3Error as exc:
            result.reject("sponsorblock_unusable")
            result.warnings.append(str(exc))
            sponsor_ranges = []
    if candidate.partition == "hard_negative" or not candidate.expected_sponsorblock:
        if result.sponsor_segment_count:
            result.reject("unexpected_sponsor_segment")
    elif result.sponsor_segment_count == 0:
        result.reject("missing_sponsor_segment")
    if segments and sponsor_ranges:
        for reason in _coverage_reasons(segments, sponsor_ranges, coverage_tolerance):
            result.reject(reason)
    if segments:
        result.collision_checks = collision_checks(
            candidate,
            segments,
            sponsor_ranges,
            reference_names,
            reference_reads,
            threshold=similarity_threshold,
            test_reference_names=test_reference_names,
        )
        for reason in check_candidate_collisions(candidate, result.collision_checks):
            result.reject(reason)
    # A hard negative has no AD source by contract; a normal candidate must
    # have an English track and at least one accepted SponsorBlock range.
    if not transcript_language:
        result.reject("transcript_language_unknown")
    elif not transcript_language.casefold().split("-")[0] == "en":
        result.reject("transcript_not_english")
    if not result.rejection_reasons:
        result.accepted = True
    return result


def _track_candidates(metadata: Mapping[str, Any]) -> list[dict[str, Any]]:
    tracks: list[dict[str, Any]] = []
    for generated, key in ((False, "subtitles"), (True, "automatic_captions")):
        values = metadata.get(key, {})
        if not isinstance(values, Mapping):
            continue
        for language_code, entries in values.items():
            code = str(language_code)
            if code.casefold().split("-")[0] != "en":
                continue
            if not isinstance(entries, list):
                continue
            for entry in entries:
                if not isinstance(entry, Mapping) or not entry.get("url"):
                    continue
                ext = str(entry.get("ext", ""))
                ext_rank = {"json3": 0, "srv3": 1, "vtt": 2, "ttml": 3}.get(ext, 9)
                tracks.append({
                    "language_code": code,
                    "language": str(entry.get("name", code)),
                    "generated": generated,
                    "ext": ext,
                    "url": str(entry["url"]),
                    "rank": (generated, 0 if code.casefold() == "en" else 1, ext_rank, code, str(entry.get("url"))),
                })
    return sorted(tracks, key=lambda row: row["rank"])


def select_english_caption_track(metadata: Mapping[str, Any]) -> dict[str, Any]:
    candidates = _track_candidates(metadata)
    if not candidates:
        raise V3Error("no English manual or auto caption track")
    selected = dict(candidates[0])
    selected.pop("rank", None)
    return selected


def _http_get(
    url: str,
    *,
    timeout: float = 30.0,
    user_agent: str = "ad-detection-model/v3",
    max_attempts: int = 3,
    not_found_empty: bool = False,
) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": user_agent, "Accept": "*/*"})
    for attempt in range(max(1, max_attempts)):
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:  # noqa: S310 - URL is provider-selected.
                return response.read()
        except urllib.error.HTTPError as exc:
            if exc.code == 404 and not_found_empty:
                return b"[]"
            retryable = exc.code == 429 or 500 <= exc.code < 600
            if not retryable or attempt + 1 >= max_attempts:
                raise V3Error(f"GET {url} failed with HTTP {exc.code}") from exc
            retry_after = exc.headers.get("Retry-After")
            try:
                delay = float(retry_after) if retry_after else 2.0 ** attempt
            except (TypeError, ValueError):
                delay = 2.0 ** attempt
            time.sleep(min(60.0, max(0.0, delay)))
        except urllib.error.URLError as exc:
            if attempt + 1 >= max_attempts:
                raise V3Error(f"GET {url} failed: {exc.reason}") from exc
            time.sleep(min(60.0, 2.0 ** attempt))
    raise V3Error(f"GET {url} failed")  # pragma: no cover - loop always returns/raises.


class YTDlpProvider:
    """Network provider using yt-dlp metadata/caption extraction only.

    ``skip_download=True`` and the absence of an output template/format are
    intentional safeguards: this provider never asks yt-dlp for audio/video.
    """

    def __init__(self, *, timeout: float = 30.0, user_agent: str = "ad-detection-model/v3") -> None:
        self.timeout = timeout
        self.user_agent = user_agent

    @staticmethod
    def video_url(youtube_id: str) -> str:
        return f"https://www.youtube.com/watch?v={urllib.parse.quote(youtube_id)}"

    def metadata(self, youtube_id: str) -> Mapping[str, Any]:
        try:
            import yt_dlp  # type: ignore
        except ImportError:
            # ``yt-dlp`` is commonly installed as a standalone executable on
            # macOS rather than in this project's virtualenv.  The fallback
            # preserves the same metadata-only contract and never selects or
            # writes a media format.
            command = [
                "yt-dlp", "--dump-single-json", "--skip-download",
                "--no-playlist", "--no-warnings", "--ignore-no-formats-error",
                "--socket-timeout", str(self.timeout), self.video_url(youtube_id),
            ]
            try:
                completed = subprocess.run(
                    command, capture_output=True, text=True,
                    timeout=max(60.0, self.timeout * 3.0), check=False,
                )
            except (OSError, subprocess.SubprocessError) as exc:
                raise V3Error(f"yt-dlp metadata failed for {youtube_id}: {exc}") from exc
            if completed.returncode != 0:
                detail = (completed.stderr or completed.stdout).strip()[-1000:]
                raise V3Error(f"yt-dlp metadata failed for {youtube_id}: {detail}")
            try:
                info = json.loads(completed.stdout)
            except json.JSONDecodeError as exc:
                raise V3Error(f"yt-dlp metadata for {youtube_id} is invalid JSON") from exc
        else:
            options = {
                "skip_download": True,
                "noplaylist": True,
                "quiet": True,
                "no_warnings": True,
                "ignore_no_formats_error": True,
                "socket_timeout": self.timeout,
                "http_headers": {"User-Agent": self.user_agent},
            }
            try:
                with yt_dlp.YoutubeDL(options) as downloader:
                    info = downloader.extract_info(self.video_url(youtube_id), download=False)
            except Exception as exc:  # yt-dlp exposes version-specific exception classes.
                raise V3Error(f"yt-dlp metadata failed for {youtube_id}: {exc}") from exc
        if not isinstance(info, Mapping):
            raise V3Error(f"yt-dlp metadata for {youtube_id} is not an object")
        return dict(info)

    def sponsorblock(self, youtube_id: str) -> bytes:
        query = urllib.parse.urlencode({"videoID": youtube_id, "category": "sponsor"})
        return _http_get(
            f"https://sponsor.ajay.app/api/skipSegments?{query}",
            timeout=self.timeout,
            user_agent=self.user_agent,
            # SponsorBlock documents 404 as "no segments".  That is a valid
            # zero-label response for deliberate hard negatives, not a network
            # failure and never evidence that an expected-positive is usable.
            not_found_empty=True,
        )

    def captions(self, youtube_id: str, metadata: Mapping[str, Any]) -> tuple[Mapping[str, Any], bytes]:
        track = select_english_caption_track(metadata)
        return track, _http_get(str(track["url"]), timeout=self.timeout, user_agent=self.user_agent)


def fetch_candidates(
    candidates: Sequence[VideoCandidate],
    *,
    cache: ImmutableRawCache,
    provider: RawProvider,
    force: bool = False,
    sleep_seconds: float = 0.0,
    reference_names: Sequence[str] = (),
    reference_reads: Sequence[ReferenceRead] = (),
    test_reference_names: Sequence[str] = (),
    coverage_tolerance: float = DEFAULT_COVERAGE_TOLERANCE_SECONDS,
    similarity_threshold: float = SPONSOR_SIMILARITY_THRESHOLD,
) -> list[PreflightResult]:
    """Fetch metadata, SponsorBlock and captions without fetching media."""
    import time

    results: list[PreflightResult] = []
    for candidate in sorted(candidates, key=lambda row: row.youtube_id):
        result = PreflightResult(candidate=candidate)
        if not candidate.enabled:
            result.reject("disabled")
            results.append(result)
            continue
        if "waveform" in normalized_name(candidate.channel).split():
            result.reject("waveform_excluded")
            results.append(result)
            continue
        fetched_at = utc_now()
        try:
            metadata_cached = cache.read("metadata", candidate.youtube_id)
            if metadata_cached is None or force:
                metadata_value = provider.metadata(candidate.youtube_id)
                metadata_record = cache.put_json("metadata", candidate.youtube_id, metadata_value, source="yt-dlp", retrieved_at=fetched_at, force=force)
                metadata_value = dict(metadata_value)
            else:
                metadata_bytes, metadata_record = metadata_cached
                metadata_value = _read_json_bytes(metadata_bytes)
            sponsor_cached = cache.read("sponsorblock", candidate.youtube_id)
            if sponsor_cached is None or force:
                sponsor_bytes = provider.sponsorblock(candidate.youtube_id)
                sponsor_record = cache.put("sponsorblock", candidate.youtube_id, sponsor_bytes, source="sponsorblock_api", retrieved_at=fetched_at, force=force)
            else:
                sponsor_bytes, sponsor_record = sponsor_cached
            caption_cached = cache.read("captions", candidate.youtube_id)
            if caption_cached is None or force:
                track, caption_bytes = provider.captions(candidate.youtube_id, metadata_value)
                caption_record = cache.put("captions", candidate.youtube_id, caption_bytes, source="yt-dlp", content_type=f"text/{track.get('ext', 'plain')}", retrieved_at=fetched_at, force=force)
                cache.put_json("caption-meta", candidate.youtube_id, dict(track), source="yt-dlp", retrieved_at=fetched_at, force=force)
                caption_payload = caption_bytes
                transcript_language = str(track.get("language_code", ""))
                transcript_generated = bool(track.get("generated", False))
            else:
                caption_bytes, caption_record = caption_cached
                caption_payload = caption_bytes
                track_cached = cache.read("caption-meta", candidate.youtube_id)
                track = _read_json_bytes(track_cached[0]) if track_cached else {}
                if not isinstance(track, Mapping):
                    track = {}
                transcript_language = str(track.get("language_code", "")) or None
                transcript_generated = bool(track.get("generated")) if track else None
            # Keep selected-track metadata in the status result, not in raw
            # caption bytes; processing only depends on bytes plus this label.
            result = preflight_candidate(
                candidate,
                transcript_payload=caption_payload,
                sponsor_payload=sponsor_bytes,
                transcript_raw_sha256=caption_record.sha256,
                sponsorblock_raw_sha256=sponsor_record.sha256,
                metadata_raw_sha256=metadata_record.sha256,
                transcript_language=transcript_language,
                transcript_generated=transcript_generated,
                retrieved_at=fetched_at,
                reference_names=reference_names,
                reference_reads=reference_reads,
                test_reference_names=test_reference_names,
                coverage_tolerance=coverage_tolerance,
                similarity_threshold=similarity_threshold,
            )
            result.metadata_title = str(metadata_value.get("title")) if metadata_value.get("title") is not None else None
            result.metadata_channel = str(metadata_value.get("channel", metadata_value.get("uploader", ""))) or None
            if metadata_value.get("duration") is not None:
                try:
                    result.metadata_duration_seconds = _number(metadata_value.get("duration"), f"{candidate.youtube_id}.duration")
                except V3Error:
                    result.warnings.append("invalid_video_duration")
        except Exception as exc:
            result.reject("fetch_failed")
            result.warnings.append(str(exc))
        results.append(result)
        if sleep_seconds > 0:
            time.sleep(sleep_seconds)
    return results


def _read_json_bytes(body: bytes) -> Any:
    try:
        return json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise V3Error(f"cached metadata is not JSON: {exc}") from exc


def _status_rows(results: Sequence[PreflightResult]) -> list[dict[str, Any]]:
    return [item.as_dict() for item in sorted(results, key=lambda value: value.candidate.youtube_id)]


def write_preflight_report(results: Sequence[PreflightResult], output: str | os.PathLike[str]) -> tuple[Path, Path]:
    path = Path(output)
    if path.suffix.lower() == ".csv":
        json_path = path.with_suffix(".json")
        csv_path = path
    else:
        json_path = path.with_suffix(".json")
        csv_path = path.with_suffix(".csv")
    rows = _status_rows(results)
    payload = {
        "dataset_version": V3_VERSION,
        "generated_at": utc_now(),
        "requested": len(rows),
        "accepted": sum(1 for row in rows if row["accepted"]),
        "rejected": sum(1 for row in rows if not row["accepted"]),
        "rows": rows,
    }
    _write_json(json_path, payload)
    columns = [
        "youtube_id", "channel", "partition", "accepted", "rejection_reason", "rejection_reasons",
        "transcript_available", "transcript_language", "transcript_generated", "transcript_segment_count",
        "transcript_last_timestamp", "sponsor_segment_count", "sponsor_duration_seconds", "diagnosis",
        "label_origin", "transcript_raw_sha256", "sponsorblock_raw_sha256", "metadata_raw_sha256", "retrieved_at",
        "metadata_title", "metadata_channel", "metadata_duration_seconds",
    ]
    csv_path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary_name = tempfile.mkstemp(prefix=f".{csv_path.name}.", dir=str(csv_path.parent), text=True)
    temporary = Path(temporary_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as handle:
            writer = csv.DictWriter(handle, fieldnames=columns)
            writer.writeheader()
            for row in rows:
                flattened = dict(row)
                flattened["rejection_reasons"] = ";".join(row["rejection_reasons"])
                flattened.pop("collision_checks", None)
                flattened.pop("warnings", None)
                writer.writerow({column: flattened.get(column) for column in columns})
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, csv_path)
    finally:
        temporary.unlink(missing_ok=True)
    return json_path, csv_path


def read_preflight_report(path: str | os.PathLike[str]) -> list[PreflightResult]:
    payload = _read_json(Path(path))
    rows = payload.get("rows", []) if isinstance(payload, Mapping) else []
    results: list[PreflightResult] = []
    for raw in rows:
        if not isinstance(raw, Mapping):
            continue
        candidate = VideoCandidate.from_mapping(raw)
        result = PreflightResult(candidate=candidate)
        result.accepted = bool(raw.get("accepted", False))
        result.rejection_reasons = [str(item) for item in raw.get("rejection_reasons", [])]
        if not result.rejection_reasons and raw.get("rejection_reason"):
            result.rejection_reasons = [str(raw["rejection_reason"])]
        raw_checks = raw.get("collision_checks", [])
        if isinstance(raw_checks, list):
            result.collision_checks = [
                CollisionCheck(
                    candidate_id=str(item.get("candidate_id", candidate.youtube_id)),
                    reference_show=str(item.get("reference_show", "")),
                    reference_slug=str(item.get("reference_slug", "")),
                    reference_split=str(item.get("reference_split", "unknown")),
                    name_match=bool(item.get("name_match", False)),
                    sponsor_similarity=(float(item["sponsor_similarity"]) if item.get("sponsor_similarity") is not None else None),
                    candidate_start=(float(item["candidate_start"]) if item.get("candidate_start") is not None else None),
                    reference_start=(float(item["reference_start"]) if item.get("reference_start") is not None else None),
                    fatal=bool(item.get("fatal", False)),
                    reason=(str(item["reason"]) if item.get("reason") is not None else None),
                )
                for item in raw_checks if isinstance(item, Mapping)
            ]
        for name in (
            "transcript_available", "transcript_segment_count", "transcript_last_timestamp", "sponsor_segment_count",
            "sponsor_duration_seconds", "transcript_raw_sha256", "sponsorblock_raw_sha256", "metadata_raw_sha256",
            "retrieved_at", "transcript_language", "transcript_generated", "label_origin",
            "metadata_title", "metadata_channel", "metadata_duration_seconds",
        ):
            if hasattr(result, name) and name in raw:
                setattr(result, name, raw[name])
        results.append(result)
    return results


def build_episode_artifacts(
    results: Sequence[PreflightResult],
    *,
    cache: ImmutableRawCache,
    root: Path,
    config: Mapping[str, Any],
    reference_names: Sequence[str] = (),
    reference_reads: Sequence[ReferenceRead] = (),
    test_reference_names: Sequence[str] = (),
) -> list[PreflightResult]:
    """Normalize accepted cache entries and write canonical episode/timeline files."""
    normalized_root = resolve_path(root, str(config.get("normalized_dir", "data/normalized/v3")))
    processed_root = resolve_path(root, str(config.get("processed_dir", "data/processed/v3")))
    output: list[PreflightResult] = []
    for prior in sorted(results, key=lambda value: value.candidate.youtube_id):
        candidate = prior.candidate
        if not prior.accepted:
            output.append(prior)
            continue
        caption_value = cache.read("captions", candidate.youtube_id, prior.transcript_raw_sha256)
        sponsor_value = cache.read("sponsorblock", candidate.youtube_id, prior.sponsorblock_raw_sha256)
        if caption_value is None or sponsor_value is None:
            prior.reject("raw_cache_missing")
            output.append(prior)
            continue
        try:
            segments = normalize_transcript_segments(parse_transcript_payload(caption_value[0], context=candidate.youtube_id))
            sponsor_ranges, actions = normalize_sponsor_ranges(sponsor_value[0])
            # Re-run collision checks from the exact bytes selected by the
            # manifest; this prevents a force refresh from changing a build.
            checks = collision_checks(
                candidate,
                segments,
                sponsor_ranges,
                reference_names,
                reference_reads,
                threshold=float(config.get("sponsor_similarity_threshold", SPONSOR_SIMILARITY_THRESHOLD)),
                test_reference_names=test_reference_names,
            )
            prior.collision_checks = checks
            for reason in check_candidate_collisions(candidate, checks):
                prior.reject(reason)
            if prior.rejection_reasons:
                output.append(prior)
                continue
            timeline = build_timeline(
                segments,
                sponsor_ranges,
                ignore_seconds=float(config.get("ignore_boundary_seconds", DEFAULT_IGNORE_SECONDS)),
            )
            video_id = candidate.youtube_id
            actual_channel = prior.metadata_channel or candidate.channel
            _write_json(normalized_root / "transcripts" / f"{video_id}.json", {
                "youtube_id": video_id,
                "language": prior.transcript_language,
                "generated": prior.transcript_generated,
                "segments": [item.as_dict() for item in segments],
                "raw_sha256": prior.transcript_raw_sha256,
            })
            _write_json(normalized_root / "sponsorblock" / f"{video_id}.json", {
                "youtube_id": video_id,
                "sponsor_ranges": [item.as_dict() for item in sponsor_ranges],
                "raw_sha256": prior.sponsorblock_raw_sha256,
                "normalization_actions": actions,
            })
            _write_json(normalized_root / "episodes" / f"{video_id}.json", {
                "youtube_id": video_id,
                "channel": actual_channel,
                "title": prior.metadata_title or candidate.title,
                "source_channel": prior.metadata_channel,
                "duration_seconds": prior.metadata_duration_seconds,
                "partition": candidate.partition,
                "source": "hard_negative" if candidate.partition == "hard_negative" else "youtube",
                "transcript_source": "youtube_auto" if prior.transcript_generated else "youtube_manual",
                "label_origin": "sponsorblock",
                "diagnosis": candidate.diagnosis,
                "retrieved_at": prior.retrieved_at,
                "transcript": [item.as_dict() for item in segments],
                "sponsor_ranges": [item.as_dict() for item in sponsor_ranges],
                "transcript_raw_sha256": prior.transcript_raw_sha256,
                "sponsorblock_raw_sha256": prior.sponsorblock_raw_sha256,
            })
            transcript_start, coverage_end = transcript_coverage(segments)
            _write_json(processed_root / "timelines" / f"{video_id}.json", {
                "youtube_id": video_id,
                "coverage_start": 0.0,
                "transcript_first_timestamp": transcript_start,
                "coverage_end": coverage_end,
                "intervals": [item.as_dict() for item in timeline],
            })
        except V3Error as exc:
            prior.reject("build_failed")
            prior.warnings.append(str(exc))
        output.append(prior)
    return output


@dataclass(frozen=True)
class SponsorReadRef:
    youtube_id: str
    channel: str
    partition: str
    start: float
    end: float
    text: str


@dataclass
class DedupResult:
    kept: list[SponsorReadRef]
    dropped: list[SponsorReadRef]
    comparisons: list[dict[str, Any]]


def collect_sponsor_reads(
    results: Sequence[PreflightResult],
    *,
    cache: ImmutableRawCache,
    root: Path,
    config: Mapping[str, Any],
) -> list[SponsorReadRef]:
    normalized_root = resolve_path(root, str(config.get("normalized_dir", "data/normalized/v3")))
    values: list[SponsorReadRef] = []
    for result in results:
        if not result.accepted or result.candidate.partition != "train":
            continue
        path = normalized_root / "episodes" / f"{result.candidate.youtube_id}.json"
        if not path.exists():
            continue
        payload = _read_json(path)
        segments = parse_transcript_payload(payload.get("transcript", []), context=str(path))
        for item in payload.get("sponsor_ranges", []):
            if not isinstance(item, Mapping):
                continue
            start = _number(item.get("start"), f"{path}.sponsor.start")
            end = _number(item.get("end"), f"{path}.sponsor.end")
            values.append(SponsorReadRef(
                result.candidate.youtube_id,
                result.candidate.channel,
                result.candidate.partition,
                start,
                end,
                interval_text(segments, start, end),
            ))
    return values


def deduplicate_sponsor_reads(
    reads: Sequence[SponsorReadRef],
    *,
    threshold: float = SPONSOR_SIMILARITY_THRESHOLD,
    max_per_cluster: int = 3,
) -> DedupResult:
    """Cluster same-channel reads and retain at most three source segments."""
    ordered = sorted(reads, key=lambda item: (item.channel.casefold(), item.youtube_id, item.start, item.end))
    comparisons: list[dict[str, Any]] = []
    adjacency: dict[int, set[int]] = defaultdict(set)
    for left_index, left in enumerate(ordered):
        for right_index in range(left_index + 1, len(ordered)):
            right = ordered[right_index]
            if normalized_name(left.channel) != normalized_name(right.channel):
                continue
            similarity = sponsor_similarity(left.text, right.text)
            comparisons.append({
                "channel": left.channel,
                "video_a": left.youtube_id,
                "video_b": right.youtube_id,
                "segment_a_start": left.start,
                "segment_b_start": right.start,
                "jaccard_similarity": similarity,
                "decision": "KEEP",
            })
            if similarity >= threshold:
                adjacency[left_index].add(right_index)
                adjacency[right_index].add(left_index)
    seen: set[int] = set()
    kept: list[SponsorReadRef] = []
    dropped: list[SponsorReadRef] = []
    for index in range(len(ordered)):
        if index in seen:
            continue
        component: list[int] = []
        queue = deque([index])
        seen.add(index)
        while queue:
            current = queue.popleft()
            component.append(current)
            for neighbor in sorted(adjacency.get(current, set())):
                if neighbor not in seen:
                    seen.add(neighbor)
                    queue.append(neighbor)
        component.sort(key=lambda value: (ordered[value].youtube_id, ordered[value].start, ordered[value].end))
        # Prefer different source videos; only then use stable id/time order.
        chosen: list[int] = []
        for candidate_index in component:
            if len(chosen) >= max_per_cluster:
                break
            if ordered[candidate_index].youtube_id not in {ordered[value].youtube_id for value in chosen}:
                chosen.append(candidate_index)
        for candidate_index in component:
            if candidate_index not in chosen and len(chosen) < max_per_cluster:
                chosen.append(candidate_index)
        for candidate_index in component:
            if candidate_index in chosen:
                kept.append(ordered[candidate_index])
            else:
                dropped.append(ordered[candidate_index])
                for comparison in comparisons:
                    if comparison["video_a"] == ordered[candidate_index].youtube_id and abs(float(comparison["segment_a_start"]) - ordered[candidate_index].start) < 1e-9 or comparison["video_b"] == ordered[candidate_index].youtube_id and abs(float(comparison["segment_b_start"]) - ordered[candidate_index].start) < 1e-9:
                        if comparison["jaccard_similarity"] >= threshold:
                            comparison["decision"] = "DROP_DUPLICATE"
    return DedupResult(sorted(kept, key=lambda item: (item.youtube_id, item.start)), sorted(dropped, key=lambda item: (item.youtube_id, item.start)), comparisons)


def write_dedup_report(result: DedupResult, path: str | os.PathLike[str]) -> Path:
    destination = Path(path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    columns = ["channel", "video_a", "video_b", "segment_a_start", "segment_b_start", "jaccard_similarity", "decision"]
    fd, temporary_name = tempfile.mkstemp(prefix=f".{destination.name}.", dir=str(destination.parent), text=True)
    temporary = Path(temporary_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as handle:
            writer = csv.DictWriter(handle, fieldnames=columns)
            writer.writeheader()
            for row in result.comparisons:
                writer.writerow(row)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)
    return destination


def write_accepted_manifest(
    results: Sequence[PreflightResult],
    path: str | os.PathLike[str],
    *,
    source_manifest_sha256: str | None = None,
    config_sha256: str | None = None,
) -> Path:
    rows = []
    for result in sorted(results, key=lambda item: item.candidate.youtube_id):
        if not result.accepted:
            continue
        rows.append({
            "youtube_id": result.candidate.youtube_id,
            "channel": result.metadata_channel or result.candidate.channel,
            "partition": result.candidate.partition,
            "source": "hard_negative" if result.candidate.partition == "hard_negative" else "youtube",
            "title": result.metadata_title or result.candidate.title,
            "source_channel": result.metadata_channel,
            "duration_seconds": result.metadata_duration_seconds,
            "label_origin": result.label_origin,
            "diagnosis": result.candidate.diagnosis,
            "diagnosis_ref": result.candidate.diagnosis_ref,
            "transcript_source": "youtube_auto" if result.transcript_generated else "youtube_manual",
            "transcript_language": result.transcript_language,
            "transcript_generated": result.transcript_generated,
            "transcript_raw_sha256": result.transcript_raw_sha256,
            "sponsorblock_raw_sha256": result.sponsorblock_raw_sha256,
            "metadata_raw_sha256": result.metadata_raw_sha256,
            "retrieved_at": result.retrieved_at,
            "sponsor_segment_count": result.sponsor_segment_count,
            "sponsor_duration_seconds": result.sponsor_duration_seconds,
            "hard_negative": result.candidate.partition == "hard_negative",
        })
    destination = Path(path)
    payload = {
        "dataset_version": V3_VERSION,
        "rows": rows,
        "manifest_sha256": sha256_bytes(canonical_json_bytes(rows)),
    }
    if source_manifest_sha256:
        payload["source_manifest_sha256"] = source_manifest_sha256
    if config_sha256:
        payload["config_sha256"] = config_sha256
    _write_json(destination, payload)
    return destination


def freeze_json_manifest(source: str | os.PathLike[str], destination: str | os.PathLike[str]) -> Path:
    """Register a JSON manifest with a stable content hash, refusing drift."""
    source_path = Path(source)
    payload = _read_json(source_path)
    rows = payload.get("rows", []) if isinstance(payload, Mapping) else []
    if not isinstance(rows, list) or len(rows) < DEFAULT_MIN_ACCEPTED:
        raise V3Error(
            f"refusing to freeze corpus below the {DEFAULT_MIN_ACCEPTED}-video floor"
        )
    digest = sha256_bytes(canonical_json_bytes(payload))
    destination_path = Path(destination)
    if destination_path.exists():
        existing = _read_json(destination_path)
        if not isinstance(existing, Mapping) or str(existing.get("content_sha256", "")) != digest:
            raise V3Error(f"frozen manifest changed: {destination_path}")
        return destination_path
    _write_json(destination_path, {
        "schema_version": 1,
        "frozen": True,
        "source": str(source_path),
        "content_sha256": digest,
        "content": payload,
    })
    return destination_path


def validate_dataset(
    results: Sequence[PreflightResult],
    *,
    root: Path | None = None,
    config: Mapping[str, Any] | None = None,
    min_accepted: int | None = None,
) -> dict[str, Any]:
    config = config or {}
    rows = sorted(results, key=lambda item: item.candidate.youtube_id)
    errors = validate_candidates([row.candidate for row in rows], require_diagnosis=True)
    accepted = [row for row in rows if row.accepted]
    ids = [row.candidate.youtube_id for row in accepted]
    if len(ids) != len(set(ids)):
        errors.append("duplicate_accepted_ids")
    for row in accepted:
        if "waveform" in normalized_name(row.candidate.channel).split():
            errors.append(f"{row.candidate.youtube_id}:waveform_accepted")
        if row.candidate.partition == "hard_negative" and row.sponsor_segment_count:
            errors.append(f"{row.candidate.youtube_id}:hard_negative_has_sponsor")
        if row.candidate.partition != "hard_negative" and row.sponsor_segment_count == 0:
            errors.append(f"{row.candidate.youtube_id}:normal_missing_sponsor")
        if not row.transcript_available:
            errors.append(f"{row.candidate.youtube_id}:missing_transcript")
        for check in row.collision_checks:
            if check.fatal:
                errors.append(f"{row.candidate.youtube_id}:fatal_collision:{check.reason or 'unknown'}")
    if root is not None:
        raw_root = resolve_path(root, str(config.get("raw_dir", "data/raw/v3")))
        normalized_root = resolve_path(root, str(config.get("normalized_dir", "data/normalized/v3")))
        processed_root = resolve_path(root, str(config.get("processed_dir", "data/processed/v3")))
        cache = ImmutableRawCache(raw_root)
        for row in accepted:
            video_id = row.candidate.youtube_id
            for kind, digest in (("captions", row.transcript_raw_sha256), ("sponsorblock", row.sponsorblock_raw_sha256)):
                if not digest or cache.read(kind, video_id, digest) is None:
                    errors.append(f"{video_id}:missing_or_mismatched_cache:{kind}")
            episode_path = normalized_root / "episodes" / f"{video_id}.json"
            timeline_path = processed_root / "timelines" / f"{video_id}.json"
            if not episode_path.exists() or not timeline_path.exists():
                errors.append(f"{video_id}:missing_processed_artifact")
            else:
                try:
                    timeline_payload = _read_json(timeline_path)
                    intervals = [TimelineInterval(float(item["start"]), float(item["end"]), str(item["label"])) for item in timeline_payload.get("intervals", [])]
                    validate_timeline(
                        intervals,
                        coverage_start=float(timeline_payload["coverage_start"]),
                        coverage_end=float(timeline_payload["coverage_end"]),
                    )
                except (KeyError, TypeError, ValueError, V3Error) as exc:
                    errors.append(f"{video_id}:invalid_timeline:{exc}")
    required = int(config.get("min_accepted_videos", DEFAULT_MIN_ACCEPTED) if min_accepted is None else min_accepted)
    if len(accepted) < required:
        errors.append(f"accepted_below_floor:{len(accepted)}<{required}")
    by_partition: dict[str, int] = defaultdict(int)
    for row in accepted:
        by_partition[row.candidate.partition] += 1
    return {
        "dataset_version": V3_VERSION,
        "requested": len(rows),
        "accepted": len(accepted),
        "rejected": len(rows) - len(accepted),
        "accepted_by_partition": dict(sorted(by_partition.items())),
        "errors": errors,
        "valid": not errors,
    }


def write_dataset_report(
    results: Sequence[PreflightResult],
    path: str | os.PathLike[str],
    *,
    dedup: DedupResult | None = None,
) -> Path:
    stats = validate_dataset(results, min_accepted=0)
    reasons: dict[str, int] = defaultdict(int)
    accepted = [row for row in results if row.accepted]
    channels: dict[str, int] = defaultdict(int)
    caption_sources: dict[str, int] = defaultdict(int)
    diagnoses: dict[str, int] = defaultdict(int)
    for row in results:
        for reason in row.rejection_reasons:
            reasons[reason] += 1
    for row in accepted:
        channels[row.candidate.channel] += 1
        caption_sources["youtube_auto" if row.transcript_generated else "youtube_manual"] += 1
        diagnoses[row.candidate.diagnosis] += 1
    collision_checks_total = sum(len(row.collision_checks) for row in accepted)
    collision_name_matches = sum(
        1 for row in accepted for check in row.collision_checks if check.name_match
    )
    collision_similarity_matches = sum(
        1 for row in accepted for check in row.collision_checks
        if check.sponsor_similarity is not None
        and check.sponsor_similarity >= SPONSOR_SIMILARITY_THRESHOLD
    )
    sponsor_segments = sum(row.sponsor_segment_count for row in accepted)
    sponsor_seconds = sum(row.sponsor_duration_seconds for row in accepted)
    lines = [
        f"# V3 corpus report",
        "",
        f"- Dataset version: `{V3_VERSION}`",
        f"- Requested: **{stats['requested']}**",
        f"- Accepted: **{stats['accepted']}**",
        f"- Rejected: **{stats['rejected']}**",
        f"- Accepted by partition: `{json.dumps(stats['accepted_by_partition'], sort_keys=True)}`",
        "",
        "## Rejection reasons",
        "",
    ]
    if reasons:
        lines.extend(f"- `{key}`: {value}" for key, value in sorted(reasons.items()))
    else:
        lines.append("- None")
    lines.extend([
        "",
        "## Composition and provenance",
        "",
        f"- Channels: {len(channels)}",
        f"- Sponsor intervals: {sponsor_segments}",
        f"- Sponsor-labelled seconds: {sponsor_seconds:.1f}",
        f"- Caption sources: `{json.dumps(dict(sorted(caption_sources.items())), sort_keys=True)}`",
        "- Label origin: SponsorBlock `sponsor` intervals with `actionType=skip`; hard negatives have zero intervals.",
        "- Acquisition downloaded metadata, transcripts, and SponsorBlock responses only; no audio or video.",
        "",
        "Accepted channels:",
        "",
    ])
    lines.extend(
        f"- {channel}: {count}"
        for channel, count in sorted(channels.items(), key=lambda item: (-item[1], item[0].casefold()))
    )
    lines.extend([
        "",
        "## Frozen-split collision audit",
        "",
        "- Waveform candidates accepted: 0",
        f"- Candidate-to-dev/test checks recorded: {collision_checks_total}",
        f"- Accepted name collisions: {collision_name_matches}",
        f"- Accepted sponsor-read similarities at or above {SPONSOR_SIMILARITY_THRESHOLD:.2f}: {collision_similarity_matches}",
        "- A test name/read collision is fatal during preflight; absent labels or transcripts do not count as a clean check.",
        "",
        "## Registered acquisition diagnoses",
        "",
    ])
    lines.extend(
        f"- {diagnosis}: {count}"
        for diagnosis, count in sorted(diagnoses.items(), key=lambda item: (item[0].casefold(), item[1]))
    )
    if dedup is not None:
        lines.extend([
            "",
            "## Sponsor-read deduplication",
            "",
            f"- Compared pairs: {len(dedup.comparisons)}",
            f"- Kept reads: {len(dedup.kept)}",
            f"- Dropped duplicate reads: {len(dedup.dropped)}",
            "- Scope: train-partition SponsorBlock reads, clustered within channel by normalized-token Jaccard similarity.",
        ])
    destination = Path(path)
    _atomic_write(destination, ("\n".join(lines) + "\n").encode("utf-8"), overwrite=True)
    return destination


def discover(config_path: str | os.PathLike[str], *, root: Path) -> list[VideoCandidate]:
    config = load_config(resolve_path(root, config_path))
    manifest_path = resolve_path(root, str(config["manifest"]))
    rows = load_candidates(manifest_path)
    errors = validate_candidates(rows)
    if errors:
        raise V3Error("candidate manifest invalid: " + "; ".join(errors))
    return rows


def _config_reference(root: Path, config: Mapping[str, Any]) -> tuple[list[str], list[ReferenceRead], list[str]]:
    splits_path = str(config.get("splits", "data/manifests/splits-v2.json"))
    episodes_path = str(config.get("episodes", "data/manifests/episodes.json"))
    names, reads = build_reference_index(
        root,
        splits_path=splits_path,
        episodes_path=episodes_path,
        labels_path=str(config.get("labels", "data/manifests/labels-v2.json")),
    )
    return names, reads, reference_test_names(root, splits_path=splits_path, episodes_path=episodes_path)


def command_main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--config", default="configs/v3-corpus.yaml")
    parser.add_argument("--manifest")
    parser.add_argument("--video-id")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--min-accepted", type=int)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("discover", "fetch", "preflight", "build", "freeze", "validate", "report", "all"):
        child = sub.add_parser(name)
        # Accept the documented ``discover --config ...`` form as well as the
        # global ``--config ... discover`` form.  Suppressed defaults ensure a
        # child parser does not erase a value parsed by the parent parser.
        child.add_argument("--project-root", default=argparse.SUPPRESS)
        child.add_argument("--config", default=argparse.SUPPRESS)
        child.add_argument("--manifest", default=argparse.SUPPRESS)
        child.add_argument("--video-id", default=argparse.SUPPRESS)
        child.add_argument("--force", action="store_true", default=argparse.SUPPRESS)
        child.add_argument("--offline", action="store_true", default=argparse.SUPPRESS)
        child.add_argument("--min-accepted", type=int, default=argparse.SUPPRESS)
    args = parser.parse_args(list(argv) if argv is not None else None)
    root = Path(args.project_root).resolve()
    config = load_config(resolve_path(root, args.config))
    manifest_path = resolve_path(root, args.manifest or str(config["manifest"]))
    candidates = load_candidates(manifest_path)
    if args.video_id:
        candidates = [row for row in candidates if row.youtube_id == args.video_id]
        if not candidates:
            raise V3Error(f"unknown video id: {args.video_id}")
    errors = validate_candidates(candidates)
    if errors:
        raise V3Error("candidate manifest invalid: " + "; ".join(errors))
    reports_root = resolve_path(root, str(config.get("reports_dir", "data/reports/v3")))
    cache = ImmutableRawCache(resolve_path(root, str(config.get("raw_dir", "data/raw/v3"))))
    if args.command == "discover":
        output = resolve_path(root, str(config.get("discovered_manifest", "data/manifests/v3-discovered.json")))
        _write_json(output, {"dataset_version": V3_VERSION, "rows": [row.as_dict() for row in candidates], "manifest_sha256": sha256_bytes(canonical_json_bytes([row.as_dict() for row in candidates]))})
        print(output)
        return 0
    if args.command in {"fetch", "all"}:
        if args.offline:
            raise V3Error("fetch requires network; omit --offline")
        reference_names, reference_reads, test_names = _config_reference(root, config)
        results = fetch_candidates(
            candidates,
            cache=cache,
            provider=YTDlpProvider(),
            force=args.force,
            reference_names=reference_names,
            reference_reads=reference_reads,
            test_reference_names=test_names,
            coverage_tolerance=float(config.get("coverage_tolerance_seconds", DEFAULT_COVERAGE_TOLERANCE_SECONDS)),
            similarity_threshold=float(config.get("sponsor_similarity_threshold", SPONSOR_SIMILARITY_THRESHOLD)),
            sleep_seconds=float(config.get("request_sleep_seconds", 0.15)),
        )
        write_preflight_report(results, reports_root / "preflight")
        if args.command == "fetch":
            return 0
    else:
        report_path = reports_root / "preflight.json"
        if not report_path.exists():
            raise V3Error(f"preflight report missing: {report_path}; run fetch or provide cached fixtures")
        results = read_preflight_report(report_path)
    reference_names, reference_reads, test_names = _config_reference(root, config)
    if args.command == "preflight":
        refreshed: list[PreflightResult] = []
        for result in results:
            candidate = result.candidate
            caption = cache.read("captions", candidate.youtube_id, result.transcript_raw_sha256)
            sponsor = cache.read("sponsorblock", candidate.youtube_id, result.sponsorblock_raw_sha256)
            refreshed.append(preflight_candidate(
                candidate,
                transcript_payload=caption[0] if caption else None,
                sponsor_payload=sponsor[0] if sponsor else None,
                transcript_raw_sha256=result.transcript_raw_sha256,
                sponsorblock_raw_sha256=result.sponsorblock_raw_sha256,
                metadata_raw_sha256=result.metadata_raw_sha256,
                transcript_language=result.transcript_language,
                transcript_generated=result.transcript_generated,
                retrieved_at=result.retrieved_at,
                reference_names=reference_names,
                reference_reads=reference_reads,
                test_reference_names=test_names,
                coverage_tolerance=float(config.get("coverage_tolerance_seconds", DEFAULT_COVERAGE_TOLERANCE_SECONDS)),
                similarity_threshold=float(config.get("sponsor_similarity_threshold", SPONSOR_SIMILARITY_THRESHOLD)),
            ))
        results = refreshed
        write_preflight_report(results, reports_root / "preflight")
        return 0
    if args.command in {"build", "all"}:
        results = build_episode_artifacts(results, cache=cache, root=root, config=config, reference_names=reference_names, reference_reads=reference_reads, test_reference_names=test_names)
        write_preflight_report(results, reports_root / "preflight")
        accepted_path = resolve_path(root, str(config.get("accepted_manifest", "data/manifests/v3-accepted.json")))
        write_accepted_manifest(
            results,
            accepted_path,
            source_manifest_sha256=manifest_hash(manifest_path),
            config_sha256=config_hash(resolve_path(root, args.config)),
        )
        dedup = deduplicate_sponsor_reads(collect_sponsor_reads(results, cache=cache, root=root, config=config), threshold=float(config.get("sponsor_similarity_threshold", SPONSOR_SIMILARITY_THRESHOLD)))
        write_dedup_report(dedup, reports_root / "sponsor_duplicates.csv")
        write_dataset_report(results, reports_root / "dataset_report.md", dedup=dedup)
        if args.command == "build":
            return 0
    if args.command == "freeze":
        accepted_path = resolve_path(root, str(config.get("accepted_manifest", "data/manifests/v3-accepted.json")))
        destination = resolve_path(root, str(config.get("frozen_manifest", "data/manifests/v3-frozen.json")))
        freeze_json_manifest(accepted_path, destination)
        print(destination)
        return 0
    if args.command == "report":
        write_dataset_report(results, reports_root / "dataset_report.md")
        return 0
    if args.command == "validate":
        summary = validate_dataset(
            results, root=root, config=config,
            min_accepted=args.min_accepted if args.min_accepted is not None else int(config.get("min_accepted_videos", DEFAULT_MIN_ACCEPTED)),
        )
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0 if summary["valid"] else 1
    if args.command == "all":
        accepted_path = resolve_path(root, str(config.get("accepted_manifest", "data/manifests/v3-accepted.json")))
        write_accepted_manifest(
            results,
            accepted_path,
            source_manifest_sha256=manifest_hash(manifest_path),
            config_sha256=config_hash(resolve_path(root, args.config)),
        )
        destination = resolve_path(root, str(config.get("frozen_manifest", "data/manifests/v3-frozen.json")))
        summary = validate_dataset(
            results, root=root, config=config,
            min_accepted=args.min_accepted if args.min_accepted is not None else int(config.get("min_accepted_videos", DEFAULT_MIN_ACCEPTED)),
        )
        if not summary["valid"]:
            print(json.dumps(summary, indent=2, sort_keys=True))
            return 1
        freeze_json_manifest(accepted_path, destination)
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0 if summary["valid"] else 1
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    try:
        return command_main(argv)
    except V3Error as exc:
        print(f"v3-corpus: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
