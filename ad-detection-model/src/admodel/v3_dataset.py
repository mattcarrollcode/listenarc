"""Dataset preparation helpers for the v3 line-probability model.

The v3 model is deliberately a small, conventional token tagger.  This module
keeps all of the data-specific work outside the model: SponsorBlock intervals
are converted into ``AD``/``CONTENT``/``IGNORE`` timelines, transcript tokens
retain approximate time spans, and fixed-shape windows carry a loss mask.  A
line which touches an uncertainty buffer is ignored for training; it is never
silently made into a negative example.

The functions accept mappings as well as the repository's schema dataclasses so
that the cached YouTube preparation output can be consumed without introducing
another persistence format.  No network access is performed here.
"""

from __future__ import annotations

import hashlib
import json
import math
import random
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from .schema import Transcript, TranscriptLine, read_transcript
from .windowing import TokenWindow, build_windows, lines_from_any


class V3DatasetError(ValueError):
    """Raised when a v3 dataset row or interval violates its contract."""


AD = "AD"
CONTENT = "CONTENT"
IGNORE = "IGNORE"
_LABELS = {AD, CONTENT, IGNORE}


def _number(value: Any, field_name: str) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError) as exc:
        raise V3DatasetError(f"{field_name} must be numeric") from exc
    if not math.isfinite(result):
        raise V3DatasetError(f"{field_name} must be finite")
    return result


def _interval_values(value: Any, context: str = "interval") -> tuple[float, float]:
    if isinstance(value, Mapping):
        start_value = value.get("start", value.get("startSec"))
        end_value = value.get("end", value.get("endSec"))
    else:
        try:
            start_value, end_value = value[0], value[1]
        except (IndexError, KeyError, TypeError) as exc:
            raise V3DatasetError(f"{context} must contain start and end") from exc
    start = _number(start_value, f"{context}.start")
    end = _number(end_value, f"{context}.end")
    if start < 0:
        raise V3DatasetError(f"{context}.start must be non-negative")
    if end <= start:
        raise V3DatasetError(f"{context}.end must be greater than start")
    return start, end


@dataclass(frozen=True)
class TimelineInterval:
    start: float
    end: float
    label: str

    def __post_init__(self) -> None:
        if not math.isfinite(self.start) or not math.isfinite(self.end):
            raise V3DatasetError("timeline interval contains a non-finite value")
        if self.start < 0 or self.end <= self.start:
            raise V3DatasetError("timeline interval has invalid bounds")
        if self.label not in _LABELS:
            raise V3DatasetError(f"unknown timeline label {self.label!r}")

    @property
    def duration(self) -> float:
        return self.end - self.start

    def as_dict(self) -> dict[str, Any]:
        return {"start": self.start, "end": self.end, "label": self.label}


@dataclass
class V3Window:
    """One fixed-shape training/inference window.

    ``labels`` uses the Hugging Face convention: ``-100`` means that a token
    is excluded from loss (special/padding tokens and boundary uncertainty).
    ``loss_weights`` is per token and combines source reliability with the
    positive block-duration emphasis.
    """

    id: str
    slug: str
    source: str
    partition: str
    input_ids: list[int]
    attention_mask: list[int]
    labels: list[int]
    loss_weights: list[float]
    token_line_indices: list[int]
    line_indices: list[int]
    window_index: int
    target_start_sec: float
    target_end_sec: float
    hard_negative: bool = False
    metadata: dict[str, Any] = field(default_factory=dict)

    def __post_init__(self) -> None:
        widths = {
            len(self.input_ids), len(self.attention_mask), len(self.labels),
            len(self.loss_weights), len(self.token_line_indices),
        }
        if len(widths) != 1:
            raise V3DatasetError(f"{self.id}: fixed-shape fields have different lengths")
        if not self.input_ids:
            raise V3DatasetError(f"{self.id}: empty window")
        if self.target_end_sec < self.target_start_sec:
            raise V3DatasetError(f"{self.id}: target end precedes target start")
        if any(not math.isfinite(float(value)) or float(value) < 0 for value in self.loss_weights):
            raise V3DatasetError(f"{self.id}: loss weights must be finite and non-negative")

    @property
    def positive_tokens(self) -> int:
        return sum(1 for value in self.labels if value == 1)

    @property
    def valid_tokens(self) -> int:
        return sum(1 for value in self.labels if value in (0, 1))

    def as_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "slug": self.slug,
            "youtube_id": self.metadata.get("youtube_id", self.slug),
            "channel": self.metadata.get("channel", ""),
            "source": self.source,
            "partition": self.partition,
            "input_ids": list(self.input_ids),
            "attention_mask": list(self.attention_mask),
            "labels": list(self.labels),
            "loss_weights": list(self.loss_weights),
            "token_line_indices": list(self.token_line_indices),
            "line_indices": list(self.line_indices),
            "window_index": self.window_index,
            "target_start_seconds": self.target_start_sec,
            "target_end_seconds": self.target_end_sec,
            "hard_negative": self.hard_negative,
            "metadata": dict(self.metadata),
        }


