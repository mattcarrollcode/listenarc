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

from .v3_evaluate_validation import FrozenManifest, PredictionArtifact, V3EvaluationError, threshold_key
from .v3_metrics import MetricError, hard_negative_fpr, score_collection, score_line_probabilities, sub60_miss

DEFAULT_GATE = {
    "adRecallGain": 0.05, "contentLossMax": 0.0041, "earlyContentSecondsMax": 8.0,
    "earlyStartRateMax": 1.0 / 13.0, "eceMax": 0.05, "sub60MissRateMax": 0.15,
    "latencySecondsMax": 5.0, "bundleBytesMax": 60 * 1024 * 1024,
    "hardNegativeFprMax": 0.02,
}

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
