"""Decoder-independent metrics for the ad-classifier v3 evaluation.

The v3 model contract ends at one probability per transcript line.  This
module deliberately does not threshold or merge those probabilities.  A
decoder owned by the engine supplies the predicted intervals to
``score_collection`` (and, for a curve, one interval map per pre-registered
operating threshold).

All interval arithmetic here is performed in seconds using the union of
intervals.  Values are not rounded until a caller serializes a report.  This
is intentionally separate from :mod:`admodel.score`, whose 100-ms reference
mask and historical rounding are retained for v1/v2 replay compatibility.
"""

from __future__ import annotations

import math
from typing import Any, Iterable, Mapping, Sequence


EPSILON = 1e-9
BLOCK_COVERAGE = 0.5
DURATION_BANDS: tuple[tuple[str, float, float], ...] = (
    ("under60s", 0.0, 60.0),
    ("60to120s", 60.0, 120.0),
    ("120to300s", 120.0, 300.0),
    ("over300s", 300.0, math.inf),
)


class MetricError(ValueError):
    """Raised when a metric input is malformed."""


def _number(value: Any, *, context: str) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError) as exc:
        raise MetricError(f"{context}: expected a number") from exc
    if not math.isfinite(result):
        raise MetricError(f"{context}: expected a finite number")
    return result


def interval(value: Any, *, context: str = "interval") -> tuple[float, float]:
    """Return and validate ``(start, end)`` from a block-like value.

    Both the Python ``AdBlock`` object and the JSON spellings used by the
    benchmark (``startSec``/``endSec`` or ``start``/``end``) are accepted.
    Zero-duration values are harmless and are ignored by union arithmetic;
    negative durations are rejected.
    """

    if isinstance(value, Mapping):
        start_value = value.get("startSec", value.get("start"))
        end_value = value.get("endSec", value.get("end"))
    elif isinstance(value, (tuple, list)) and len(value) >= 2:
        start_value, end_value = value[0], value[1]
    else:
        start_value = getattr(value, "start", None)
        end_value = getattr(value, "end", None)
        if start_value is None:
            start_value = getattr(value, "startSec", None)
        if end_value is None:
            end_value = getattr(value, "endSec", None)
    start = _number(start_value, context=f"{context}.start")
    end = _number(end_value, context=f"{context}.end")
    if end < start:
        raise MetricError(f"{context}: end precedes start")
    return start, end


def _clip(pair: tuple[float, float], duration: float | None) -> tuple[float, float]:
    if duration is None:
        return pair
    if not math.isfinite(duration) or duration < 0:
        raise MetricError("duration must be finite and non-negative")
    return max(0.0, min(duration, pair[0])), max(0.0, min(duration, pair[1]))


def normalized_intervals(
    values: Iterable[Any], *, duration: float | None = None,
) -> list[tuple[float, float]]:
    """Normalize, optionally clip, and drop empty intervals in input order."""

    result: list[tuple[float, float]] = []
    for index, value in enumerate(values):
        pair = _clip(interval(value, context=f"interval[{index}]"), duration)
        if pair[1] > pair[0] + EPSILON:
            result.append(pair)
    return result


def union_intervals(intervals: Iterable[tuple[float, float]]) -> list[tuple[float, float]]:
    """Return sorted, non-overlapping intervals, merging touching ranges."""

    ordered = sorted(
        (float(start), float(end))
        for start, end in intervals
        if end > start + EPSILON
    )
    if not ordered:
        return []
    merged: list[list[float]] = [[ordered[0][0], ordered[0][1]]]
    for start, end in ordered[1:]:
        if start <= merged[-1][1] + EPSILON:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return [(start, end) for start, end in merged]


def union_length(intervals: Iterable[tuple[float, float]]) -> float:
    """Return the exact length of an interval union."""

    return sum(end - start for start, end in union_intervals(intervals))


def intersection_length(
    left: Iterable[tuple[float, float]], right: Iterable[tuple[float, float]],
) -> float:
    """Return the length of the intersection of two interval unions."""

    a = union_intervals(left)
    b = union_intervals(right)
    i = j = 0
    total = 0.0
    while i < len(a) and j < len(b):
        start = max(a[i][0], b[j][0])
        end = min(a[i][1], b[j][1])
        if end > start:
            total += end - start
        if a[i][1] < b[j][1]:
            i += 1
        else:
            j += 1
    return total