def normalize_sponsor_ranges(
    ranges: Iterable[Mapping[str, Any] | Sequence[float]],
    *,
    duration: float | None = None,
    merge_gap_seconds: float = 1.0,
) -> list[dict[str, float]]:
    """Validate, clamp, sort, and merge SponsorBlock sponsor intervals.

    Invalid intervals are errors rather than silently discarded.  An interval
    that ends just beyond a transcript's measured duration is clamped; an
    interval extending by more than one second is rejected as likely bad
    metadata.  Overlaps and gaps up to ``merge_gap_seconds`` are one ad pod.
    """

    merge_gap = _number(merge_gap_seconds, "merge_gap_seconds")
    if merge_gap < 0:
        raise V3DatasetError("merge_gap_seconds must be non-negative")
    checked_duration: float | None = None
    if duration is not None:
        checked_duration = _number(duration, "duration")
        if checked_duration <= 0:
            raise V3DatasetError("duration must be positive")
    cleaned: list[tuple[float, float]] = []
    for index, raw in enumerate(ranges):
        start, end = _interval_values(raw, f"sponsor_ranges[{index}]")
        if checked_duration is not None:
            if start >= checked_duration:
                raise V3DatasetError(
                    f"sponsor_ranges[{index}] starts after transcript duration"
                )
            if end > checked_duration:
                # A tiny rounding drift is common in caption/API responses;
                # large excursions should be visible to the acquisition report.
                if end - checked_duration > max(1.0, checked_duration * 0.01):
                    raise V3DatasetError(
                        f"sponsor_ranges[{index}] extends substantially past duration"
                    )
                end = checked_duration
        if end > start:
            cleaned.append((start, end))
    cleaned.sort(key=lambda value: (value[0], value[1]))
    merged: list[list[float]] = []
    for start, end in cleaned:
        if merged and start <= merged[-1][1] + merge_gap:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return [{"start": start, "end": end} for start, end in merged]


def _merge_timeline(intervals: Iterable[TimelineInterval]) -> list[TimelineInterval]:
    result: list[TimelineInterval] = []
    for interval in intervals:
        if result and result[-1].label == interval.label and abs(result[-1].end - interval.start) <= 1e-7:
            result[-1] = TimelineInterval(result[-1].start, interval.end, interval.label)
        else:
            result.append(interval)
    return result


