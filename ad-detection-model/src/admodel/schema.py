"""Strict readers for benchmark, transcript, and app-export schemas."""

from __future__ import annotations

import json
import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable, Iterator, Mapping


class SchemaError(ValueError):
    """Raised when an input does not satisfy the model data contract."""


@dataclass(frozen=True)
class Word:
    text: str
    start: float
    end: float
    confidence: float | None = None


@dataclass(frozen=True)
class TranscriptLine:
    index: int
    start: float
    end: float
    text: str
    words: tuple[Word, ...] = ()

    @property
    def midpoint(self) -> float:
        return (self.start + self.end) / 2.0


@dataclass(frozen=True)
class Transcript:
    slug: str
    lines: tuple[TranscriptLine, ...]
    duration: float
    source: str = ""
    metadata: Mapping[str, Any] = field(default_factory=dict)

    def __iter__(self) -> Iterator[TranscriptLine]:
        return iter(self.lines)

    def __len__(self) -> int:
        return len(self.lines)


@dataclass(frozen=True)
class AdBlock:
    start: float
    end: float
    start_line: int | None = None
    end_line: int | None = None
    category: str = ""
    advertisers: tuple[str, ...] = ()
    confidence: float | None = None
    verified: bool | None = None
    rationale: str = ""

    @property
    def duration(self) -> float:
        return max(0.0, self.end - self.start)

    def as_dict(self) -> dict[str, Any]:
        result: dict[str, Any] = {
            "startSec": self.start,
            "endSec": self.end,
        }
        if self.start_line is not None:
            result["startLine"] = self.start_line
        if self.end_line is not None:
            result["endLine"] = self.end_line
        if self.category:
            result["category"] = self.category
        if self.advertisers:
            result["advertisers"] = list(self.advertisers)
        if self.confidence is not None:
            result["confidence"] = self.confidence
        if self.verified is not None:
            result["verified"] = self.verified
        if self.rationale:
            result["rationale"] = self.rationale
        return result


@dataclass(frozen=True)
class GoldEpisode:
    slug: str
    duration: float
    blocks: tuple[AdBlock, ...]


@dataclass(frozen=True)
class AnnotationExportEpisode:
    show: str
    feed_url: str
    guid: str
    title: str
    duration: float


@dataclass(frozen=True)
class AnnotationExport:
    episode: AnnotationExportEpisode
    predictions: tuple[AdBlock, ...]
    annotations: tuple[AdBlock, ...]
    transcript: tuple[TranscriptLine, ...]
    raw: Mapping[str, Any] = field(default_factory=dict)


def _require(mapping: Mapping[str, Any], key: str, context: str) -> Any:
    if key not in mapping:
        raise SchemaError(f"{context}: missing required field {key!r}")
    return mapping[key]


def _number(value: Any, field_name: str, context: str) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError) as exc:
        raise SchemaError(f"{context}: {field_name} must be numeric") from exc
    if not math.isfinite(result):
        raise SchemaError(f"{context}: {field_name} must be finite")
    return result


def _words(raw: Any, context: str) -> tuple[Word, ...]:
    if raw is None:
        return ()
    if not isinstance(raw, list):
        raise SchemaError(f"{context}: words must be a list")
    result: list[Word] = []
    for number, item in enumerate(raw):
        if not isinstance(item, Mapping):
            raise SchemaError(f"{context}.words[{number}]: expected object")
        result.append(
            Word(
                text=str(_require(item, "t", f"{context}.words[{number}")),
                start=_number(_require(item, "s", f"{context}.words[{number}"), "s", context),
                end=_number(_require(item, "e", f"{context}.words[{number}"), "e", context),
                confidence=(
                    _number(item["c"], "c", context) if item.get("c") is not None else None
                ),
            )
        )
    return tuple(result)


def parse_transcript_line(raw: Mapping[str, Any], position: int, context: str = "line") -> TranscriptLine:
    index = int(_require(raw, "index", context))
    if index != position:
        raise SchemaError(f"{context}: explicit index {index} does not match line ordering {position}")
    start = _number(_require(raw, "start", context), "start", context)
    end = _number(_require(raw, "end", context), "end", context)
    if end < start:
        raise SchemaError(f"{context}: end precedes start")
    return TranscriptLine(
        index=index,
        start=start,
        end=end,
        text=str(_require(raw, "text", context)),
        words=_words(raw.get("words"), context),
    )