def covered_seconds(gold: Any, predictions: Iterable[Any]) -> float:
    """Return prediction coverage inside one gold block, without double count."""

    gold_pair = interval(gold, context="gold")
    clipped: list[tuple[float, float]] = []
    for index, prediction in enumerate(predictions):
        start, end = interval(prediction, context=f"prediction[{index}]")
        left, right = max(gold_pair[0], start), min(gold_pair[1], end)
        if right > left + EPSILON:
            clipped.append((left, right))
    return min(gold_pair[1] - gold_pair[0], union_length(clipped))


def _gold_category(value: Any) -> str:
    if isinstance(value, Mapping):
        return str(value.get("category") or "unknown")
    return str(getattr(value, "category", "") or "unknown")


def _flag(value: Any, *, default: bool = True) -> bool:
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return bool(value)
    text = str(value).strip().casefold()
    if text in {"false", "0", "no", "n", "unverified"}:
        return False
    if text in {"true", "1", "yes", "y", "verified"}:
        return True
    return default


def _gold_line_range(value: Any) -> tuple[int, int] | None:
    if isinstance(value, Mapping):
        start, end = value.get("startLine"), value.get("endLine")
    else:
        start = getattr(value, "start_line", None)
        end = getattr(value, "end_line", None)
    if start is None or end is None:
        return None
    try:
        start_i, end_i = int(start), int(end)
    except (TypeError, ValueError):
        return None
    return (start_i, end_i) if 0 <= start_i <= end_i else None


def _duration(value: Any) -> float:
    start, end = interval(value)
    return end - start


def _best_prediction(gold: Any, predictions: Sequence[Any]) -> Any | None:
    if not predictions:
        return None
    ranked = [
        (covered_seconds(gold, [candidate]), index, candidate)
        for index, candidate in enumerate(predictions)
    ]
    coverage, _, candidate = max(
        ranked,
        key=lambda item: (item[0], -interval(item[2])[0], -interval(item[2])[1]),
    )
    return candidate if coverage >= BLOCK_COVERAGE * _duration(gold) else None


def _earliest_overlapping_prediction(gold: Any, predictions: Sequence[Any]) -> Any | None:
    """Return the first decoder span that overlaps a gold block."""

    candidates = [
        (interval(candidate)[0], interval(candidate)[1], index, candidate)
        for index, candidate in enumerate(predictions)
        if covered_seconds(gold, [candidate]) > EPSILON
    ]
    if not candidates:
        return None
    return min(candidates, key=lambda item: (item[0], item[1], item[2]))[3]


def _block_stats(gold: Sequence[Any], predictions: Sequence[Any]) -> dict[str, Any]:
    detected = 0
    misses = 0
    boundary_start: list[float] = []
    boundary_end: list[float] = []
    early_count = 0
    for block in gold:
        duration = _duration(block)
        coverage = covered_seconds(block, predictions)
        if coverage + EPSILON >= BLOCK_COVERAGE * duration:
            detected += 1
            boundary_candidate = _best_prediction(block, predictions)
            if boundary_candidate is not None:
                block_start, block_end = interval(block)
                pred_start, pred_end = interval(boundary_candidate)
                boundary_start.append(pred_start - block_start)
                boundary_end.append(pred_end - block_end)
            early_candidate = _earliest_overlapping_prediction(block, predictions)
            if early_candidate is not None and interval(early_candidate)[0] < interval(block)[0] - 2.0:
                early_count += 1
        else:
            misses += 1
    false_alarms = 0
    for prediction in predictions:
        pred_duration = _duration(prediction)
        overlap = sum(
            covered_seconds(prediction, [block]) for block in gold
        )
        if overlap + EPSILON < BLOCK_COVERAGE * pred_duration:
            false_alarms += 1
    return {
        "gtBlocks": len(gold),
        "blocksDetected": detected,
        "blockMisses": misses,
        "blockMissRate50": misses / len(gold) if gold else None,
        "falseAlarmBlocks": false_alarms,
        "predBlocks": len(predictions),
        "boundaryStartErrorsSec": boundary_start,
        "boundaryEndErrorsSec": boundary_end,
        "earlyStartCount": early_count,
    }