def build_timeline(
    duration: float,
    sponsor_ranges: Iterable[Mapping[str, Any] | Sequence[float]],
    *,
    boundary_ignore_seconds: float = 10.0,
) -> list[TimelineInterval]:
    """Build a non-overlapping ``CONTENT/IGNORE/AD`` timeline.

    ``AD`` has priority over ``IGNORE`` at overlapping boundaries.  Thus an
    ignore buffer can never erase a SponsorBlock interval, which is the key
    safety invariant for target labeling.
    """

    total = _number(duration, "duration")
    if total <= 0:
        raise V3DatasetError("duration must be positive")
    ignore_seconds = _number(boundary_ignore_seconds, "boundary_ignore_seconds")
    if ignore_seconds < 0:
        raise V3DatasetError("boundary_ignore_seconds must be non-negative")
    sponsors = normalize_sponsor_ranges(sponsor_ranges, duration=total)
    ads = [(float(row["start"]), float(row["end"])) for row in sponsors]
    cuts = {0.0, total}
    ignored: list[tuple[float, float]] = []
    for start, end in ads:
        cuts.update({start, end})
        left = max(0.0, start - ignore_seconds)
        right = min(total, end + ignore_seconds)
        ignored.append((left, start))
        ignored.append((end, right))
        cuts.update({left, right})
    ordered = sorted(cuts)
    timeline: list[TimelineInterval] = []
    for start, end in zip(ordered, ordered[1:]):
        if end - start <= 1e-9:
            continue
        midpoint = (start + end) / 2.0
        if any(ad_start <= midpoint < ad_end for ad_start, ad_end in ads):
            label = AD
        elif any(ignore_start <= midpoint < ignore_end for ignore_start, ignore_end in ignored):
            label = IGNORE
        else:
            label = CONTENT
        timeline.append(TimelineInterval(start, end, label))
    merged = _merge_timeline(timeline)
    if not merged or abs(merged[0].start) > 1e-7 or abs(merged[-1].end - total) > 1e-7:
        raise V3DatasetError("timeline does not cover the full episode")
    for previous, current in zip(merged, merged[1:]):
        if abs(previous.end - current.start) > 1e-7:
            raise V3DatasetError("timeline contains a gap")
    return merged


def timeline_from_mapping(value: Iterable[Mapping[str, Any]]) -> list[TimelineInterval]:
    """Read a precomputed timeline and validate coverage/order locally."""

    result: list[TimelineInterval] = []
    for index, row in enumerate(value):
        if not isinstance(row, Mapping):
            raise V3DatasetError(f"timeline[{index}] must be an object")
        label = str(row.get("label", "")).upper()
        result.append(
            TimelineInterval(
                _number(row.get("start"), f"timeline[{index}].start"),
                _number(row.get("end"), f"timeline[{index}].end"),
                label,
            )
        )
    if not result:
        raise V3DatasetError("timeline is empty")
    if abs(result[0].start) > 1e-7:
        raise V3DatasetError("timeline must start at zero")
    for previous, current in zip(result, result[1:]):
        if abs(previous.end - current.start) > 1e-7:
            raise V3DatasetError("timeline intervals must be contiguous")
    return _merge_timeline(result)


def overlap_seconds(start: float, end: float, other_start: float, other_end: float) -> float:
    return max(0.0, min(float(end), float(other_end)) - max(float(start), float(other_start)))


def label_span(
    start: float,
    end: float,
    timeline: Sequence[TimelineInterval],
    *,
    ad_overlap_threshold: float = 0.80,
) -> int:
    """Return token/line label ``1``, ``0``, or ``-100`` for uncertainty."""

    span_start = _number(start, "span.start")
    span_end = _number(end, "span.end")
    if span_end <= span_start:
        return -100
    threshold = _number(ad_overlap_threshold, "ad_overlap_threshold")
    if not 0.0 < threshold <= 1.0:
        raise V3DatasetError("ad_overlap_threshold must be in (0, 1]")
    total = span_end - span_start
    ad_overlap = ignore_overlap = content_overlap = 0.0
    for interval in timeline:
        amount = overlap_seconds(span_start, span_end, interval.start, interval.end)
        if interval.label == AD:
            ad_overlap += amount
        elif interval.label == IGNORE:
            ignore_overlap += amount
        elif interval.label == CONTENT:
            content_overlap += amount
    # Any boundary uncertainty is masked, including a line that crosses from
    # content into an ad.  It is safer than teaching the tagger a fabricated
    # boundary based on coarse caption timing.
    if ignore_overlap > 1e-7:
        return -100
    if ad_overlap / total >= threshold:
        return 1
    if ad_overlap <= 1e-7 and content_overlap / total >= 1.0 - 1e-7:
        return 0
    return -100


def line_labels(
    lines: Sequence[TranscriptLine],
    timeline: Sequence[TimelineInterval],
    *,
    ad_overlap_threshold: float = 0.80,
) -> dict[int, int]:
    return {
        line.index: label_span(
            line.start, line.end, timeline, ad_overlap_threshold=ad_overlap_threshold
        )
        for line in lines
    }


