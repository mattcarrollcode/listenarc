#!/usr/bin/env python3
"""Replay the frozen v2 predictions and measure W0 hysteresis.

This is the committed replay for ``plans/AD-DETECTION-ENGINE.md`` W6b.  It
deliberately keeps the frozen v2 report as an input for the baseline instead
of re-running an evolving model.  The W0 column is optional model inference
from a checkpoint and uses the same tokenizer/windowing implementation as the
v2 evaluation harness.

Examples (from the repository root)::

    # Reproduce the §1.3 table without loading a model.
    python3 benchmarks/scripts/replay_ad_engine.py \
      --output benchmarks/data/analysis/ad_engine_w0_replay.json

    # Add W0 enter=0.96/stay=0.50 inference (CPU is deterministic).
    ad-detection-model/.venv/bin/python \
      benchmarks/scripts/replay_ad_engine.py \
      --checkpoint ad-detection-model/models/minilm-aug-v2 \
      --device cpu \
      --output benchmarks/data/analysis/ad_engine_w0_replay.json

The output contains interval metrics for the fused (playback) predictions and
the model-only predictions used for novel-block recall.  A future W5 replay
can be supplied with ``--w5-predictions`` without changing the scoring code.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence


SCRIPT_DIR = Path(__file__).resolve().parent
REPOSITORY_ROOT = SCRIPT_DIR.parents[1]
MODEL_ROOT = REPOSITORY_ROOT / "ad-detection-model"
MODEL_SRC = MODEL_ROOT / "src"

DEFAULT_REPORT = MODEL_ROOT / "reports" / "015-final-eval-v2.json"
DEFAULT_LABELS = MODEL_ROOT / "data" / "manifests" / "labels-v2.json"
DEFAULT_MANIFEST = MODEL_ROOT / "data" / "manifests" / "episodes.json"
DEFAULT_SPLITS = MODEL_ROOT / "data" / "manifests" / "splits-v2.json"
DEFAULT_NOVELTY = MODEL_ROOT / "data" / "manifests" / "novelty-v2.json"
DEFAULT_LEXICAL = REPOSITORY_ROOT / "benchmarks" / "data" / "analysis" / "top100_lexical.json"
DEFAULT_CHECKPOINT = MODEL_ROOT / "models" / "minilm-aug-v2"

# These are the policy's duration-bin upper edges.  The final bin catches all
# durations >= the preceding edge; keeping the edges here as data makes the
# histogram output auditable and easy to copy into the Swift policy resource.
DEFAULT_DURATION_BINS = (4.0, 8.0, 15.0, 25.0, 40.0, 60.0, 90.0,
                         150.0, 250.0, 400.0, 700.0, 1300.0)


def _read_json(path: Path) -> Any:
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def _number(value: Any, *, context: str) -> float:
    try:
        result = float(value)
    except (TypeError, ValueError) as exc:
        raise ValueError(f"{context}: expected a number") from exc
    if not math.isfinite(result):
        raise ValueError(f"{context}: expected a finite number")
    return result


def _block(raw: Mapping[str, Any]) -> dict[str, Any]:
    """Normalize report/lexical/label blocks to a tiny interval mapping."""

    start = _number(raw.get("startSec", raw.get("start")), context="block.start")
    end = _number(raw.get("endSec", raw.get("end")), context="block.end")
    if end < start:
        raise ValueError(f"block end {end} precedes start {start}")
    result: dict[str, Any] = {"startSec": start, "endSec": end}
    for source, target in (("startLine", "startLine"), ("endLine", "endLine"),
                           ("category", "category")):
        if raw.get(source) is not None:
            result[target] = raw[source]
    return result


def _blocks_for_episode(raw: Any) -> list[dict[str, Any]]:
    if not isinstance(raw, list):
        raise ValueError("prediction blocks must be a list")
    return [_block(value) for value in raw if isinstance(value, Mapping)]


def load_prediction_map(path: Path, key: str | None = None) -> dict[str, list[dict[str, Any]]]:
    """Load either a direct slug map or an evaluation report selector.

    A report has ``chosen`` containing ``fusedBlocks`` and ``modelBlocks``;
    callers may pass ``--prediction-key`` to select either.  A direct JSON map
    is useful for W5 and for small deterministic tests.
    """

    payload = _read_json(path)
    if not isinstance(payload, Mapping):
        raise ValueError(f"{path}: expected a JSON object")
    if isinstance(payload.get("chosen"), Mapping):
        payload = payload["chosen"]
    if key:
        selected = payload.get(key)
        if not isinstance(selected, Mapping):
            raise ValueError(f"{path}: prediction key {key!r} is missing or not an object")
        payload = selected
    elif isinstance(payload.get("fusedBlocks"), Mapping):
        payload = payload["fusedBlocks"]

    result: dict[str, list[dict[str, Any]]] = {}
    for slug, values in payload.items():
        if isinstance(values, list):
            result[str(slug)] = _blocks_for_episode(values)
    return result


def load_dev_inputs(
    *, labels_path: Path = DEFAULT_LABELS,
    manifest_path: Path = DEFAULT_MANIFEST,
    splits_path: Path = DEFAULT_SPLITS,
) -> tuple[list[str], dict[str, list[dict[str, Any]]], dict[str, float]]:
    """Return deterministic dev slugs, labels, and measured episode durations."""

    labels_payload = _read_json(labels_path)
    manifest_payload = _read_json(manifest_path)
    if not isinstance(labels_payload, list) or not isinstance(manifest_payload, list):
        raise ValueError("labels and episode manifest must be JSON lists")
    labels = {
        str(row["slug"]): _blocks_for_episode(row.get("blocks", []))
        for row in labels_payload
        if isinstance(row, Mapping) and row.get("slug")
    }
    manifest = {
        str(row["slug"]): row
        for row in manifest_payload
        if isinstance(row, Mapping) and row.get("slug")
    }
    # The report's evaluation set is the dev show list from splits-v2.  Prefer
    # the explicit split field when present, but enforce the split manifest as
    # a guard against accidentally scoring the 99-episode train corpus.
    splits_payload = _read_json(splits_path)
    dev_shows = set(splits_payload.get("dev", [])) if isinstance(splits_payload, Mapping) else set()
    slugs = sorted(
        slug for slug, row in manifest.items()
        if row.get("split") == "dev"
        and (not dev_shows or row.get("show") in dev_shows)
    )
    missing = [slug for slug in slugs if slug not in labels]
    if missing:
        raise ValueError(f"labels are missing dev episodes: {', '.join(missing)}")
    durations = {
        slug: _number(manifest[slug].get("durationSec"), context=f"{slug}.durationSec")
        for slug in slugs
    }
    return slugs, {slug: labels[slug] for slug in slugs}, durations


def load_lexical_map(path: Path, slugs: Iterable[str]) -> dict[str, list[dict[str, Any]]]:
    payload = _read_json(path)
    if not isinstance(payload, Mapping):
        raise ValueError(f"{path}: expected lexical slug map")
    return {
        slug: _blocks_for_episode(payload.get(slug, {}).get("ads", []))
        if isinstance(payload.get(slug), Mapping)
        else []
        for slug in slugs
    }


def _overlap(a: Mapping[str, Any], b: Mapping[str, Any]) -> float:
    return max(
        0.0,
        min(float(a["endSec"]), float(b["endSec"]))
        - max(float(a["startSec"]), float(b["startSec"])),
    )


def _union_length(intervals: Iterable[tuple[float, float]]) -> float:
    ordered = sorted((start, end) for start, end in intervals if end > start)
    if not ordered:
        return 0.0
    start, end = ordered[0]
    total = 0.0
    for next_start, next_end in ordered[1:]:
        if next_start <= end:
            end = max(end, next_end)
        else:
            total += end - start
            start, end = next_start, next_end
    return total + end - start


def covered_seconds(gold: Mapping[str, Any], predictions: Iterable[Mapping[str, Any]]) -> float:
    """Union overlap, so duplicate predictions never count twice."""

    intervals = (
        (max(float(gold["startSec"]), float(prediction["startSec"])),
         min(float(gold["endSec"]), float(prediction["endSec"])))
        for prediction in predictions
        if _overlap(gold, prediction) > 0.0
    )
    return min(float(gold["endSec"]) - float(gold["startSec"]), _union_length(intervals))


def _novel_flags(path: Path) -> dict[tuple[str, int], bool]:
    payload = _read_json(path)
    if not isinstance(payload, Mapping):
        raise ValueError(f"{path}: expected novelty object")
    flags: dict[tuple[str, int], bool] = {}
    for episode in payload.get("episodes", []):
        if not isinstance(episode, Mapping):
            continue
        slug = str(episode.get("slug", ""))
        for block in episode.get("blocks", []):
            if isinstance(block, Mapping) and block.get("blockIndex") is not None:
                flags[(slug, int(block["blockIndex"]))] = bool(block.get("novel"))
    return flags


def _score_report(
    name: str,
    predictions: Mapping[str, Sequence[Mapping[str, Any]]],
    gold: Mapping[str, Sequence[Mapping[str, Any]]],
    durations: Mapping[str, float],
) -> dict[str, Any]:
    """Use the canonical score.py implementation for CPR/false alarms."""

    if str(MODEL_SRC) not in sys.path:
        sys.path.insert(0, str(MODEL_SRC))
    from admodel.schema import AdBlock, GoldEpisode
    from admodel.score import report

    converted_gold = {
        slug: GoldEpisode(
            slug,
            durations[slug],
            tuple(AdBlock(float(block["startSec"]), float(block["endSec"])) for block in values),
        )
        for slug, values in gold.items()
    }
    converted_predictions = {
        slug: [AdBlock(float(block["startSec"]), float(block["endSec"])) for block in values]
        for slug, values in predictions.items()
    }
    return report(name, converted_predictions, converted_gold, durations=durations)


def duration_bands(
    gold: Mapping[str, Sequence[Mapping[str, Any]]],
    predictions: Mapping[str, Sequence[Mapping[str, Any]]],
) -> list[dict[str, Any]]:
    """Compute the §1.3 table, including the >5 minute diagnostic row."""

    bands = (
        ("under60s", 0.0, 60.0),
        ("60to120s", 60.0, 120.0),
        ("120to300s", 120.0, 300.0),
        ("over300s", 300.0, math.inf),
    )
    result: list[dict[str, Any]] = []
    for name, lower, upper in bands:
        values: list[dict[str, float]] = []
        for slug, blocks in gold.items():
            for block in blocks:
                duration = float(block["endSec"]) - float(block["startSec"])
                if not lower <= duration < upper:
                    continue
                overlaps = [candidate for candidate in predictions.get(slug, ())
                             if _overlap(block, candidate) > 0.0]
                covered = covered_seconds(block, overlaps)
                values.append({
                    "duration": duration,
                    "predictedBlocks": float(len(overlaps)),
                    "coverage": covered / duration if duration > 0.0 else 0.0,
                    "coveredSeconds": covered,
                })
        count = len(values)
        total_duration = sum(value["duration"] for value in values)
        result.append({
            "band": name,
            "lowerSecondsInclusive": lower,
            "upperSecondsExclusive": None if math.isinf(upper) else upper,
            "groundTruthBlocks": count,
            "averagePredictedBlocks": (
                sum(value["predictedBlocks"] for value in values) / count if count else 0.0
            ),
            "coverage": (
                sum(value["coverage"] for value in values) / count if count else 0.0
            ),
            "missedEntirely": sum(value["coveredSeconds"] <= 1e-9 for value in values),
            "missRate": (
                sum(value["coveredSeconds"] <= 1e-9 for value in values) / count
                if count else 0.0
            ),
            "splitBlocks": sum(value["predictedBlocks"] >= 2 for value in values),
            "groundTruthSeconds": total_duration,
            "coveredSeconds": sum(value["coveredSeconds"] for value in values),
        })
    return result


def fragmentation(
    gold: Mapping[str, Sequence[Mapping[str, Any]]],
    predictions: Mapping[str, Sequence[Mapping[str, Any]]],
) -> dict[str, Any]:
    rows: list[dict[str, Any]] = []
    total_ad_seconds = 0.0
    total_covered_seconds = 0.0
    for slug, blocks in gold.items():
        for index, block in enumerate(blocks):
            duration = float(block["endSec"]) - float(block["startSec"])
            candidates = [value for value in predictions.get(slug, ()) if _overlap(block, value) > 0.0]
            covered = covered_seconds(block, candidates)
            total_ad_seconds += duration
            total_covered_seconds += covered
            if len(candidates) >= 2:
                rows.append({
                    "slug": slug,
                    "blockIndex": index,
                    "durationSeconds": duration,
                    "predictedBlockCount": len(candidates),
                    "coveredSeconds": covered,
                    "lostSeconds": duration - covered,
                })
    split_seconds = sum(row["durationSeconds"] for row in rows)
    lost_seconds = sum(row["lostSeconds"] for row in rows)
    unskipped = total_ad_seconds - total_covered_seconds
    return {
        "splitBlockCount": len(rows),
        "groundTruthBlockCount": sum(len(values) for values in gold.values()),
        "splitGroundTruthSeconds": split_seconds,
        "splitCoveredSeconds": sum(row["coveredSeconds"] for row in rows),
        "adSecondsLostToFragmentation": lost_seconds,
        "fractionOfUnskippedAdSeconds": lost_seconds / unskipped if unskipped > 0 else 0.0,
        "totalAdSeconds": total_ad_seconds,
        "coveredAdSeconds": total_covered_seconds,
        "unskippedAdSeconds": unskipped,
        "splitBlocks": rows,
    }


def novel_recall(
    gold: Mapping[str, Sequence[Mapping[str, Any]]],
    predictions: Mapping[str, Sequence[Mapping[str, Any]]],
    novelty: Mapping[tuple[str, int], bool],
) -> dict[str, Any]:
    total = detected = 0
    for slug, blocks in gold.items():
        for index, block in enumerate(blocks):
            if not novelty.get((slug, index), False):
                continue
            total += 1
            duration = float(block["endSec"]) - float(block["startSec"])
            if duration > 0 and covered_seconds(block, predictions.get(slug, ())) >= 0.5 * duration:
                detected += 1
    return {
        "novelBlocks": total,
        "novelBlocksDetected": detected,
        "novelBlockRecall": detected / total if total else 0.0,
    }


def summarize_variant(
    name: str,
    *,
    playback_predictions: Mapping[str, Sequence[Mapping[str, Any]]],
    novelty_predictions: Mapping[str, Sequence[Mapping[str, Any]]] | None,
    slugs: Sequence[str],
    gold: Mapping[str, Sequence[Mapping[str, Any]]],
    durations: Mapping[str, float],
    novelty: Mapping[tuple[str, int], bool],
) -> dict[str, Any]:
    del slugs  # Kept in the signature to make call sites explicit and testable.
    score = _score_report(name, playback_predictions, gold, durations)
    novelty_score = novel_recall(
        gold,
        novelty_predictions if novelty_predictions is not None else playback_predictions,
        novelty,
    )
    return {
        "status": "scored",
        "score": score,
        "novel": novelty_score,
        "durationBands": duration_bands(gold, playback_predictions),
        "fragmentation": fragmentation(gold, playback_predictions),
        "playbackPredictions": {
            slug: list(values) for slug, values in playback_predictions.items()
        },
        "noveltyPredictions": {
            slug: list(values) for slug, values in
            (novelty_predictions if novelty_predictions is not None else playback_predictions).items()
        },
    }


def hysteresis_line_indices(
    probabilities: Sequence[float], *, enter_threshold: float = 0.96,
    stay_threshold: float = 0.50,
) -> list[int]:
    """Return line indices selected by the W0 enter/stay state machine."""

    if not 0.0 <= stay_threshold <= enter_threshold <= 1.0:
        raise ValueError("expected 0 <= stay_threshold <= enter_threshold <= 1")
    active = False
    selected: list[int] = []
    for index, value in enumerate(probabilities):
        probability = float(value)
        if not math.isfinite(probability):
            probability = 0.0
        if active:
            if probability >= stay_threshold:
                selected.append(index)
            else:
                active = False
        elif probability >= enter_threshold:
            active = True
            selected.append(index)
    return selected


def _merge_line_indices(indices: Iterable[int], merge_gap: int) -> list[tuple[int, int]]:
    values = sorted(set(int(value) for value in indices))
    if not values:
        return []
    runs: list[list[int]] = [[values[0], values[0]]]
    for value in values[1:]:
        if value - runs[-1][1] - 1 <= merge_gap:
            runs[-1][1] = value
        else:
            runs.append([value, value])
    return [(start, end) for start, end in runs]


def decode_hysteresis(
    lines: Sequence[Any], probabilities: Sequence[float], *, enter_threshold: float = 0.96,
    stay_threshold: float = 0.50, merge_gap: int = 3, min_seconds: float = 8.0,
) -> list[dict[str, Any]]:
    """Decode W0 probabilities with the frozen v2 merge/min-duration rules."""

    selected = hysteresis_line_indices(
        probabilities, enter_threshold=enter_threshold, stay_threshold=stay_threshold)
    blocks: list[dict[str, Any]] = []
    for start_index, end_index in _merge_line_indices(selected, merge_gap):
        if start_index >= len(lines):
            continue
        end_index = min(end_index, len(lines) - 1)
        start = lines[start_index]
        end = lines[end_index]
        start_time = float(start.start)
        end_time = float(end.end)
        if end_time - start_time < min_seconds:
            continue
        blocks.append({
            "startSec": start_time,
            "endSec": end_time,
            "startLine": int(start.index),
            "endLine": int(end.index),
            "category": "model",
        })
    return blocks


def infer_hysteresis(
    *, root: Path, checkpoint: Path, slugs: Sequence[str], manifest: Mapping[str, Mapping[str, Any]],
    manifest_path: Path,
    device: str, enter_threshold: float, stay_threshold: float, merge_gap: int,
    min_seconds: float,
) -> tuple[dict[str, list[dict[str, Any]]], dict[str, list[dict[str, Any]]]]:
    """Run one checkpoint pass and return model blocks + frozen transcripts."""

    if str(MODEL_SRC) not in sys.path:
        sys.path.insert(0, str(MODEL_SRC))
    from admodel.infer import load_tokenizer_and_model, predict_windows
    from admodel.schema import read_transcript

    tokenizer, model = load_tokenizer_and_model(checkpoint, device=device)
    predictions: dict[str, list[dict[str, Any]]] = {}
    lines_by_slug: dict[str, list[Any]] = {}
    for slug in slugs:
        # episode manifest paths are authored relative to the model project
        # root (for example ``../benchmarks/...``), not its manifests folder.
        transcript_path = (manifest_path.parents[2] / str(manifest[slug]["transcript"])).resolve()
        transcript = read_transcript(transcript_path, slug)
        lines = list(transcript.lines)
        _, values = predict_windows(
            lines, tokenizer, model, max_tokens=512, stride=256, device=device)
        probabilities = [float(values.get(index, 0.0)) for index in range(len(lines))]
        predictions[slug] = decode_hysteresis(
            lines,
            probabilities,
            enter_threshold=enter_threshold,
            stay_threshold=stay_threshold,
            merge_gap=merge_gap,
            min_seconds=min_seconds,
        )
        lines_by_slug[slug] = lines
    return predictions, lines_by_slug


def fit_duration_histogram(
    labels_path: Path = DEFAULT_LABELS,
    *,
    bins: Sequence[float] = DEFAULT_DURATION_BINS,
    laplace_alpha: float = 1.0,
) -> dict[str, Any]:
    """Fit upper-edge bins with add-alpha/Laplace smoothing.

    The resulting ``logMass`` values are natural logarithms of normalized
    masses.  A zero-count bin receives ``alpha / (N + alpha * B)``; this is the
    explicit non-zero floor used by the policy's semi-CRF duration potential.
    """

    if not bins or any(not math.isfinite(edge) or edge <= 0 for edge in bins):
        raise ValueError("duration bins must be finite and positive")
    if any(right <= left for left, right in zip(bins, bins[1:])):
        raise ValueError("duration bins must be strictly increasing")
    if not math.isfinite(laplace_alpha) or laplace_alpha <= 0:
        raise ValueError("Laplace alpha must be finite and positive")
    payload = _read_json(labels_path)
    if not isinstance(payload, list):
        raise ValueError(f"{labels_path}: expected labels list")
    durations = [
        _number(block.get("endSec"), context="label.endSec")
        - _number(block.get("startSec"), context="label.startSec")
        for row in payload if isinstance(row, Mapping)
        for block in row.get("blocks", []) if isinstance(row.get("blocks", []), list)
        if isinstance(block, Mapping)
    ]
    counts = [0 for _ in bins]
    for duration in durations:
        index = next((i for i, edge in enumerate(bins) if duration < edge), len(bins) - 1)
        counts[index] += 1
    smoothed = [count + laplace_alpha for count in counts]
    denominator = sum(smoothed)
    masses = [value / denominator for value in smoothed]
    floor = laplace_alpha / denominator
    return {
        "source": str(labels_path),
        "binSemantics": "duration < edge; final bin catches durations >= preceding edge",
        "blockCount": len(durations),
        "durationBinsSeconds": [float(value) for value in bins],
        "rawCounts": counts,
        "laplaceAlpha": laplace_alpha,
        "smoothedCounts": smoothed,
        "normalizer": denominator,
        "floorMass": floor,
        "durationLogMass": [math.log(value) for value in masses],
        "durationMass": masses,
    }


def run(args: argparse.Namespace) -> dict[str, Any]:
    root = Path(args.project_root).resolve()
    report_path = (root / args.report).resolve() if not Path(args.report).is_absolute() else Path(args.report)
    labels_path = (root / args.labels).resolve() if not Path(args.labels).is_absolute() else Path(args.labels)
    manifest_path = (root / args.manifest).resolve() if not Path(args.manifest).is_absolute() else Path(args.manifest)
    splits_path = (root / args.splits).resolve() if not Path(args.splits).is_absolute() else Path(args.splits)
    novelty_path = (root / args.novelty).resolve() if not Path(args.novelty).is_absolute() else Path(args.novelty)
    lexical_path = (root / args.lexical).resolve() if not Path(args.lexical).is_absolute() else Path(args.lexical)

    slugs, gold, durations = load_dev_inputs(
        labels_path=labels_path, manifest_path=manifest_path, splits_path=splits_path)
    report_payload = _read_json(report_path)
    if not isinstance(report_payload, Mapping):
        raise ValueError(f"{report_path}: expected v2 report object")
    chosen = report_payload.get("chosen")
    if not isinstance(chosen, Mapping):
        raise ValueError(f"{report_path}: missing chosen report")

    # The table in §1.3 uses fused blocks.  Novel recall intentionally uses
    # model-only blocks, matching report 015's 0.62 definition.
    shipped_fused = {
        slug: _blocks_for_episode(chosen.get("fusedBlocks", {}).get(slug, []))
        for slug in slugs
    }
    shipped_model = {
        slug: _blocks_for_episode(chosen.get("modelBlocks", {}).get(slug, []))
        for slug in slugs
    }
    lexical = load_lexical_map(lexical_path, slugs)
    novelty = _novel_flags(novelty_path)

    variants: dict[str, Any] = {
        "lexical-only": summarize_variant(
            "lexical-only", playback_predictions=lexical, novelty_predictions={},
            slugs=slugs, gold=gold, durations=durations, novelty=novelty),
        "v2-union": summarize_variant(
            "v2-union", playback_predictions=shipped_fused, novelty_predictions=shipped_model,
            slugs=slugs, gold=gold, durations=durations, novelty=novelty),
    }

    w0_predictions: dict[str, list[dict[str, Any]]] | None = None
    if args.probabilities:
        probability_path = (root / args.probabilities).resolve() if not Path(args.probabilities).is_absolute() else Path(args.probabilities)
        probability_payload = _read_json(probability_path)
        if not isinstance(probability_payload, Mapping):
            raise ValueError(f"{probability_path}: expected slug probability map")
        # A probability cache is a mapping slug -> array or slug -> {index: p}.
        w0_model: dict[str, list[dict[str, Any]]] = {}
        if str(MODEL_SRC) not in sys.path:
            sys.path.insert(0, str(MODEL_SRC))
        from admodel.schema import read_transcript
        for slug in slugs:
            transcript = read_transcript((manifest_path.parents[2] / str(next(
                row["transcript"] for row in _read_json(manifest_path) if row.get("slug") == slug
            ))).resolve(), slug)
            raw = probability_payload.get(slug, [])
            if isinstance(raw, Mapping):
                values = [float(raw.get(str(i), raw.get(i, 0.0))) for i in range(len(transcript.lines))]
            elif isinstance(raw, list):
                values = [float(value) for value in raw]
            else:
                raise ValueError(f"{probability_path}: {slug} probabilities must be array/object")
            w0_model[slug] = decode_hysteresis(
                list(transcript.lines), values,
                enter_threshold=args.enter_threshold, stay_threshold=args.stay_threshold,
                merge_gap=args.merge_gap, min_seconds=args.min_seconds)
        w0_predictions = w0_model
    elif args.checkpoint:
        checkpoint = Path(args.checkpoint)
        if not checkpoint.is_absolute():
            checkpoint = (root / checkpoint).resolve()
        manifest_rows = {
            str(row["slug"]): row for row in _read_json(manifest_path)
            if isinstance(row, Mapping) and row.get("slug")
        }
        w0_predictions, _ = infer_hysteresis(
            root=root, checkpoint=checkpoint, slugs=slugs, manifest=manifest_rows,
            manifest_path=manifest_path,
            device=args.device, enter_threshold=args.enter_threshold,
            stay_threshold=args.stay_threshold, merge_gap=args.merge_gap,
            min_seconds=args.min_seconds)

    if w0_predictions is not None:
        if str(MODEL_SRC) not in sys.path:
            sys.path.insert(0, str(MODEL_SRC))
        from admodel.fuse import fuse_episode
        w0_fused = {
            slug: [
                {"startSec": float(block.start), "endSec": float(block.end),
                 "startLine": block.start_line, "endLine": block.end_line,
                 "category": block.category}
                for block in fuse_episode(
                    [_as_admodel_block(value) for value in lexical[slug]],
                    [_as_admodel_block(value) for value in w0_predictions[slug]],
                )
            ]
            for slug in slugs
        }
        variants["w0-hysteresis"] = summarize_variant(
            "w0-hysteresis", playback_predictions=w0_fused,
            novelty_predictions=w0_predictions, slugs=slugs, gold=gold,
            durations=durations, novelty=novelty)

    if args.w5_predictions:
        w5_path = Path(args.w5_predictions)
        if not w5_path.is_absolute():
            w5_path = (root / w5_path).resolve()
        w5_map = load_prediction_map(w5_path, args.w5_prediction_key)
        w5_playback = {slug: w5_map.get(slug, []) for slug in slugs}
        if args.w5_novelty_predictions:
            w5_novelty_path = Path(args.w5_novelty_predictions)
            if not w5_novelty_path.is_absolute():
                w5_novelty_path = (root / w5_novelty_path).resolve()
            w5_novelty_map = load_prediction_map(w5_novelty_path)
            w5_novelty = {slug: w5_novelty_map.get(slug, []) for slug in slugs}
        else:
            w5_novelty = w5_playback
        variants["engine-v1"] = summarize_variant(
            "engine-v1", playback_predictions=w5_playback,
            novelty_predictions=w5_novelty, slugs=slugs, gold=gold,
            durations=durations, novelty=novelty)
    else:
        variants["engine-v1"] = {"status": "not-run", "reason": "no W5/engine predictions supplied"}

    alternate_labels = labels_path.with_name("labels-v2-attempt2.json")
    histogram = fit_duration_histogram(labels_path)
    if alternate_labels.exists() and alternate_labels != labels_path:
        alternate_payload = _read_json(alternate_labels)
        histogram["alternateManifest"] = str(alternate_labels)
        histogram["alternateBlockCount"] = sum(
            len(row.get("blocks", [])) for row in alternate_payload
            if isinstance(row, Mapping) and isinstance(row.get("blocks", []), list)
        )
        histogram["alternateManifestNote"] = (
            "Not used: labels-v2-attempt2 is an earlier 651-block annotation; "
            "labels-v2.json is the authoritative 334-block manifest for this replay."
        )

    comparisons: dict[str, Any] = {}
    w0_variant = variants.get("w0-hysteresis")
    v2_variant = variants.get("v2-union")
    if isinstance(w0_variant, Mapping) and isinstance(v2_variant, Mapping):
        w0_fragmentation = w0_variant.get("fragmentation", {})
        v2_fragmentation = v2_variant.get("fragmentation", {})
        w0_score = w0_variant.get("score", {})
        v2_score = v2_variant.get("score", {})
        w0_novel = w0_variant.get("novel", {})
        v2_novel = v2_variant.get("novel", {})
        baseline_lost = float(v2_fragmentation.get("adSecondsLostToFragmentation", 0.0))
        w0_lost = float(w0_fragmentation.get("adSecondsLostToFragmentation", 0.0))
        comparisons["w0VsV2Union"] = {
            "recoveredAdSeconds": baseline_lost - w0_lost,
            "baselineFragmentationLossSeconds": baseline_lost,
            "w0FragmentationLossSeconds": w0_lost,
            "splitBlockDelta": int(w0_fragmentation.get("splitBlockCount", 0))
            - int(v2_fragmentation.get("splitBlockCount", 0)),
            "falseAlarmBlockDelta": int(w0_score.get("falseAlarmBlocks", 0))
            - int(v2_score.get("falseAlarmBlocks", 0)),
            "cprDelta": float(w0_score.get("contentPreservationRate", 0.0))
            - float(v2_score.get("contentPreservationRate", 0.0)),
            "novelRecallDelta": float(w0_novel.get("novelBlockRecall", 0.0))
            - float(v2_novel.get("novelBlockRecall", 0.0)),
            "interpretation": (
                "positive recoveredAdSeconds means W0 reduces split-block loss; "
                "this is not total ad recall or a shipping decision"
            ),
        }

    return {
        "schemaVersion": 1,
        "stage": "AD-DETECTION-ENGINE W6b / W0 replay",
        "definition": {
            "coverage": "union overlap seconds / ground-truth block duration",
            "missedEntirely": "zero overlap (not the 50% block-miss score rule)",
            "split": "at least two predicted intervals with positive overlap",
            "novelRecall": "at least 50% temporal coverage of each novel label block",
        },
        "inputs": {
            "report": str(report_path),
            "labels": str(labels_path),
            "manifest": str(manifest_path),
            "splits": str(splits_path),
            "lexical": str(lexical_path),
            "novelty": str(novelty_path),
            "devEpisodes": len(slugs),
            "devGroundTruthBlocks": sum(len(values) for values in gold.values()),
            "checkpoint": str(args.checkpoint) if args.checkpoint else None,
            "device": args.device if args.checkpoint else None,
        },
        "variants": variants,
        "comparisons": comparisons,
        "durationHistogram": histogram,
    }


def _as_admodel_block(value: Mapping[str, Any]):
    if str(MODEL_SRC) not in sys.path:
        sys.path.insert(0, str(MODEL_SRC))
    from admodel.schema import AdBlock
    return AdBlock(
        float(value["startSec"]), float(value["endSec"]),
        start_line=value.get("startLine"), end_line=value.get("endLine"),
        category=str(value.get("category", "")),
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=str(REPOSITORY_ROOT))
    parser.add_argument("--report", default=str(DEFAULT_REPORT))
    parser.add_argument("--labels", default=str(DEFAULT_LABELS))
    parser.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    parser.add_argument("--splits", default=str(DEFAULT_SPLITS))
    parser.add_argument("--novelty", default=str(DEFAULT_NOVELTY))
    parser.add_argument("--lexical", default=str(DEFAULT_LEXICAL))
    parser.add_argument("--checkpoint", help="Run W0 inference from this HF checkpoint")
    parser.add_argument("--probabilities", help="Use a precomputed slug -> line probability JSON map")
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default="cpu")
    parser.add_argument("--enter-threshold", type=float, default=0.96)
    parser.add_argument("--stay-threshold", type=float, default=0.50)
    parser.add_argument("--merge-gap", type=int, default=3)
    parser.add_argument("--min-seconds", type=float, default=8.0)
    parser.add_argument("--w5-predictions", help="Optional engine/W5 prediction JSON")
    parser.add_argument("--w5-prediction-key", default=None)
    parser.add_argument(
        "--w5-novelty-predictions",
        help="Optional model-only W5 predictions for the novelty metric",
    )
    parser.add_argument("--output", help="Write JSON output instead of stdout")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    payload = run(args)
    encoded = json.dumps(payload, indent=2, sort_keys=True) + "\n"
    if args.output:
        output = Path(args.output)
        if not output.is_absolute():
            output = (Path(args.project_root).resolve() / output).resolve()
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(encoded, encoding="utf-8")
        print(output)
    else:
        print(encoded, end="")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