def early_content_seconds(gold: Sequence[Any], predictions: Sequence[Any]) -> float:
    """Return predicted content before each true ad start.

    The content windows are ``[previous_gold_end, next_gold_start)`` (with
    ``previous_gold_end = 0`` for the first block).  They are disjoint, so an
    early model interval is counted once even when it overlaps more than one
    prediction.  This is deliberately a safety metric: an unrelated false
    positive in the pre-roll/content gap is counted as early content too.
    """

    ordered = sorted((interval(block, context="gold") for block in gold))
    previous_end = 0.0
    total = 0.0
    for start, end in ordered:
        if start > previous_end:
            window = [(previous_end, start)]
            pred_ranges = []
            for prediction in predictions:
                pred_start, pred_end = interval(prediction, context="prediction")
                left, right = max(previous_end, pred_start), min(start, pred_end)
                if right > left + EPSILON:
                    pred_ranges.append((left, right))
            total += intersection_length(pred_ranges, window)
        previous_end = max(previous_end, end)
    return total


def early_start_count(gold: Sequence[Any], predictions: Sequence[Any], *, seconds: float = 2.0) -> dict[str, Any]:
    """Count detected blocks whose best prediction starts more than ``seconds`` early."""

    if seconds < 0 or not math.isfinite(seconds):
        raise MetricError("early-start tolerance must be finite and non-negative")
    count = 0
    detected = 0
    for block in gold:
        block_duration = _duration(block)
        if covered_seconds(block, predictions) + EPSILON < BLOCK_COVERAGE * block_duration:
            continue
        detected += 1
        candidate = _earliest_overlapping_prediction(block, predictions)
        if candidate is None:
            continue
        # A block may be detected by several decoder spans whose union covers
        # at least half of the gold interval.  Their union starts at the
        # earliest overlapping span, which is the decoder block start for the
        # >2s safety criterion.
        if interval(candidate)[0] < interval(block)[0] - seconds:
            count += 1
    return {
        "count": count,
        "denominator": len(gold),
        "detectedDenominator": detected,
        "rate": count / len(gold) if gold else None,
        "toleranceSec": seconds,
    }


def _group_block_rows(
    gold_by_slug: Mapping[str, Sequence[Any]],
    predictions_by_slug: Mapping[str, Sequence[Any]],
    durations: Mapping[str, float],
    *,
    key_for_block,
) -> list[dict[str, Any]]:
    groups: dict[str, dict[str, Any]] = {}
    for slug in sorted(gold_by_slug):
        gold = list(gold_by_slug[slug])
        predictions = list(predictions_by_slug.get(slug, ()))
        for block in gold:
            key = str(key_for_block(slug, block))
            row = groups.setdefault(key, {"blocks": [], "predictions": []})
            row["blocks"].append(block)
        groups.setdefault(str(key_for_block(slug, None)), {"blocks": [], "predictions": []})
        # Predictions are attached to the group through the positive-overlap
        # gold block below.  This avoids assigning a prediction to two
        # categories when categories are mixed within one episode.
        for prediction in predictions:
            overlaps = [
                (covered_seconds(block, [prediction]), str(key_for_block(slug, block)))
                for block in gold
                if covered_seconds(block, [prediction]) > EPSILON
            ]
            if overlaps:
                _, key = max(overlaps, key=lambda value: (value[0], value[1]))
                groups.setdefault(key, {"blocks": [], "predictions": []})["predictions"].append(prediction)
    result = []
    for key in sorted(groups):
        blocks = groups[key]["blocks"]
        if not blocks:
            continue
        predictions = groups[key]["predictions"]
        ad_total = sum(_duration(block) for block in blocks)
        covered = sum(covered_seconds(block, predictions) for block in blocks)
        block_stats = _block_stats(blocks, predictions)
        result.append({
            "key": key,
            "groundTruthBlocks": len(blocks),
            "groundTruthSeconds": ad_total,
            "coveredSeconds": covered,
            "adRecall": covered / ad_total if ad_total else None,
            "missedEntirely": sum(covered_seconds(block, predictions) <= EPSILON for block in blocks),
            "missRate": (
                sum(covered_seconds(block, predictions) <= EPSILON for block in blocks) / len(blocks)
                if blocks else None
            ),
            "blockMisses50": block_stats["blockMisses"],
            "blockMissRate50": block_stats["blockMissRate50"],
            "predictedBlocks": len(predictions),
        })
    return result