def interpolate_token_times(start: float, end: float, count: int) -> list[tuple[float, float]]:
    """Interpolate segment-level caption time across ``count`` tokens."""

    span_start = _number(start, "start")
    span_end = _number(end, "end")
    if span_end < span_start:
        raise V3DatasetError("end precedes start")
    if count < 0:
        raise V3DatasetError("count must be non-negative")
    if count == 0:
        return []
    width = (span_end - span_start) / float(count)
    return [
        (span_start + index * width, span_start + (index + 1) * width)
        for index in range(count)
    ]


def _segment_bounds(value: Mapping[str, Any]) -> tuple[float, float]:
    start = _number(value.get("start", value.get("startSec")), "segment.start")
    if value.get("end", value.get("endSec")) is not None:
        end = _number(value.get("end", value.get("endSec")), "segment.end")
    else:
        end = start + _number(value.get("duration"), "segment.duration")
    if end < start:
        raise V3DatasetError("segment end precedes start")
    return start, end


def tokenize_transcript_segments(
    segments: Iterable[Mapping[str, Any] | TranscriptLine],
    tokenizer: Any,
) -> list[dict[str, Any]]:
    """Tokenize timestamped transcript segments with approximate token spans."""

    rows: list[dict[str, Any]] = []
    token_index = 0
    for line_index, raw in enumerate(segments):
        if isinstance(raw, TranscriptLine):
            start, end, text, source_index = raw.start, raw.end, raw.text, raw.index
        else:
            start, end = _segment_bounds(raw)
            text = str(raw.get("text", raw.get("model_text", "")))
            source_index = int(raw.get("index", line_index))
        encoded = tokenizer.encode("\n" + text, add_special_tokens=False, truncation=False)
        ids = [int(value) for value in encoded]
        spans = interpolate_token_times(start, end, len(ids))
        try:
            pieces = tokenizer.convert_ids_to_tokens(ids)
        except (AttributeError, TypeError):
            pieces = [str(value) for value in ids]
        for piece_id, (piece, (piece_start, piece_end)) in enumerate(zip(pieces, spans)):
            rows.append({
                "index": token_index,
                "line_index": source_index,
                "token_id": ids[piece_id],
                "token": str(piece),
                "start": piece_start,
                "end": piece_end,
            })
            token_index += 1
    return rows


def deterministic_row_id(
    slug: str,
    window_index: int,
    line_indices: Sequence[int],
    *,
    version: str = "v3",
) -> str:
    payload = json.dumps(
        {
            "version": version,
            "slug": str(slug),
            "window": int(window_index),
            "lines": [int(value) for value in line_indices],
        },
        sort_keys=True,
        separators=(",", ":"),
    )
    digest = hashlib.sha256(payload.encode("utf-8")).hexdigest()[:16]
    return f"{slug}:{window_index}:{digest}"


def duration_weight(
    block_duration_seconds: float | None,
    *,
    short_block_max_seconds: float = 60.0,
    short_block_weight: float = 2.0,
    long_block_weight: float = 1.0,
) -> float:
    """Weight positives from short blocks more heavily without discarding long reads."""

    if block_duration_seconds is None or block_duration_seconds <= 0:
        return 1.0
    short_max = _number(short_block_max_seconds, "short_block_max_seconds")
    short_weight = _number(short_block_weight, "short_block_weight")
    long_weight = _number(long_block_weight, "long_block_weight")
    if short_max <= 0 or short_weight <= 0 or long_weight <= 0:
        raise V3DatasetError("duration weights must be positive")
    return short_weight if block_duration_seconds < short_max else long_weight


def source_weight(source: str, weights: Mapping[str, Any] | None = None) -> float:
    defaults = {"podcast": 1.0, "youtube": 0.85, "sponsorblock": 0.85, "hard_negative": 1.25}
    selected = dict(defaults)
    if weights:
        selected.update({str(key).casefold(): float(value) for key, value in weights.items()})
    value = float(selected.get(str(source).casefold(), 1.0))
    if not math.isfinite(value) or value <= 0:
        raise V3DatasetError(f"source weight for {source!r} must be positive and finite")
    return value


