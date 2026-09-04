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

from .v3_corpus_common import (
    DEFAULT_IGNORE_SECONDS, SPONSOR_MERGE_GAP_SECONDS, SponsorInterval,
    TimelineInterval, TranscriptSegment, V3Error,
)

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