def duration_band_rows(
    gold_by_slug: Mapping[str, Sequence[Any]],
    predictions_by_slug: Mapping[str, Sequence[Any]],
) -> list[dict[str, Any]]:
    """Return per-ground-truth-block diagnostics for the four fixed bands."""

    rows: list[dict[str, Any]] = []
    for name, lower, upper in DURATION_BANDS:
        blocks: list[Any] = []
        candidates: dict[str, list[Any]] = {}
        for slug in sorted(gold_by_slug):
            selected = [
                block for block in gold_by_slug[slug]
                if lower <= _duration(block) < upper
            ]
            if selected:
                blocks.extend(selected)
                candidates[slug] = list(predictions_by_slug.get(slug, ()))
        total = sum(_duration(block) for block in blocks)
        covered = sum(
            covered_seconds(block, candidates.get(slug, ()))
            for slug in sorted(gold_by_slug)
            for block in gold_by_slug[slug]
            if lower <= _duration(block) < upper
        )
        misses = sum(
            covered_seconds(block, candidates.get(slug, ())) <= EPSILON
            for slug in sorted(gold_by_slug)
            for block in gold_by_slug[slug]
            if lower <= _duration(block) < upper
        )
        block_misses = sum(
            covered_seconds(block, candidates.get(slug, ())) < BLOCK_COVERAGE * _duration(block)
            for slug in sorted(gold_by_slug)
            for block in gold_by_slug[slug]
            if lower <= _duration(block) < upper
        )
        split = sum(
            sum(
                covered_seconds(block, [prediction]) > EPSILON
                for prediction in candidates.get(slug, ())
            ) >= 2
            for slug in sorted(gold_by_slug)
            for block in gold_by_slug[slug]
            if lower <= _duration(block) < upper
        )
        rows.append({
            "band": name,
            "lowerSecondsInclusive": lower,
            "upperSecondsExclusive": None if math.isinf(upper) else upper,
            "groundTruthBlocks": len(blocks),
            "groundTruthSeconds": total,
            "coveredSeconds": covered,
            "adRecall": covered / total if total else None,
            "missedEntirely": misses,
            "missRate": misses / len(blocks) if blocks else None,
            "blockMisses50": block_misses,
            "blockMissRate50": block_misses / len(blocks) if blocks else None,
            "splitBlocks": split,
        })
    return rows


def reliability_bins(
    probabilities: Sequence[float], targets: Sequence[int | bool], *, bin_count: int = 10,
) -> list[dict[str, Any]]:
    """Return a deterministic reliability table with fixed equal-width bins."""

    if len(probabilities) != len(targets):
        raise MetricError("probabilities and targets must have the same length")
    if bin_count <= 0:
        raise MetricError("bin_count must be positive")
    bins: list[list[tuple[float, int]]] = [[] for _ in range(bin_count)]
    for index, (probability_value, target_value) in enumerate(zip(probabilities, targets)):
        probability = _number(probability_value, context=f"probability[{index}]")
        if not 0.0 <= probability <= 1.0:
            raise MetricError(f"probability[{index}] must be between 0 and 1")
        if isinstance(target_value, bool):
            target = int(target_value)
        else:
            try:
                target = int(target_value)
            except (TypeError, ValueError) as exc:
                raise MetricError(f"target[{index}] must be binary") from exc
            if target != target_value or target not in {0, 1}:
                raise MetricError(f"target[{index}] must be binary")
        if target not in {0, 1}:
            raise MetricError(f"target[{index}] must be binary")
        bucket = min(bin_count - 1, int(probability * bin_count))
        bins[bucket].append((probability, target))
    result: list[dict[str, Any]] = []
    for index, values in enumerate(bins):
        lower = index / bin_count
        upper = (index + 1) / bin_count
        count = len(values)
        mean_probability = sum(value[0] for value in values) / count if values else None
        empirical_rate = sum(value[1] for value in values) / count if values else None
        result.append({
            "bin": index,
            "lowerInclusive": lower,
            "upperExclusive": upper if index < bin_count - 1 else 1.0,
            "count": count,
            "positives": sum(value[1] for value in values),
            "meanPredicted": mean_probability,
            "empiricalRate": empirical_rate,
            "absoluteGap": abs(mean_probability - empirical_rate) if values else None,
        })
    return result


def expected_calibration_error(
    probabilities: Sequence[float], targets: Sequence[int | bool], *, bin_count: int = 10,
) -> dict[str, Any]:
    """Return fixed-bin ECE and its reliability table."""

    bins = reliability_bins(probabilities, targets, bin_count=bin_count)
    total = len(probabilities)
    value = (
        sum(row["count"] * (row["absoluteGap"] or 0.0) for row in bins) / total
        if total else None
    )
    brier = (
        sum((float(prediction) - int(bool(target))) ** 2 for prediction, target in zip(probabilities, targets)) / total
        if total else None
    )
    return {"ece": value, "brier": brier, "lineCount": total, "bins": bins}