def _episode_lines(episode: Mapping[str, Any]) -> tuple[list[TranscriptLine], float]:
    transcript = episode.get("transcript")
    slug = str(episode.get("slug", episode.get("youtube_id", "episode")))
    if isinstance(transcript, Transcript):
        lines = list(transcript.lines)
        duration = transcript.duration
    elif isinstance(transcript, (str, Path)):
        loaded = read_transcript(transcript, slug)
        lines = list(loaded.lines)
        duration = loaded.duration
    elif isinstance(transcript, Sequence):
        lines = lines_from_any(transcript)
        duration = max((line.end for line in lines), default=0.0)
    else:
        raise V3DatasetError(f"{slug}: transcript is missing or unsupported")
    configured_duration = episode.get("duration", episode.get("durationSec"))
    if configured_duration is not None:
        duration = max(duration, _number(configured_duration, f"{slug}.duration"))
    if duration <= 0:
        raise V3DatasetError(f"{slug}: transcript has no positive duration")
    return lines, duration


def _episode_timeline(
    episode: Mapping[str, Any],
    duration: float,
    *,
    boundary_ignore_seconds: float,
) -> list[TimelineInterval]:
    if episode.get("timeline") is not None:
        timeline = timeline_from_mapping(episode["timeline"])
        if abs(timeline[-1].end - duration) > 1e-6:
            raise V3DatasetError(
                f"precomputed timeline ends at {timeline[-1].end}, expected episode duration {duration}"
            )
        return timeline
    ranges = episode.get("sponsor_ranges")
    if ranges is None:
        ranges = episode.get("blocks", episode.get("ads", []))
    normalized_ranges = []
    for value in ranges or []:
        if isinstance(value, Mapping):
            normalized_ranges.append({
                "start": value.get("start", value.get("startSec")),
                "end": value.get("end", value.get("endSec")),
            })
        else:
            normalized_ranges.append(value)
    return build_timeline(
        duration, normalized_ranges, boundary_ignore_seconds=boundary_ignore_seconds
    )


def _block_duration_at(
    midpoint: float,
    episode: Mapping[str, Any],
    timeline: Sequence[TimelineInterval],
) -> float | None:
    ranges = episode.get("sponsor_ranges")
    if ranges is None:
        ranges = episode.get("blocks", episode.get("ads", []))
    for value in ranges or []:
        start, end = _interval_values(value, "block")
        if start <= midpoint <= end:
            return end - start
    # A precomputed timeline may be all that is available.  Returning the
    # local AD run duration is a conservative approximation for weighting.
    for index, interval in enumerate(timeline):
        if interval.label == AD and interval.start <= midpoint <= interval.end:
            start, end = interval.start, interval.end
            if index > 0 and timeline[index - 1].label == AD:
                start = timeline[index - 1].start
            if index + 1 < len(timeline) and timeline[index + 1].label == AD:
                end = timeline[index + 1].end
            return end - start
    return None


