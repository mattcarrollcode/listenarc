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
    DEFAULT_COVERAGE_TOLERANCE_SECONDS, DEFAULT_MIN_ACCEPTED,
    SPONSOR_SIMILARITY_THRESHOLD, V3_VERSION, YOUTUBE_ID_RE,
    CollisionCheck, PreflightResult, ReferenceRead, SponsorInterval,
    TimelineInterval, TranscriptSegment, V3Error, VideoCandidate, _read_json,
    resolve_path, validate_candidates,
)
from .v3_corpus_normalization import (
    _number, interval_text, names_collide, normalize_sponsor_ranges,
    normalize_transcript_segments, normalized_name, parse_transcript_payload,
    sponsor_similarity, transcript_coverage,
    validate_timeline,
)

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