def line_target_from_gold(line: Any, gold: Sequence[Any]) -> int:
    """Derive a binary target for one timestamped transcript line."""

    if isinstance(line, Mapping):
        index_value = line.get("index")
        start_value = line.get("start", line.get("startSec"))
        end_value = line.get("end", line.get("endSec"))
    else:
        index_value = getattr(line, "index", None)
        start_value = getattr(line, "start", None)
        end_value = getattr(line, "end", None)
    index = None
    if index_value is not None:
        try:
            index = int(index_value)
        except (TypeError, ValueError):
            index = None
    for block in gold:
        line_range = _gold_line_range(block)
        if index is not None and line_range is not None and line_range[0] <= index <= line_range[1]:
            return 1
        if start_value is None or end_value is None:
            continue
        line_start = _number(start_value, context="line.start")
        line_end = _number(end_value, context="line.end")
        block_start, block_end = interval(block, context="gold")
        if min(line_end, block_end) - max(line_start, block_start) > EPSILON:
            return 1
    return 0


def score_line_probabilities(
    lines_by_slug: Mapping[str, Sequence[Any]],
    probabilities_by_slug: Mapping[str, Sequence[float]],
    gold_by_slug: Mapping[str, Sequence[Any]],
    *,
    bin_count: int = 10,
    source_by_slug: Mapping[str, str] | None = None,
    source: str | None = None,
) -> dict[str, Any]:
    """Score per-line calibration, optionally restricted to one source."""

    probabilities: list[float] = []
    targets: list[int] = []
    line_counts: dict[str, int] = {}
    for slug in sorted(lines_by_slug):
        if source is not None and source_by_slug is not None:
            actual_source = str(source_by_slug.get(slug, "")).casefold()
            if actual_source != str(source).casefold():
                continue
        lines = list(lines_by_slug[slug])
        values = list(probabilities_by_slug.get(slug, ()))
        if len(lines) != len(values):
            raise MetricError(f"{slug}: probability count does not match line count")
        line_counts[slug] = len(lines)
        for line, probability in zip(lines, values):
            probabilities.append(float(probability))
            targets.append(line_target_from_gold(line, gold_by_slug.get(slug, ())))
    result = expected_calibration_error(probabilities, targets, bin_count=bin_count)
    result["episodesScored"] = sorted(line_counts)
    result["lineCounts"] = line_counts
    result["source"] = source
    result["status"] = "measured" if probabilities else "not-measured"
    if not probabilities:
        result["reason"] = "no lines matched the requested source"
    return result


def hard_negative_fpr(
    predictions_by_slug: Mapping[str, Sequence[Any]],
    durations: Mapping[str, float],
) -> dict[str, Any]:
    """Return episode-, time-, and prediction-count FPR for hard negatives.

    The gate uses ``episodeFpr`` by default because each hard-negative video is
    one independent example.  Time FPR is included so a report cannot hide a
    long false-positive interval behind a low episode count.
    """

    slugs = sorted(durations)
    false_episodes = sum(
        union_length(normalized_intervals(predictions_by_slug.get(slug, ()), duration=durations[slug])) > EPSILON
        for slug in slugs
    )
    false_seconds = sum(
        union_length(normalized_intervals(predictions_by_slug.get(slug, ()), duration=durations[slug]))
        for slug in slugs
    )
    total_seconds = sum(float(durations[slug]) for slug in slugs)
    return {
        "episodes": len(slugs),
        "falsePositiveEpisodes": false_episodes,
        "episodeFpr": false_episodes / len(slugs) if slugs else None,
        "falsePositiveSeconds": false_seconds,
        "timeFpr": false_seconds / total_seconds if total_seconds else None,
        "predictionCount": sum(len(predictions_by_slug.get(slug, ())) for slug in slugs),
        "episodesScored": slugs,
    }