def build_v3_examples(
    episodes: Iterable[Mapping[str, Any]],
    tokenizer: Any,
    *,
    max_tokens: int = 512,
    stride: int = 256,
    boundary_ignore_seconds: float = 10.0,
    ad_overlap_threshold: float = 0.80,
    source_weights: Mapping[str, Any] | None = None,
    short_block_max_seconds: float = 60.0,
    short_block_weight: float = 2.0,
    long_block_weight: float = 1.0,
) -> list[V3Window]:
    """Create deterministic, fixed-shape token-tagger examples.

    Episodes are sorted by stable slug before window construction.  The model
    sees all context tokens, but only tokens whose *own line* is confidently
    AD or CONTENT contribute to the loss.  This prevents context surrounding a
    SponsorBlock boundary from becoming a false negative/positive.
    """

    rows = sorted(
        [dict(value) for value in episodes],
        key=lambda value: str(value.get("slug", value.get("youtube_id", ""))),
    )
    result: list[V3Window] = []
    for episode in rows:
        slug = str(episode.get("slug", episode.get("youtube_id", "")))
        if not slug:
            raise V3DatasetError("episode is missing slug/youtube_id")
        lines, duration = _episode_lines(episode)
        timeline = _episode_timeline(
            episode, duration, boundary_ignore_seconds=boundary_ignore_seconds
        )
        labels = line_labels(lines, timeline, ad_overlap_threshold=ad_overlap_threshold)
        windows = build_windows(lines, tokenizer, max_tokens=max_tokens, stride=stride)
        source = str(episode.get("source", episode.get("transcript_source", "podcast"))).casefold()
        partition = str(episode.get("partition", episode.get("split", "train")))
        hard_negative = bool(
            episode.get(
                "hard_negative",
                episode.get("hardNegative", partition.casefold() == "hard_negative"),
            )
        )
        base_source_weight = source_weight(source, source_weights)
        metadata = {
            "youtube_id": episode.get("youtube_id", slug),
            "channel": episode.get("channel", episode.get("show", "")),
            "label_source": episode.get("label_source", episode.get("labelSource", source)),
            "boundary_ignore_seconds": boundary_ignore_seconds,
            "ad_overlap_threshold": ad_overlap_threshold,
        }
        for window in windows:
            line_by_index = {line.index: line for line in lines}
            token_labels: list[int] = []
            token_weights: list[float] = []
            for line_index, attention in zip(window.token_line_indices, window.attention_mask):
                if not attention or line_index < 0 or line_index not in labels:
                    token_labels.append(-100)
                    token_weights.append(0.0)
                    continue
                label = labels[line_index]
                token_labels.append(label)
                line = line_by_index[line_index]
                duration_weight_value = 1.0
                if label == 1:
                    duration_weight_value = duration_weight(
                        _block_duration_at(line.midpoint, episode, timeline),
                        short_block_max_seconds=short_block_max_seconds,
                        short_block_weight=short_block_weight,
                        long_block_weight=long_block_weight,
                    )
                token_weights.append(base_source_weight * duration_weight_value if label in (0, 1) else 0.0)
            start_line = line_by_index[window.line_indices[0]] if window.line_indices else lines[0]
            end_line = line_by_index[window.line_indices[-1]] if window.line_indices else lines[-1]
            result.append(
                V3Window(
                    id=deterministic_row_id(slug, window.index, window.line_indices),
                    slug=slug,
                    source=source,
                    partition=partition,
                    input_ids=list(window.input_ids),
                    attention_mask=list(window.attention_mask),
                    labels=token_labels,
                    loss_weights=token_weights,
                    token_line_indices=list(window.token_line_indices),
                    line_indices=list(window.line_indices),
                    window_index=window.index,
                    target_start_sec=start_line.start,
                    target_end_sec=end_line.end,
                    hard_negative=hard_negative,
                    metadata=dict(metadata),
                )
            )
    return result


def _stable_sort_key(example: V3Window | Mapping[str, Any]) -> str:
    if isinstance(example, V3Window):
        return example.id
    return str(example.get("id", ""))


def _example_label(example: V3Window | Mapping[str, Any]) -> int:
    labels = example.labels if isinstance(example, V3Window) else example.get("labels", [])
    return 1 if any(int(value) == 1 for value in labels) else 0


