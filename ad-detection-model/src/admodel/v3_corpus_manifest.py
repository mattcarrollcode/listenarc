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

from .v3_corpus_acquisition import ImmutableRawCache
from .v3_corpus_common import (
    CollisionCheck, DEFAULT_IGNORE_SECONDS, DEFAULT_MIN_ACCEPTED, PreflightResult,
    ReferenceRead, SPONSOR_SIMILARITY_THRESHOLD, TimelineInterval, V3Error,
    V3_VERSION, VideoCandidate, _atomic_write,
    _read_json, _write_json, canonical_json_bytes, resolve_path, sha256_bytes,
    validate_candidates, utc_now,
)
from .v3_corpus_normalization import (
    _number, build_timeline, interval_text, normalize_sponsor_ranges,
    normalize_transcript_segments, normalized_name, parse_transcript_payload,
    sponsor_similarity, transcript_coverage, validate_timeline,
)
from .v3_corpus_validation import check_candidate_collisions, collision_checks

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
    """Validate accepted rows and their pinned cache/processed artifacts."""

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
        # Local import keeps acquisition dependent on preflight validation
        # during module initialization while allowing artifact validation to
        # inspect the cache when explicitly requested.
        from .v3_corpus_acquisition import ImmutableRawCache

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