def _transcript_from_segments(
    raw_segments: Iterable[Any],
    slug: str,
    duration: float | None,
    source: str,
    metadata: Mapping[str, Any] | None = None,
) -> Transcript:
    lines: list[TranscriptLine] = []
    for position, raw in enumerate(raw_segments):
        if not isinstance(raw, Mapping):
            raise SchemaError(f"{source}: segment {position} is not an object")
        lines.append(parse_transcript_line(raw, position, f"{source}: segment {position}"))
    if not lines and (duration is None or duration < 0):
        raise SchemaError(f"{source}: empty transcript has no usable duration")
    actual_duration = float(duration if duration is not None else (lines[-1].end if lines else 0.0))
    if lines and actual_duration + 0.1 < lines[-1].end:
        actual_duration = lines[-1].end
    return Transcript(slug=slug, lines=tuple(lines), duration=actual_duration, source=source, metadata=metadata or {})


def read_transcript(path: str | Path, slug: str | None = None) -> Transcript:
    """Read either the JSON transcript or its one-object-per-line JSONL form."""
    path = Path(path)
    if not path.exists():
        raise FileNotFoundError(path)
    text = path.read_text(encoding="utf-8")
    stripped = text.lstrip()
    if stripped.startswith("{") or stripped.startswith("["):
        try:
            payload = json.loads(text)
        except json.JSONDecodeError:
            payload = None
        if payload is not None:
            if isinstance(payload, list):
                return _transcript_from_segments(payload, slug or path.stem, None, str(path))
            if isinstance(payload, Mapping):
                segments = payload.get("segments")
                if segments is not None:
                    return _transcript_from_segments(
                        segments,
                        str(payload.get("slug") or slug or path.stem),
                        payload.get("audioDurationSec"),
                        str(path),
                        payload,
                    )
                # Annotation exports have an excerpt called transcript.
                if "transcript" in payload and "episode" in payload:
                    excerpt = payload["transcript"]
                    normalized = [dict(item, index=i) for i, item in enumerate(excerpt)]
                    return _transcript_from_segments(
                        normalized,
                        str(slug or payload.get("episode", {}).get("guid") or path.stem),
                        payload.get("episode", {}).get("duration"),
                        str(path),
                        payload,
                    )
    # JSONL is deliberately parsed line-by-line so a partially written corpus
    # file fails with a useful line number.
    rows: list[dict[str, Any]] = []
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip():
            continue
        try:
            value = json.loads(line)
        except json.JSONDecodeError as exc:
            raise SchemaError(f"{path}: invalid JSON on line {number}") from exc
        if not isinstance(value, Mapping):
            raise SchemaError(f"{path}: JSONL line {number} is not an object")
        rows.append(dict(value))
    return _transcript_from_segments(rows, slug or path.stem.removesuffix(".segments"), None, str(path))


def _block(raw: Mapping[str, Any], context: str, *, seconds_required: bool = True) -> AdBlock:
    if seconds_required:
        start = _number(_require(raw, "startSec", context), "startSec", context)
        end = _number(_require(raw, "endSec", context), "endSec", context)
    else:
        start = _number(_require(raw, "start", context), "start", context)
        end = _number(_require(raw, "end", context), "end", context)
    if end < start:
        raise SchemaError(f"{context}: end precedes start")
    advertisers = raw.get("advertisers", raw.get("advertiser", []))
    if isinstance(advertisers, str):
        advertisers = [advertisers] if advertisers else []
    if advertisers is None:
        advertisers = []
    if not isinstance(advertisers, list):
        raise SchemaError(f"{context}: advertisers must be a list or string")
    return AdBlock(
        start=start,
        end=end,
        start_line=(int(raw["startLine"]) if raw.get("startLine") is not None else None),
        end_line=(int(raw["endLine"]) if raw.get("endLine") is not None else None),
        category=str(raw.get("category", "")),
        advertisers=tuple(str(value) for value in advertisers),
        confidence=(float(raw["confidence"]) if raw.get("confidence") is not None else None),
        verified=(bool(raw["verified"]) if raw.get("verified") is not None else None),
        rationale=str(raw.get("rationale", "")),
    )


def read_gold_ads(path: str | Path) -> dict[str, GoldEpisode]:
    payload = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(payload, Mapping) or not isinstance(payload.get("episodes"), list):
        raise SchemaError(f"{path}: expected an ads.json object with episodes")
    result: dict[str, GoldEpisode] = {}
    for episode_number, raw_episode in enumerate(payload["episodes"]):
        context = f"{path}: episodes[{episode_number}]"
        if not isinstance(raw_episode, Mapping):
            raise SchemaError(f"{context}: expected object")
        slug = str(_require(raw_episode, "slug", context))
        blocks_raw = _require(raw_episode, "ads", context)
        if not isinstance(blocks_raw, list):
            raise SchemaError(f"{context}: ads must be a list")
        blocks = tuple(_block(block, f"{context}.ads[{i}]") for i, block in enumerate(blocks_raw))
        result[slug] = GoldEpisode(
            slug=slug,
            duration=_number(_require(raw_episode, "audioDurationSec", context), "audioDurationSec", context),
            blocks=blocks,
        )
    return result