def deterministic_source_balance(
    examples: Sequence[V3Window],
    *,
    target_positive_fraction: float = 0.50,
    source_mix: Mapping[str, float] | None = None,
    seed: int = 42,
    max_examples: int | None = None,
) -> list[V3Window]:
    """Balance positives/negatives and sources deterministically.

    All positive windows are retained unless ``max_examples`` requires a
    bounded sample.  Negative windows are selected in a seeded, source-aware
    round robin; selection is independent of input order.
    """

    fraction = _number(target_positive_fraction, "target_positive_fraction")
    if not 0.0 < fraction < 1.0:
        raise V3DatasetError("target_positive_fraction must be in (0, 1)")
    if max_examples is not None and max_examples < 1:
        raise V3DatasetError("max_examples must be positive")
    ordered = sorted(examples, key=_stable_sort_key)
    rng = random.Random(seed)
    positives = [example for example in ordered if _example_label(example) == 1]
    negatives = [example for example in ordered if _example_label(example) == 0]
    if max_examples is not None:
        positive_budget = min(len(positives), max(1, int(round(max_examples * fraction))))
        positives = sorted(positives, key=lambda _: rng.random())[:positive_budget]
        positive_target = len(positives)
    else:
        positive_target = len(positives)
    negative_budget = int(round(positive_target * (1.0 - fraction) / fraction))
    if max_examples is not None:
        negative_budget = min(negative_budget, max_examples - len(positives))
    negative_budget = max(0, min(negative_budget, len(negatives)))
    if negative_budget == 0:
        selected_negatives: list[V3Window] = []
    else:
        buckets: dict[str, list[V3Window]] = {}
        for example in negatives:
            buckets.setdefault(example.source.casefold(), []).append(example)
        for bucket in buckets.values():
            bucket.sort(key=_stable_sort_key)
            rng.shuffle(bucket)
        source_names = sorted(buckets)
        if source_mix:
            source_names = sorted(
                source_names,
                key=lambda name: (-float(source_mix.get(name, source_mix.get("default", 1.0))), name),
            )
        selected_negatives = []
        cursors = {name: 0 for name in source_names}
        while len(selected_negatives) < negative_budget and source_names:
            made_progress = False
            for name in source_names:
                cursor = cursors[name]
                if cursor >= len(buckets[name]):
                    continue
                selected_negatives.append(buckets[name][cursor])
                cursors[name] += 1
                made_progress = True
                if len(selected_negatives) >= negative_budget:
                    break
            if not made_progress:
                break
    selected = sorted(positives + selected_negatives, key=_stable_sort_key)
    return selected


# Short alias used by command-line callers and notebooks.
balance_examples = deterministic_source_balance


def validate_partition_integrity(rows: Iterable[V3Window | Mapping[str, Any]]) -> dict[str, Any]:
    """Check deterministic row IDs and video/partition leakage invariants."""

    seen_ids: set[str] = set()
    video_partitions: dict[str, set[str]] = {}
    counts: dict[str, int] = {}
    for row in rows:
        if isinstance(row, V3Window):
            row_id, slug, partition = row.id, row.slug, row.partition
            channel = str(row.metadata.get("channel", ""))
        else:
            row_id = str(row.get("id", ""))
            slug = str(row.get("youtube_id", row.get("slug", "")))
            partition = str(row.get("partition", ""))
            channel = str(row.get("channel", ""))
        if not row_id:
            raise V3DatasetError("dataset row is missing id")
        if row_id in seen_ids:
            raise V3DatasetError(f"duplicate dataset row id {row_id}")
        seen_ids.add(row_id)
        if not slug or not partition:
            raise V3DatasetError(f"{row_id}: missing video/partition")
        video_partitions.setdefault(slug, set()).add(partition)
        counts[partition] = counts.get(partition, 0) + 1
        lowered_channel = channel.casefold()
        if partition == "train" and lowered_channel in {"waveform", "lex fridman"}:
            raise V3DatasetError(f"{row_id}: forbidden test/calibration channel in train")
        if lowered_channel == "coffeezilla" and partition != "hard_negative":
            raise V3DatasetError(f"{row_id}: Coffeezilla must remain hard_negative")
    collisions = {slug: sorted(parts) for slug, parts in video_partitions.items() if len(parts) > 1}
    if collisions:
        raise V3DatasetError(f"video appears in multiple partitions: {sorted(collisions)}")
    return {"rows": len(seen_ids), "partitions": counts, "videos": len(video_partitions)}


def dataset_stats(examples: Iterable[V3Window]) -> dict[str, Any]:
    rows = list(examples)
    valid = [label for row in rows for label in row.labels if label in (0, 1)]
    return {
        "windows": len(rows),
        "positiveWindows": sum(_example_label(row) for row in rows),
        "negativeWindows": sum(1 - _example_label(row) for row in rows),
        "validTokens": len(valid),
        "positiveTokens": sum(value == 1 for value in valid),
        "positiveTokenRate": sum(value == 1 for value in valid) / len(valid) if valid else 0.0,
        "sourceCounts": {
            source: sum(row.source == source for row in rows)
            for source in sorted({row.source for row in rows})
        },
        "partitionCounts": {
            partition: sum(row.partition == partition for row in rows)
            for partition in sorted({row.partition for row in rows})
        },
    }
