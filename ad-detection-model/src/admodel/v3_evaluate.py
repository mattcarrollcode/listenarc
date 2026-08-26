"""Frozen, decoder-independent v3 evaluation and gate reporting.

The engine is the owner of thresholding, merging, duration handling, and
fusion.  This module therefore consumes two artifacts:

* a line-probability artifact with one *calibrated* probability per line; and
* block outputs produced by an explicitly identified frozen engine decoder.

It never imports or calls the v1/v2 decoder.  A prediction artifact without a
decoder version and policy hash is rejected, even when it contains plausible
intervals.  Curves are evaluated only when the decoder has supplied a block
map for each threshold; probabilities are never silently thresholded here.

The JSON shape accepted by :func:`load_prediction_artifact` is intentionally
small and stable::

    {
      "schemaVersion": 3,
      "modelVersion": "v3",
      "splitSha256": "...",
      "decoder": {"version": "engine-v1", "policySha256": "..."},
      "episodes": {
        "episode-slug": {
          "lines": [
            {"index": 0, "probability": 0.02},
            {"index": 1, "probability": 0.97}
          ],
          "blocks": [{"startSec": 10, "endSec": 30}],
          "curves": {"0.50": [{"startSec": 10, "endSec": 30}]}
        }
      }
    }

``probability`` may also be named ``calibratedProbability`` or ``p``.  The
``blocks`` and ``curves`` fields are decoder output, not inputs for an
implicit decoder.
"""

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

from .v3_metrics import (
    MetricError,
    hard_negative_fpr,
    score_collection,
    score_line_probabilities,
    sub60_miss,
)


SCHEMA_VERSION = 3
DEFAULT_GATE = {
    "adRecallGain": 0.05,
    "contentLossMax": 0.0041,
    "earlyContentSecondsMax": 8.0,
    "earlyStartRateMax": 1.0 / 13.0,
    "eceMax": 0.05,
    "sub60MissRateMax": 0.15,
    "latencySecondsMax": 5.0,
    "bundleBytesMax": 60 * 1024 * 1024,
    "hardNegativeFprMax": 0.02,
}


class V3EvaluationError(ValueError):
    """Raised for an invalid v3 evaluation artifact or protocol violation."""


class OneShotViolation(V3EvaluationError):
    """Raised when a B0/final receipt has already consumed the test set."""


@dataclass(frozen=True)
class FrozenManifest:
    """A validated manifest whose content hash is part of the experiment."""

    path: Path
    payload: Mapping[str, Any]
    content_sha256: str
    partitions: Mapping[str, tuple[dict[str, Any], ...]]

    def rows(self, partition: str) -> tuple[dict[str, Any], ...]:
        key = _partition_key(partition)
        return self.partitions.get(key, ())

    def slugs(self, partition: str) -> tuple[str, ...]:
        return tuple(str(row["slug"]) for row in self.rows(partition))


@dataclass(frozen=True)
class PredictionEpisode:
    slug: str
    lines: tuple[dict[str, Any], ...]
    probabilities: tuple[float, ...]
    blocks: tuple[dict[str, Any], ...]
    curves: Mapping[str, tuple[dict[str, Any], ...]]
    blocks_supplied: bool = False


@dataclass(frozen=True)
class PredictionArtifact:
    """Validated external model/decoder output."""

    path: Path
    payload: Mapping[str, Any]
    model_version: str
    decoder_version: str
    decoder_policy_sha256: str
    split_sha256: str
    calibration_sha256: str | None
    episodes: Mapping[str, PredictionEpisode]

    def blocks_for(self, slug: str, threshold: float | None = None) -> list[dict[str, Any]]:
        if slug not in self.episodes:
            raise V3EvaluationError(f"prediction artifact is missing episode {slug}")
        episode = self.episodes[slug]
        if threshold is None:
            # An explicitly supplied empty list is a valid decoder result (for
            # example, a hard-negative episode).  Curves alone cannot be used
            # as an implicit operating point: the caller must name a curve.
            if not episode.blocks_supplied:
                raise V3EvaluationError(
                    f"{slug}: no base decoder blocks supplied for this operating point"
                )
            return [dict(value) for value in episode.blocks]
        key = threshold_key(threshold)
        if key in episode.curves:
            return [dict(value) for value in episode.curves[key]]
        # Permit equivalent JSON spellings (e.g. 0.5 versus 0.50) while
        # keeping the selection deterministic.
        for candidate, values in episode.curves.items():
            try:
                if math.isclose(float(candidate), float(threshold), rel_tol=0.0, abs_tol=1e-12):
                    return [dict(value) for value in values]
            except (TypeError, ValueError):
                continue
        raise V3EvaluationError(
            f"{slug}: decoder did not supply curve blocks at threshold {threshold}"
        )

    def curve_thresholds(self) -> tuple[float, ...]:
        values: set[float] = set()
        for episode in self.episodes.values():
            for key in episode.curves:
                try:
                    value = float(key)
                except (TypeError, ValueError) as exc:
                    raise V3EvaluationError(f"invalid curve threshold {key!r}") from exc
                if not math.isfinite(value) or not 0.0 <= value <= 1.0:
                    raise V3EvaluationError(f"curve threshold must be in [0,1], got {value}")
                values.add(value)
        return tuple(sorted(values))