def _aggregate_group(
    group_name: str,
    groups: Mapping[str, Sequence[tuple[Sequence[Any], Sequence[Any]]]],
) -> list[dict[str, Any]]:
    """Aggregate diagnostics without allowing intervals to cross episodes."""

    result: list[dict[str, Any]] = []
    for key in sorted(groups):
        episodes = groups[key]
        ad_total = sum(
            _duration(block)
            for blocks, _predictions in episodes
            for block in blocks
        )
        covered = sum(
            covered_seconds(block, predictions)
            for blocks, predictions in episodes
            for block in blocks
        )
        missed_entirely = sum(
            covered_seconds(block, predictions) <= EPSILON
            for blocks, predictions in episodes
            for block in blocks
        )
        stats = {
            "blockMisses": 0,
            "predBlocks": 0,
        }
        for blocks, predictions in episodes:
            episode_stats = _block_stats(blocks, predictions)
            stats["blockMisses"] += episode_stats["blockMisses"]
            stats["predBlocks"] += episode_stats["predBlocks"]
        block_count = sum(len(blocks) for blocks, _predictions in episodes)
        result.append({
            group_name: key,
            "groundTruthBlocks": block_count,
            "groundTruthSeconds": ad_total,
            "coveredSeconds": covered,
            "adRecall": covered / ad_total if ad_total else None,
            "missedEntirely": missed_entirely,
            "missRate": missed_entirely / block_count if block_count else None,
            "blockMisses50": stats["blockMisses"],
            "blockMissRate50": stats["blockMisses"] / block_count if block_count else None,
            "predictedBlocks": stats["predBlocks"],
        })
    return result


