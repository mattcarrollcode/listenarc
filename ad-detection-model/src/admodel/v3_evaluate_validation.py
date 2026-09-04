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

SCHEMA_VERSION = 3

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