def _canonical_json(value: Any) -> bytes:
    return json.dumps(
        value,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")


def canonical_json_sha256(value: Any) -> str:
    """Hash JSON independent of whitespace and object key order."""

    return hashlib.sha256(_canonical_json(value)).hexdigest()


def manifest_content_sha256(payload: Mapping[str, Any]) -> str:
    """Hash a frozen manifest without including its self-referential hash."""

    copied = copy.deepcopy(dict(payload))
    copied.pop("contentSha256", None)
    return canonical_json_sha256(copied)


def _partition_key(value: str) -> str:
    normalized = str(value).strip().casefold().replace("-", "_")
    aliases = {
        "hardnegative": "hard_negative",
        "hard_negatives": "hard_negative",
        "cal": "calibration",
    }
    return aliases.get(normalized, normalized)


def _partition_rows(payload: Mapping[str, Any], partition: str) -> list[dict[str, Any]]:
    key = _partition_key(partition)
    raw = payload.get(key)
    if raw is None and key == "hard_negative":
        raw = payload.get("hardNegative")
    if raw is None:
        return []
    if isinstance(raw, Mapping):
        raw = raw.get("episodes", raw.get("rows", []))
    if not isinstance(raw, list):
        raise V3EvaluationError(f"manifest partition {partition!r} must be a list")
    result: list[dict[str, Any]] = []
    for index, value in enumerate(raw):
        if isinstance(value, str):
            result.append({"slug": value})
        elif isinstance(value, Mapping):
            row = dict(value)
            slug = str(row.get("slug", "")).strip()
            if not slug:
                raise V3EvaluationError(f"manifest {partition}[{index}] has no slug")
            row["slug"] = slug
            result.append(row)
        else:
            raise V3EvaluationError(f"manifest {partition}[{index}] must be an object or slug")
    return result


def load_frozen_manifest(path: str | os.PathLike[str]) -> FrozenManifest:
    """Load and verify a v3 manifest before any test labels are read."""

    manifest_path = Path(path).resolve()
    try:
        payload = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3EvaluationError(f"could not read frozen manifest {manifest_path}") from exc
    if not isinstance(payload, Mapping):
        raise V3EvaluationError("frozen manifest must be a JSON object")
    try:
        schema_version = int(payload.get("schemaVersion", -1))
    except (TypeError, ValueError) as exc:
        raise V3EvaluationError("frozen manifest must have schemaVersion 3") from exc
    if schema_version != SCHEMA_VERSION:
        raise V3EvaluationError("frozen manifest must have schemaVersion 3")
    if str(payload.get("status", "")).casefold() != "frozen":
        raise V3EvaluationError("evaluation requires status=frozen in the manifest")
    supplied = str(payload.get("contentSha256", "")).casefold()
    if not _is_sha256(supplied) or supplied != manifest_content_sha256(payload):
        raise V3EvaluationError("frozen manifest contentSha256 does not match its content")

    partition_names = ("train", "dev", "calibration", "test", "hard_negative")
    partitions = {
        name: tuple(_partition_rows(payload, name))
        for name in partition_names
    }
    test_rows = partitions["test"]
    if not test_rows:
        raise V3EvaluationError("frozen manifest must contain a non-empty test partition")
    seen: dict[str, str] = {}
    for partition, rows in partitions.items():
        for row in rows:
            slug = str(row["slug"])
            if slug in seen:
                raise V3EvaluationError(
                    f"episode {slug} appears in both {seen[slug]} and {partition}"
                )
            seen[slug] = partition
            if "durationSec" in row:
                try:
                    duration = float(row["durationSec"])
                except (TypeError, ValueError) as exc:
                    raise V3EvaluationError(f"{slug}: durationSec is not numeric") from exc
                if not math.isfinite(duration) or duration < 0:
                    raise V3EvaluationError(f"{slug}: durationSec must be finite and non-negative")
            if "lineCount" in row:
                try:
                    line_count = int(row["lineCount"])
                except (TypeError, ValueError) as exc:
                    raise V3EvaluationError(f"{slug}: lineCount is not an integer") from exc
                if line_count < 0 or line_count != row["lineCount"]:
                    raise V3EvaluationError(f"{slug}: lineCount must be a non-negative integer")
    return FrozenManifest(
        path=manifest_path,
        payload=dict(payload),
        content_sha256=supplied,
        partitions=partitions,
    )


def threshold_key(value: float) -> str:
    number = float(value)
    if not math.isfinite(number) or not 0.0 <= number <= 1.0:
        raise V3EvaluationError(f"threshold must be in [0,1], got {value!r}")
    return f"{number:.12g}"


def _is_sha256(value: str) -> bool:
    return len(value) == 64 and all(character in "0123456789abcdef" for character in value.casefold())


def _finite_probability(value: Any, *, context: str) -> float:
    try:
        probability = float(value)
    except (TypeError, ValueError) as exc:
        raise V3EvaluationError(f"{context}: probability is not numeric") from exc
    if not math.isfinite(probability) or not 0.0 <= probability <= 1.0:
        raise V3EvaluationError(f"{context}: probability must be finite and in [0,1]")
    return probability


def _block_values(raw: Any, *, context: str, duration: float | None = None) -> tuple[dict[str, Any], ...]:
    if raw is None:
        return ()
    if not isinstance(raw, list):
        raise V3EvaluationError(f"{context}: decoder blocks must be a list")
    result: list[dict[str, Any]] = []
    previous_start = -math.inf
    for index, value in enumerate(raw):
        if not isinstance(value, Mapping):
            raise V3EvaluationError(f"{context}[{index}] must be an object")
        row = dict(value)
        try:
            start = float(row.get("startSec", row.get("start")))
            end = float(row.get("endSec", row.get("end")))
        except (TypeError, ValueError) as exc:
            raise V3EvaluationError(f"{context}[{index}] has invalid interval") from exc
        if not math.isfinite(start) or not math.isfinite(end) or end < start:
            raise V3EvaluationError(f"{context}[{index}] has invalid interval")
        if duration is not None and (start < 0.0 or end > duration):
            raise V3EvaluationError(f"{context}[{index}] lies outside episode duration")
        if start < previous_start:
            raise V3EvaluationError(f"{context} must be sorted by startSec")
        previous_start = start
        row["startSec"], row["endSec"] = start, end
        result.append(row)
    return tuple(result)


def _line_values(raw: Any, *, context: str) -> tuple[tuple[dict[str, Any], ...], tuple[float, ...]]:
    if raw is None:
        raise V3EvaluationError(f"{context}: line probabilities are required")
    if isinstance(raw, Mapping):
        raw = raw.get("lines", raw.get("probabilities"))
    if not isinstance(raw, list):
        raise V3EvaluationError(f"{context}: lines/probabilities must be a list")
    lines: list[dict[str, Any]] = []
    probabilities: list[float] = []
    for expected_index, value in enumerate(raw):
        if isinstance(value, Mapping):
            row = dict(value)
            index_value = row.get("index", expected_index)
            try:
                index = int(index_value)
            except (TypeError, ValueError) as exc:
                raise V3EvaluationError(f"{context}[{expected_index}]: index is not integer") from exc
            if index != expected_index:
                raise V3EvaluationError(
                    f"{context}: lines must be in contiguous index/order (expected {expected_index}, got {index})"
                )
            probability_value = row.get(
                "calibratedProbability",
                row.get("probability", row.get("p")),
            )
            if probability_value is None:
                raise V3EvaluationError(f"{context}[{expected_index}]: missing probability")
            row["index"] = index
            row["probability"] = _finite_probability(
                probability_value, context=f"{context}[{expected_index}]"
            )
        else:
            row = {"index": expected_index}
            row["probability"] = _finite_probability(
                value, context=f"{context}[{expected_index}]"
            )
        lines.append(row)
        probabilities.append(row["probability"])
    return tuple(lines), tuple(probabilities)


def _episode_payloads(payload: Mapping[str, Any]) -> dict[str, Mapping[str, Any]]:
    raw = payload.get("episodes")
    if isinstance(raw, Mapping):
        result: dict[str, Mapping[str, Any]] = {}
        for slug, value in raw.items():
            if not isinstance(value, Mapping):
                raise V3EvaluationError(f"episodes[{slug!r}] must be an object")
            key = str(slug)
            if not key.strip():
                raise V3EvaluationError("prediction episode slug cannot be empty")
            if key in result:
                raise V3EvaluationError(f"duplicate prediction episode {key}")
            result[key] = value
        return result
    if isinstance(raw, list):
        result: dict[str, Mapping[str, Any]] = {}
        for index, value in enumerate(raw):
            if not isinstance(value, Mapping) or not value.get("slug"):
                raise V3EvaluationError(f"episodes[{index}] must contain a slug")
            slug = str(value["slug"])
            if slug in result:
                raise V3EvaluationError(f"duplicate prediction episode {slug}")
            result[slug] = value
        return result
    raise V3EvaluationError("prediction artifact must contain an episodes object/list")


def _top_level_curves(payload: Mapping[str, Any]) -> Mapping[str, Any]:
    raw = payload.get("curves", payload.get("decodedByThreshold", {}))
    if raw is None:
        if "curves" in payload or "decodedByThreshold" in payload:
            raise V3EvaluationError("prediction curves cannot be null")
        return {}
    if not isinstance(raw, Mapping):
        raise V3EvaluationError("prediction curves must be an object")
    return raw


def load_prediction_artifact(
    path: str | os.PathLike[str],
    *,
    manifest_sha256: str | None = None,
    policy_sha256: str | None = None,
    calibration_sha256: str | None = None,
    required_slugs: Iterable[str] | None = None,
    durations: Mapping[str, float] | None = None,
    require_decoded: bool = True,
    expected_model_version: str | None = None,
) -> PredictionArtifact:
    """Validate an external line-probability + decoder-output artifact."""

    prediction_path = Path(path).resolve()
    try:
        payload = json.loads(prediction_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3EvaluationError(f"could not read prediction artifact {prediction_path}") from exc
    if not isinstance(payload, Mapping):
        raise V3EvaluationError("prediction artifact must be a JSON object")
    try:
        schema_version = int(payload.get("schemaVersion", -1))
    except (TypeError, ValueError) as exc:
        raise V3EvaluationError("prediction artifact must have schemaVersion 3") from exc
    if schema_version != SCHEMA_VERSION:
        raise V3EvaluationError("prediction artifact must have schemaVersion 3")
    model_version = str(payload.get("modelVersion", "")).strip()
    if not model_version:
        raise V3EvaluationError("prediction artifact is missing modelVersion")
    if expected_model_version is not None and model_version.casefold() not in {
        expected_model_version.casefold(), f"adclassifier-{expected_model_version}".casefold()
    }:
        raise V3EvaluationError(
            f"prediction modelVersion must be {expected_model_version}, got {model_version}"
        )
    decoder = payload.get("decoder")
    if not isinstance(decoder, Mapping):
        raise V3EvaluationError(
            "prediction artifact must identify the external frozen decoder in decoder{}"
        )
    decoder_version = str(decoder.get("version", payload.get("decoderVersion", ""))).strip()
    nested_policy = decoder.get("policy")
    nested_policy_sha = (
        nested_policy.get("sha256", nested_policy.get("policySha256", ""))
        if isinstance(nested_policy, Mapping) else ""
    )
    decoder_policy_sha = str(
        decoder.get(
            "policySha256",
            decoder.get("policyHash", nested_policy_sha or payload.get("decoderPolicySha256", "")),
        )
    ).strip().casefold()
    if not decoder_version or not decoder_policy_sha:
        raise V3EvaluationError("decoder version and policySha256 are required")
    if not _is_sha256(decoder_policy_sha):
        raise V3EvaluationError("decoder policySha256 must be a SHA-256 digest")
    split_sha = str(payload.get("splitSha256", payload.get("manifestSha256", ""))).strip().casefold()
    if not _is_sha256(split_sha):
        raise V3EvaluationError("prediction artifact must carry splitSha256")
    if manifest_sha256 and split_sha != str(manifest_sha256).casefold():
        raise V3EvaluationError("prediction splitSha256 does not match frozen manifest")
    if policy_sha256 and decoder_policy_sha != str(policy_sha256).casefold():
        raise V3EvaluationError("prediction decoder policy does not match the frozen policy")
    calibration = payload.get("calibrationSha256")
    calibration_sha = str(calibration).strip().casefold() if calibration else None
    if calibration_sha is not None and not _is_sha256(calibration_sha):
        raise V3EvaluationError("calibrationSha256 must be a SHA-256 digest")
    if calibration_sha256 is not None:
        expected_calibration_sha = str(calibration_sha256).strip().casefold()
        if not _is_sha256(expected_calibration_sha):
            raise V3EvaluationError("expected calibrationSha256 must be a SHA-256 digest")
        if calibration_sha != expected_calibration_sha:
            raise V3EvaluationError("prediction calibration does not match the frozen mapping")
    episode_payloads = _episode_payloads(payload)
    top_curves = _top_level_curves(payload)
    for threshold, slug_map in top_curves.items():
        try:
            threshold_key(float(threshold))
        except (TypeError, ValueError) as exc:
            raise V3EvaluationError(f"curves has invalid threshold {threshold!r}") from exc
        if not isinstance(slug_map, Mapping):
            raise V3EvaluationError(f"curves[{threshold}] must map slugs to block lists")
        unknown_slugs = sorted(set(str(slug) for slug in slug_map) - set(episode_payloads))
        if unknown_slugs:
            raise V3EvaluationError(
                f"curves[{threshold}] contains unknown episodes: {', '.join(unknown_slugs)}"
            )
    required = tuple(sorted(set(str(value) for value in (required_slugs or episode_payloads))))
    missing = [slug for slug in required if slug not in episode_payloads]
    if missing:
        raise V3EvaluationError(f"prediction artifact is missing episodes: {', '.join(missing)}")
    episodes: dict[str, PredictionEpisode] = {}
    required_set = set(required)
    for slug in sorted(episode_payloads):
        raw_episode = episode_payloads[slug]
        duration = durations.get(slug) if durations else None
        if raw_episode.get("lineCount") is not None:
            try:
                expected_line_count = int(raw_episode["lineCount"])
            except (TypeError, ValueError) as exc:
                raise V3EvaluationError(f"{slug}: lineCount is not an integer") from exc
        else:
            expected_line_count = None
        lines, probabilities = _line_values(
            raw_episode.get("lines", raw_episode.get("probabilities")),
            context=f"{slug}.lines",
        )
        block_key = next(
            (key for key in ("blocks", "decodedBlocks", "decoded") if key in raw_episode),
            None,
        )
        if block_key is not None and raw_episode.get(block_key) is None:
            raise V3EvaluationError(f"{slug}.{block_key}: decoder blocks cannot be null")
        blocks = _block_values(
            raw_episode.get("blocks", raw_episode.get("decodedBlocks", raw_episode.get("decoded"))),
            context=f"{slug}.blocks",
            duration=duration,
        )
        blocks_supplied = block_key is not None
        if expected_line_count is not None and len(lines) != expected_line_count:
            raise V3EvaluationError(
                f"{slug}: lineCount={expected_line_count} but {len(lines)} lines supplied"
            )
        raw_curves = raw_episode.get("curves", raw_episode.get("decodedByThreshold", {}))
        if raw_curves is None:
            if "curves" in raw_episode or "decodedByThreshold" in raw_episode:
                raise V3EvaluationError(f"{slug}.curves cannot be null")
            raw_curves = {}
        if not isinstance(raw_curves, Mapping):
            raise V3EvaluationError(f"{slug}.curves must be an object")
        curves: dict[str, tuple[dict[str, Any], ...]] = {}
        for threshold, values in raw_curves.items():
            try:
                key = threshold_key(float(threshold))
            except (TypeError, ValueError) as exc:
                raise V3EvaluationError(f"{slug}.curves has invalid threshold {threshold!r}") from exc
            curves[key] = _block_values(
                values, context=f"{slug}.curves[{threshold}]", duration=duration
            )
        # A top-level curve is expected to map threshold -> slug -> blocks.
        for threshold, slug_map in top_curves.items():
            if not isinstance(slug_map, Mapping) or slug not in slug_map:
                continue
            try:
                key = threshold_key(float(threshold))
            except (TypeError, ValueError) as exc:
                raise V3EvaluationError(f"curves has invalid threshold {threshold!r}") from exc
            curves[key] = _block_values(
                slug_map[slug], context=f"curves[{threshold}].{slug}", duration=duration
            )
        if require_decoded and slug in required_set and not blocks_supplied and not curves:
            raise V3EvaluationError(
                f"{slug}: no frozen decoder blocks supplied; probabilities alone cannot be scored"
            )
        episodes[slug] = PredictionEpisode(
            slug=slug,
            lines=lines,
            probabilities=probabilities,
            blocks=blocks,
            curves=curves,
            blocks_supplied=blocks_supplied,
        )
    return PredictionArtifact(
        path=prediction_path,
        payload=dict(payload),
        model_version=model_version,
        decoder_version=decoder_version,
        decoder_policy_sha256=decoder_policy_sha,
        split_sha256=split_sha,
        calibration_sha256=calibration_sha,
        episodes=episodes,
    )


def load_gold(path: str | os.PathLike[str], *, slugs: Iterable[str]) -> dict[str, list[dict[str, Any]]]:
    """Load ground-truth blocks from the benchmark or a v3 gold manifest."""

    gold_path = Path(path).resolve()
    try:
        payload = json.loads(gold_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3EvaluationError(f"could not read gold labels {gold_path}") from exc
    if isinstance(payload, Mapping):
        raw_episodes = payload.get("episodes", payload)
        if isinstance(raw_episodes, list):
            rows = {str(row.get("slug")): row for row in raw_episodes if isinstance(row, Mapping)}
        elif isinstance(raw_episodes, Mapping):
            rows = {str(slug): row for slug, row in raw_episodes.items() if isinstance(row, Mapping)}
        else:
            raise V3EvaluationError("gold episodes must be a list/object")
    elif isinstance(payload, list):
        rows = {str(row.get("slug")): row for row in payload if isinstance(row, Mapping)}
    else:
        raise V3EvaluationError("gold labels must be a JSON object/list")
    result: dict[str, list[dict[str, Any]]] = {}
    for slug in sorted(set(str(value) for value in slugs)):
        row = rows.get(slug)
        if row is None:
            raise V3EvaluationError(f"gold labels are missing {slug}")
        raw_blocks = row.get("ads", row.get("blocks", []))
        if not isinstance(raw_blocks, list):
            raise V3EvaluationError(f"gold {slug}: ads/blocks must be a list")
        if any(not isinstance(value, Mapping) for value in raw_blocks):
            raise V3EvaluationError(f"gold {slug}: every ad block must be an object")
        result[slug] = [dict(value) for value in raw_blocks]
    return result


def _metadata(manifest: FrozenManifest, partition: str) -> tuple[dict[str, Mapping[str, Any]], dict[str, float]]:
    rows = manifest.rows(partition)
    metadata = {str(row["slug"]): row for row in rows}
    durations: dict[str, float] = {}
    for slug, row in metadata.items():
        if "durationSec" not in row:
            raise V3EvaluationError(f"{slug}: frozen manifest row lacks durationSec")
        duration = float(row["durationSec"])
        if not math.isfinite(duration) or duration < 0:
            raise V3EvaluationError(f"{slug}: durationSec is invalid")
        durations[slug] = duration
    return metadata, durations


def _selected_predictions(
    artifact: PredictionArtifact,
    slugs: Sequence[str],
    threshold: float | None,
) -> dict[str, list[dict[str, Any]]]:
    return {slug: artifact.blocks_for(slug, threshold) for slug in sorted(slugs)}


def evaluate_operating_point(
    manifest: FrozenManifest,
    artifact: PredictionArtifact,
    *,
    partition: str,
    gold_by_slug: Mapping[str, Sequence[Any]],
    threshold: float | None = None,
    reliability_bins: int = 10,
) -> dict[str, Any]:
    """Score one externally decoded operating point and line calibration."""

    metadata, durations = _metadata(manifest, partition)
    slugs = tuple(sorted(metadata))
    predictions = _selected_predictions(artifact, slugs, threshold)
    score = score_collection(
        {slug: list(gold_by_slug.get(slug, ())) for slug in slugs},
        predictions,
        durations,
        metadata_by_slug=metadata,
    )
    lines = {slug: list(artifact.episodes[slug].lines) for slug in slugs}
    probabilities = {slug: list(artifact.episodes[slug].probabilities) for slug in slugs}
    for slug in slugs:
        expected_line_count = metadata[slug].get("lineCount")
        if expected_line_count is not None and len(lines[slug]) != int(expected_line_count):
            raise V3EvaluationError(
                f"{slug}: frozen manifest expects {expected_line_count} lines, got {len(lines[slug])}"
            )
    source_by_slug = {slug: str(row.get("source", "unknown")) for slug, row in metadata.items()}
    calibration = score_line_probabilities(
        lines,
        probabilities,
        {slug: list(gold_by_slug.get(slug, ())) for slug in slugs},
        bin_count=reliability_bins,
        source_by_slug=source_by_slug,
        source="podcast",
    )
    result = {
        "partition": partition,
        "threshold": threshold,
        "score": score,
        "lineCalibration": calibration,
        "sub60": sub60_miss(score),
    }
    return result


def evaluate_curve(
    manifest: FrozenManifest,
    artifact: PredictionArtifact,
    *,
    partition: str,
    gold_by_slug: Mapping[str, Sequence[Any]],
    thresholds: Sequence[float] | None = None,
) -> dict[str, Any]:
    """Evaluate decoder-supplied block curves without decoding probabilities."""

    requested = artifact.curve_thresholds() if thresholds is None else thresholds
    try:
        values = tuple(sorted({float(value) for value in requested}))
    except (TypeError, ValueError) as exc:
        raise V3EvaluationError("curve thresholds must be numeric") from exc
    for value in values:
        threshold_key(value)
    if not values:
        return {"status": "not-measured", "reason": "decoder supplied no threshold curve"}
    rows = []
    for threshold in values:
        operating = evaluate_operating_point(
            manifest,
            artifact,
            partition=partition,
            gold_by_slug=gold_by_slug,
            threshold=threshold,
        )
        score = operating["score"]
        rows.append({
            "threshold": threshold,
            "adRecall": score.get("adRecall"),
            "contentLoss": score.get("contentLoss"),
            "earlyContentSeconds": score.get("earlyContentSeconds"),
            "earlyStartRate": score.get("earlyStartRate"),
            "falseAlarmBlocks": score.get("falseAlarmBlocks"),
        })
    return {"status": "measured", "thresholds": sorted(rows, key=lambda row: row["threshold"]), "count": len(rows)}


def _hard_negative_metrics(manifest: FrozenManifest, artifact: PredictionArtifact, threshold: float | None) -> dict[str, Any]:
    metadata, durations = _metadata(manifest, "hard_negative")
    if not metadata:
        return {"status": "not-measured", "reason": "frozen manifest has no hard_negative partition"}
    try:
        predictions = _selected_predictions(artifact, tuple(sorted(metadata)), threshold)
    except V3EvaluationError as exc:
        return {
            "status": "not-measured",
            "reason": f"decoder output is missing hard-negative episodes: {exc}",
            "episodes": len(metadata),
        }
    result = hard_negative_fpr(predictions, durations)
    result["status"] = "measured"
    result["threshold"] = threshold
    result["sources"] = sorted({str(row.get("source", "unknown")) for row in metadata.values()})
    return result


def _metric_value(metrics: Mapping[str, Any], key: str) -> Any:
    if key in metrics:
        return metrics[key]
    score = metrics.get("score")
    if isinstance(score, Mapping):
        return score.get(key)
    return None


def _criterion(name: str, value: Any, threshold: Any, *, relation: str, reason: str | None = None) -> dict[str, Any]:
    if value is None:
        return {"status": "not-measured", "value": value, "threshold": threshold, "relation": relation, "reason": reason or "required measurement is absent"}
    try:
        measured = float(value)
        target = float(threshold)
    except (TypeError, ValueError):
        return {"status": "not-measured", "value": value, "threshold": threshold, "relation": relation, "reason": "measurement is not numeric"}
    if not math.isfinite(measured) or not math.isfinite(target):
        return {"status": "not-measured", "value": value, "threshold": threshold, "relation": relation, "reason": reason or "measurement is not finite"}
    passed = measured >= target if relation == ">=" else measured <= target
    return {"status": "pass" if passed else "fail", "value": value, "threshold": threshold, "relation": relation}


def _nested_metric(metrics: Mapping[str, Any], container: str, key: str) -> Any:
    nested = metrics.get(container)
    if isinstance(nested, Mapping):
        if str(nested.get("status", "measured")).casefold() == "not-measured":
            return None
        return nested.get(key)
    return None


def gate_verdict(
    baseline: Mapping[str, Any] | None,
    candidate: Mapping[str, Any],
    *,
    gate: Mapping[str, Any] | None = None,
    hard_negative: Mapping[str, Any] | None = None,
    latency_seconds: float | None = None,
    bundle_bytes: int | None = None,
) -> dict[str, Any]:
    """Apply all nine V3 criteria with explicit not-measured states."""

    limits = {**DEFAULT_GATE, **dict(gate or {})}
    # Accept a complete operating-point report as ``candidate`` as well as the
    # compact score shape used internally.  This keeps the public gate helper
    # useful when reviewing a saved JSON report.
    if latency_seconds is None:
        latency_seconds = candidate.get("latencySeconds60Min")
    if bundle_bytes is None:
        bundle_bytes = candidate.get("bundleBytes")
    if hard_negative is None and isinstance(candidate.get("hardNegative"), Mapping):
        hard_negative = candidate.get("hardNegative")
    baseline_ad_recall = _metric_value(baseline or {}, "adRecall")
    candidate_ad_recall = _metric_value(candidate, "adRecall")
    try:
        baseline_target = (
            float(baseline_ad_recall) + float(limits["adRecallGain"])
            if baseline_ad_recall is not None else None
        )
    except (KeyError, TypeError, ValueError) as exc:
        raise V3EvaluationError("B0 adRecall and adRecallGain must be numeric") from exc
    criteria = {
        "adRecall": _criterion(
            "adRecall",
            candidate_ad_recall,
            baseline_target,
            relation=">=",
            reason="B0 adRecall is missing" if baseline_ad_recall is None else None,
        ),
        "contentLoss": _criterion("contentLoss", _metric_value(candidate, "contentLoss"), limits["contentLossMax"], relation="<="),
        "earlyContentSeconds": _criterion("earlyContentSeconds", _metric_value(candidate, "earlyContentSeconds"), limits["earlyContentSecondsMax"], relation="<="),
        "earlyStartRate": _criterion("earlyStartRate", _metric_value(candidate, "earlyStartRate"), limits["earlyStartRateMax"], relation="<="),
        "ece": _criterion(
            "ece",
            _nested_metric(candidate, "lineCalibration", "ece"),
            limits["eceMax"],
            relation="<=",
        ),
        "sub60MissRate": _criterion(
            "sub60MissRate",
            _nested_metric(candidate, "sub60", "missRate")
            if _nested_metric(candidate, "sub60", "missRate") is not None
            else candidate.get("sub60MissRate"),
            limits["sub60MissRateMax"],
            relation="<=",
        ),
        "inferenceSeconds60Min": _criterion("inferenceSeconds60Min", latency_seconds, limits["latencySecondsMax"], relation="<="),
        "bundleBytes": _criterion("bundleBytes", bundle_bytes, limits["bundleBytesMax"], relation="<="),
        "hardNegativeFpr": _criterion(
            "hardNegativeFpr",
            (hard_negative or {}).get("episodeFpr")
            if isinstance(hard_negative, Mapping) and hard_negative.get("status", "measured") == "measured"
            else None,
            limits["hardNegativeFprMax"],
            relation="<=",
            reason="hard-negative partition/result is absent" if not hard_negative or hard_negative.get("status") != "measured" else None,
        ),
    }
    statuses = {row["status"] for row in criteria.values()}
    status = "fail" if "fail" in statuses else "not-measured" if "not-measured" in statuses else "pass"
    return {
        "status": status,
        "pass": status == "pass",
        "criteria": criteria,
        "gate": limits,
        "baselineAdRecall": baseline_ad_recall,
    }


def _write_json_once(path: Path, payload: Mapping[str, Any]) -> None:
    if path.exists():
        raise OneShotViolation(f"refusing to overwrite existing report {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".part")
    temporary.write_text(
        json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    temporary.replace(path)


def _file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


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
    encoded = json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    except FileExistsError as exc:
        raise OneShotViolation(f"test receipt already exists: {path}") from exc
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(encoded)
    except Exception:
        try:
            path.unlink()
        except OSError:
            pass
        raise
    return payload


def _report_inputs(manifest: FrozenManifest, artifact: PredictionArtifact, stage: str) -> dict[str, Any]:
    return {
        "stage": stage,
        "manifestSha256": manifest.content_sha256,
        "decoder": {
            "version": artifact.decoder_version,
            "policySha256": artifact.decoder_policy_sha256,
        },
        "modelVersion": artifact.model_version,
        "calibrationSha256": artifact.calibration_sha256,
        "predictionArtifact": str(artifact.path),
    }


def run_b0(
    *,
    manifest_path: str | os.PathLike[str],
    predictions_path: str | os.PathLike[str],
    gold_path: str | os.PathLike[str],
    policy_sha256: str,
    calibration_sha256: str | None = None,
    output_path: str | os.PathLike[str],
    receipt_path: str | os.PathLike[str],
    threshold: float | None = None,
    reliability_bins: int = 10,
    curve_thresholds: Sequence[float] | None = None,
    latency_seconds: float | None = None,
    bundle_bytes: int | None = None,
) -> dict[str, Any]:
    """Measure B0 using v2 emissions decoded by the frozen engine policy."""

    manifest = load_frozen_manifest(manifest_path)
    _verify_frozen_gold(manifest, gold_path)
    metadata, durations = _metadata(manifest, "test")
    artifact = load_prediction_artifact(
        predictions_path,
        manifest_sha256=manifest.content_sha256,
        policy_sha256=policy_sha256,
        calibration_sha256=calibration_sha256,
        required_slugs=metadata,
        durations=durations,
        require_decoded=True,
        expected_model_version="v2",
    )
    gold = load_gold(gold_path, slugs=metadata)
    receipt = _canonical_receipt(manifest, "b0")
    claim_one_shot(receipt, manifest_sha256=manifest.content_sha256, stage="b0")
    operating = evaluate_operating_point(
        manifest,
        artifact,
        partition="test",
        gold_by_slug=gold,
        threshold=threshold,
        reliability_bins=reliability_bins,
    )
    curve = evaluate_curve(
        manifest,
        artifact,
        partition="test",
        gold_by_slug=gold,
        thresholds=curve_thresholds,
    )
    hard_negative = _hard_negative_metrics(manifest, artifact, threshold)
    payload = {
        "schemaVersion": SCHEMA_VERSION,
        "status": "measured",
        "inputs": _report_inputs(manifest, artifact, "B0"),
        "test": operating,
        "curve": curve,
        "hardNegative": hard_negative,
        "latencySeconds60Min": latency_seconds,
        "bundleBytes": bundle_bytes,
        "protocol": {
            "decoderPolicyIndependent": True,
            "decoderOutputRequired": True,
            "testReceipt": str(receipt.resolve()),
        },
    }
    _write_report_once(Path(output_path).resolve(), payload)
    return payload


def run_final(
    *,
    manifest_path: str | os.PathLike[str],
    predictions_path: str | os.PathLike[str],
    gold_path: str | os.PathLike[str],
    b0_path: str | os.PathLike[str],
    policy_sha256: str,
    calibration_sha256: str | None = None,
    output_path: str | os.PathLike[str],
    receipt_path: str | os.PathLike[str],
    threshold: float | None = None,
    reliability_bins: int = 10,
    curve_thresholds: Sequence[float] | None = None,
    latency_seconds: float | None = None,
    bundle_bytes: int | None = None,
    gate: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    """Score V3 once and compare it with a previously measured B0."""

    manifest = load_frozen_manifest(manifest_path)
    _verify_frozen_gold(manifest, gold_path)
    _verify_report_integrity(Path(b0_path).resolve())
    try:
        b0 = json.loads(Path(b0_path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3EvaluationError(f"could not read B0 report {b0_path}") from exc
    if not isinstance(b0, Mapping) or b0.get("status") != "measured":
        raise V3EvaluationError("B0 report is absent or not measured")
    b0_inputs = b0.get("inputs")
    if (
        not isinstance(b0_inputs, Mapping)
        or str(b0_inputs.get("manifestSha256", "")).casefold() != manifest.content_sha256
    ):
        raise V3EvaluationError("B0 was measured against a different frozen manifest")
    b0_decoder = b0_inputs.get("decoder")
    if (
        not isinstance(b0_decoder, Mapping)
        or str(b0_decoder.get("policySha256", "")).casefold() != str(policy_sha256).casefold()
    ):
        raise V3EvaluationError("B0 was measured with a different decoder policy")
    metadata, durations = _metadata(manifest, "test")
    artifact = load_prediction_artifact(
        predictions_path,
        manifest_sha256=manifest.content_sha256,
        policy_sha256=policy_sha256,
        calibration_sha256=calibration_sha256,
        required_slugs=metadata,
        durations=durations,
        require_decoded=True,
        expected_model_version="v3",
    )
    if str(b0_decoder.get("version", "")) != artifact.decoder_version:
        raise V3EvaluationError("B0 and final use different frozen decoder versions")
    gold = load_gold(gold_path, slugs=metadata)
    receipt = _canonical_receipt(manifest, "final")
    claim_one_shot(receipt, manifest_sha256=manifest.content_sha256, stage="final")
    operating = evaluate_operating_point(
        manifest,
        artifact,
        partition="test",
        gold_by_slug=gold,
        threshold=threshold,
        reliability_bins=reliability_bins,
    )
    curve = evaluate_curve(
        manifest,
        artifact,
        partition="test",
        gold_by_slug=gold,
        thresholds=curve_thresholds,
    )
    hard_negative = _hard_negative_metrics(manifest, artifact, threshold)
    candidate_score = operating["score"]
    baseline_score = ((b0.get("test") or {}).get("score") if isinstance(b0.get("test"), Mapping) else None)
    if not isinstance(baseline_score, Mapping):
        raise V3EvaluationError("B0 report has no test score")
    gate_result = gate_verdict(
        baseline_score,
        {**candidate_score, "lineCalibration": operating.get("lineCalibration"), "sub60": operating.get("sub60")},
        gate=gate,
        hard_negative=hard_negative,
        latency_seconds=latency_seconds,
        bundle_bytes=bundle_bytes,
    )
    payload = {
        "schemaVersion": SCHEMA_VERSION,
        "status": "measured",
        "inputs": _report_inputs(manifest, artifact, "final"),
        "test": operating,
        "curve": curve,
        "hardNegative": hard_negative,
        "b0": {
            "report": str(Path(b0_path).resolve()),
            "adRecall": baseline_score.get("adRecall"),
        },
        "latencySeconds60Min": latency_seconds,
        "bundleBytes": bundle_bytes,
        "gate": gate_result,
        "protocol": {
            "decoderPolicyIndependent": True,
            "decoderOutputRequired": True,
            "testReceipt": str(receipt.resolve()),
        },
    }
    _write_report_once(Path(output_path).resolve(), payload)
    return payload


def _parse_thresholds(value: str | None) -> list[float] | None:
    if not value:
        return None
    try:
        result = [float(piece.strip()) for piece in value.split(",") if piece.strip()]
    except ValueError as exc:
        raise V3EvaluationError("thresholds must be comma-separated numbers") from exc
    if not result:
        raise V3EvaluationError("threshold list cannot be empty")
    for item in result:
        threshold_key(item)
    return result


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    verify = sub.add_parser("verify-manifest", help="verify a frozen manifest and print its hash")
    verify.add_argument("--manifest", required=True)

    def add_common(command: argparse.ArgumentParser) -> None:
        command.add_argument("--manifest", required=True)
        command.add_argument("--predictions", required=True)
        command.add_argument("--gold", required=True)
        command.add_argument("--policy-sha256", required=True)
        command.add_argument("--calibration-sha256")
        command.add_argument("--output", required=True)
        command.add_argument("--receipt", required=True)
        command.add_argument("--threshold", type=float)
        command.add_argument("--curve-thresholds", help="pre-registered comma-separated decoder curve thresholds")
        command.add_argument("--reliability-bins", type=int, default=10)
        command.add_argument("--latency-seconds", type=float)
        command.add_argument("--bundle-bytes", type=int)

    b0 = sub.add_parser("b0", help="measure v2 emissions through the frozen decoder")
    add_common(b0)
    final = sub.add_parser("final", help="one-shot V3 test evaluation and nine-criterion gate")
    add_common(final)
    final.add_argument("--b0", required=True)

    score = sub.add_parser("score", help="development score; consumes external decoder outputs only")
    score.add_argument("--manifest", required=True)
    score.add_argument("--predictions", required=True)
    score.add_argument("--gold", required=True)
    score.add_argument("--policy-sha256", required=True)
    score.add_argument("--calibration-sha256")
    score.add_argument("--partition", default="dev")
    score.add_argument("--threshold", type=float)
    score.add_argument("--curve-thresholds")
    score.add_argument("--reliability-bins", type=int, default=10)
    score.add_argument("--output")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        if args.command == "verify-manifest":
            manifest = load_frozen_manifest(args.manifest)
            print(json.dumps({"manifest": str(manifest.path), "contentSha256": manifest.content_sha256}, sort_keys=True))
            return 0
        manifest = load_frozen_manifest(args.manifest)
        metadata, durations = _metadata(manifest, args.partition if args.command == "score" else "test")
        artifact = load_prediction_artifact(
            args.predictions,
            manifest_sha256=manifest.content_sha256,
            policy_sha256=args.policy_sha256,
            calibration_sha256=args.calibration_sha256,
            required_slugs=metadata,
            durations=durations,
            require_decoded=True,
        )
        thresholds = _parse_thresholds(getattr(args, "curve_thresholds", None))
        if args.command == "score":
            gold = load_gold(args.gold, slugs=metadata)
            operating = evaluate_operating_point(
                manifest, artifact, partition=args.partition, gold_by_slug=gold,
                threshold=args.threshold, reliability_bins=args.reliability_bins,
            )
            curve = evaluate_curve(
                manifest, artifact, partition=args.partition, gold_by_slug=gold,
                thresholds=thresholds,
            )
            payload = {"schemaVersion": SCHEMA_VERSION, "status": "development", "test": operating, "curve": curve}
            if args.output:
                _write_json_once(Path(args.output).resolve(), payload)
            else:
                print(json.dumps(payload, indent=2, sort_keys=True))
            return 0
        if args.command == "b0":
            payload = run_b0(
                manifest_path=args.manifest, predictions_path=args.predictions, gold_path=args.gold,
                policy_sha256=args.policy_sha256, calibration_sha256=args.calibration_sha256,
                output_path=args.output, receipt_path=args.receipt,
                threshold=args.threshold, reliability_bins=args.reliability_bins, curve_thresholds=thresholds,
                latency_seconds=args.latency_seconds, bundle_bytes=args.bundle_bytes,
            )
            print(json.dumps({"status": payload["status"], "output": str(Path(args.output).resolve())}, sort_keys=True))
            return 0
        if args.command == "final":
            payload = run_final(
                manifest_path=args.manifest, predictions_path=args.predictions, gold_path=args.gold,
                b0_path=args.b0, policy_sha256=args.policy_sha256,
                calibration_sha256=args.calibration_sha256,
                output_path=args.output, receipt_path=args.receipt,
                threshold=args.threshold, reliability_bins=args.reliability_bins, curve_thresholds=thresholds,
                latency_seconds=args.latency_seconds, bundle_bytes=args.bundle_bytes,
            )
            print(json.dumps({"status": payload["gate"]["status"], "output": str(Path(args.output).resolve())}, sort_keys=True))
            return 0 if payload["gate"]["status"] == "pass" else 1
        raise V3EvaluationError(f"unknown command {args.command}")
    except (V3EvaluationError, MetricError) as exc:
        print(f"v3 evaluation error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