def score_collection(
    gold_by_slug: Mapping[str, Sequence[Any]],
    predictions_by_slug: Mapping[str, Sequence[Any]],
    durations: Mapping[str, float],
    *,
    metadata_by_slug: Mapping[str, Mapping[str, Any]] | None = None,
) -> dict[str, Any]:
    """Score one decoder operating point over a frozen collection."""

    metadata = metadata_by_slug or {}
    per_episode: list[dict[str, Any]] = []
    total_ad = total_content = total_covered = total_wrong = 0.0
    total_early_content = total_early_content_all = 0.0
    total_early_count_verified = total_early_count_all = 0
    verified_gt_blocks = 0
    total_stats = {
        "gtBlocks": 0, "blocksDetected": 0, "blockMisses": 0,
        "falseAlarmBlocks": 0, "predBlocks": 0, "earlyStartCount": 0,
    }
    category_groups: dict[str, list[tuple[list[Any], list[Any]]]] = {}
    show_groups: dict[str, list[tuple[list[Any], list[Any]]]] = {}
    source_groups: dict[str, list[tuple[list[Any], list[Any]]]] = {}
    normalized_predictions_by_slug: dict[str, list[tuple[float, float]]] = {}
    for slug in sorted(gold_by_slug):
        duration = _number(durations.get(slug), context=f"{slug}.duration")
        normalized_predictions_by_slug[slug] = normalized_intervals(
            predictions_by_slug.get(slug, ()), duration=duration
        )
    for slug in sorted(gold_by_slug):
        duration = _number(durations.get(slug), context=f"{slug}.duration")
        gold = list(gold_by_slug[slug])
        predictions = normalized_predictions_by_slug[slug]
        gold_ranges = normalized_intervals(gold, duration=duration)
        prediction_ranges = normalized_intervals(predictions, duration=duration)
        ad_seconds = union_length(gold_ranges)
        content_seconds = max(0.0, duration - ad_seconds)
        covered = intersection_length(gold_ranges, prediction_ranges)
        predicted_total = union_length(prediction_ranges)
        wrong = max(0.0, predicted_total - covered)
        # Use the validated/clipped interval views for all block and boundary
        # diagnostics too.  This makes the functional metric API safe for
        # callers that do not pass through the artifact loader first.
        stats = _block_stats(gold_ranges, prediction_ranges)
        early = early_start_count(gold_ranges, prediction_ranges)
        early_content = early_content_seconds(gold_ranges, prediction_ranges)
        effective_source = metadata.get(slug, {}).get(
            "corpusSource", metadata.get(slug, {}).get("source", "unknown")
        )
        row = {
            "slug": slug,
            "show": metadata.get(slug, {}).get("show", slug),
            "source": effective_source,
            "audioVerified": _flag(
                metadata.get(slug, {}).get(
                    "audioVerified",
                    metadata.get(
                        slug, {}
                    ).get("audio_verified", metadata.get(slug, {}).get("verified", True)),
                )
            ),
            "durationSeconds": duration,
            "adSeconds": ad_seconds,
            "contentSeconds": content_seconds,
            "coveredAdSeconds": covered,
            "contentWronglySkippedSeconds": wrong,
            "adRecall": covered / ad_seconds if ad_seconds else None,
            "contentLoss": wrong / content_seconds if content_seconds else None,
            "earlyContentSeconds": early_content,
            "earlyStarts": early,
            "metrics": stats,
        }
        per_episode.append(row)
        total_ad += ad_seconds
        total_content += content_seconds
        total_covered += covered
        total_wrong += wrong
        total_early_content_all += early_content
        total_early_count_all += early["count"]
        if row["audioVerified"]:
            total_early_content += early_content
            total_early_count_verified += early["count"]
            verified_gt_blocks += len(gold)
        for key in total_stats:
            total_stats[key] += stats.get(key, 0)
        show = str(metadata.get(slug, {}).get("show", slug))
        source = str(effective_source)
        show_groups.setdefault(show, []).append((list(gold), list(predictions)))
        source_groups.setdefault(source, []).append((list(gold), list(predictions)))
        category_gold: dict[str, list[Any]] = {}
        category_predictions: dict[str, list[Any]] = {}
        for block in gold:
            category = _gold_category(block)
            category_gold.setdefault(category, []).append(block)
        # Assign each predicted block to exactly one category, by its largest
        # positive overlap.  A global assignment avoids double-counting one
        # decoder block when adjacent gold blocks have different categories.
        for prediction in predictions:
            candidates = [
                (covered_seconds(block, [prediction]), _gold_category(block), index)
                for index, block in enumerate(gold)
                if covered_seconds(block, [prediction]) > EPSILON
            ]
            if candidates:
                _, category, _ = max(candidates, key=lambda item: (item[0], item[1], -item[2]))
                category_predictions.setdefault(category, []).append(prediction)
        for category, blocks in category_gold.items():
            category_groups.setdefault(category, []).append(
                (blocks, category_predictions.get(category, []))
            )
    total_early_count = total_early_count_verified
    gt_block_count = total_stats["gtBlocks"]
    duration_bands = duration_band_rows(gold_by_slug, normalized_predictions_by_slug)
    under60 = next(
        (row for row in duration_bands
         if row.get("band") == "under60s"),
        None,
    )
    under60_miss_rate = under60.get("missRate") if under60 else None
    pre_ad_early_seconds = total_early_content
    return {
        "adRecall": total_covered / total_ad if total_ad else None,
        "contentLoss": total_wrong / total_content if total_content else None,
        "adSeconds": total_ad,
        "contentSeconds": total_content,
        "coveredAdSeconds": total_covered,
        "contentWronglySkippedSeconds": total_wrong,
        "earlyContentSeconds": pre_ad_early_seconds,
        "preAdEarlySkipSeconds": pre_ad_early_seconds,
        "earlyContentSecondsAllEpisodes": total_early_content_all,
        "earlyStartCount": total_early_count,
        "earlyStartDenominator": verified_gt_blocks,
        "earlyStartRate": total_early_count / verified_gt_blocks if verified_gt_blocks else None,
        "earlyStartCountAllEpisodes": total_early_count_all,
        "gtBlocks": gt_block_count,
        "blocksDetected": total_stats["blocksDetected"],
        "blockMisses50": total_stats["blockMisses"],
        "blockMissRate50": total_stats["blockMisses"] / gt_block_count if gt_block_count else None,
        "falseAlarmBlocks": total_stats["falseAlarmBlocks"],
        "predictedBlocks": total_stats["predBlocks"],
        "sub60MissRate": under60_miss_rate,
        "perEpisode": per_episode,
        "durationBands": duration_bands,
        "categories": _aggregate_group("category", category_groups),
        "shows": _aggregate_group("show", show_groups),
        "sources": _aggregate_group("source", source_groups),
    }


def sub60_miss(metrics: Mapping[str, Any]) -> dict[str, Any]:
    """Extract the explicit zero-overlap sub-60-second miss criterion."""

    row = next((value for value in metrics.get("durationBands", []) if value.get("band") == "under60s"), None)
    if row is None:
        return {"status": "not-measured", "reason": "under60s band is absent"}
    return {
        "status": "measured" if row.get("groundTruthBlocks", 0) else "not-measured",
        "blocks": row.get("groundTruthBlocks", 0),
        "missedEntirely": row.get("missedEntirely", 0),
        "missRate": row.get("missRate"),
    }