def verify_gold_line_indices(
    gold: Mapping[str, GoldEpisode],
    transcripts: Mapping[str, Transcript],
    tolerance: float = 0.05,
) -> None:
    for slug, episode in gold.items():
        if slug not in transcripts:
            raise SchemaError(f"gold episode {slug!r} has no transcript")
        lines = transcripts[slug].lines
        for block_number, block in enumerate(episode.blocks):
            if block.start_line is None or block.end_line is None:
                raise SchemaError(f"{slug} block {block_number}: line indices are required")
            if not (0 <= block.start_line <= block.end_line < len(lines)):
                raise SchemaError(f"{slug} block {block_number}: line range is outside transcript")
            start_error = abs(block.start - lines[block.start_line].start)
            end_error = abs(block.end - lines[block.end_line].end)
            if start_error > tolerance or end_error > tolerance:
                raise SchemaError(
                    f"{slug} block {block_number}: timestamp/line mismatch "
                    f"(start {start_error:.3f}s, end {end_error:.3f}s; tolerance {tolerance:.3f}s)"
                )


def read_top100_manifest(path: str | Path) -> dict[str, Any]:
    payload = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(payload, Mapping) or not isinstance(payload.get("episodes"), list):
        raise SchemaError(f"{path}: expected top100 manifest with episodes")
    return dict(payload)


def read_lexical_output(path: str | Path) -> dict[str, list[AdBlock]]:
    payload = json.loads(Path(path).read_text(encoding="utf-8"))
    result: dict[str, list[AdBlock]] = {}
    if isinstance(payload, Mapping) and isinstance(payload.get("ads"), list) and payload.get("slug"):
        payload = {payload["slug"]: payload}
    if not isinstance(payload, Mapping):
        raise SchemaError(f"{path}: lexical output must be an object")
    for slug, episode in payload.items():
        if not isinstance(episode, Mapping):
            continue
        ads = episode.get("ads", episode.get("blocks", []))
        if not isinstance(ads, list):
            raise SchemaError(f"{path}: {slug}: ads must be a list")
        result[str(slug)] = [_block(value, f"{path}:{slug}[{i}]") for i, value in enumerate(ads)]
    return result


def _annotation_export(payload: Mapping[str, Any], context: str) -> AnnotationExport:
    episode_raw = _require(payload, "episode", context)
    if not isinstance(episode_raw, Mapping):
        raise SchemaError(f"{context}: episode must be an object")
    episode = AnnotationExportEpisode(
        show=str(episode_raw.get("show", "")),
        feed_url=str(episode_raw.get("feedURL", episode_raw.get("feedUrl", ""))),
        guid=str(episode_raw.get("guid", "")),
        title=str(episode_raw.get("title", "")),
        duration=_number(episode_raw.get("duration", 0), "duration", context),
    )
    def parse_seconds(key: str) -> tuple[AdBlock, ...]:
        values = payload.get(key, [])
        if not isinstance(values, list):
            raise SchemaError(f"{context}: {key} must be a list")
        return tuple(_block(value, f"{context}.{key}[{i}]", seconds_required=False) for i, value in enumerate(values))

    transcript_raw = payload.get("transcript", [])
    if not isinstance(transcript_raw, list):
        raise SchemaError(f"{context}: transcript must be a list")
    transcript = []
    for i, value in enumerate(transcript_raw):
        if not isinstance(value, Mapping):
            raise SchemaError(f"{context}.transcript[{i}]: expected object")
        normalized = dict(value)
        normalized["index"] = i
        transcript.append(parse_transcript_line(normalized, i, f"{context}.transcript[{i}]"))
    return AnnotationExport(
        episode=episode,
        predictions=parse_seconds("predictions"),
        annotations=parse_seconds("annotations"),
        transcript=tuple(transcript),
        raw=payload,
    )


def read_annotation_exports(path: str | Path) -> list[AnnotationExport]:
    exports: list[AnnotationExport] = []
    for line_number, line in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        try:
            payload = json.loads(line)
        except json.JSONDecodeError as exc:
            raise SchemaError(f"{path}: invalid JSON on line {line_number}") from exc
        if not isinstance(payload, Mapping):
            raise SchemaError(f"{path}: line {line_number} is not an object")
        exports.append(_annotation_export(payload, f"{path}:{line_number}"))
    return exports


def write_json(path: str | Path, payload: Any) -> None:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".part")
    temporary.write_text(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    temporary.replace(path)
