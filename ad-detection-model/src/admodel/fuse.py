"""Threshold selection and safe lexical/model interval fusion."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Iterable, Mapping

from .lexical import resolve_project_path
from .provenance import write_sidecar
from .schema import AdBlock, GoldEpisode, read_gold_ads, read_transcript
from .score import false_alarm_count, report as score_report


def _to_block(value: AdBlock | Mapping[str, Any]) -> AdBlock:
    if isinstance(value, AdBlock):
        return value
    return AdBlock(
        start=float(value.get("startSec", value.get("start"))),
        end=float(value.get("endSec", value.get("end"))),
        start_line=value.get("startLine"),
        end_line=value.get("endLine"),
        category=str(value.get("category", "")),
        advertisers=tuple(value.get("advertisers", [])),
        confidence=value.get("confidence"),
    )


def union_blocks(
    lexical_blocks: Iterable[AdBlock | Mapping[str, Any]],
    model_blocks: Iterable[AdBlock | Mapping[str, Any]],
    *,
    max_gap_sec: float = 1.0,
) -> list[AdBlock]:
    """Return the interval union; lexical intervals are never shortened."""
    all_blocks = [_to_block(value) for value in lexical_blocks] + [_to_block(value) for value in model_blocks]
    if not all_blocks:
        return []
    all_blocks.sort(key=lambda value: (value.start, value.end))
    merged: list[AdBlock] = [all_blocks[0]]
    for current in all_blocks[1:]:
        previous = merged[-1]
        if current.start <= previous.end + max_gap_sec:
            merged[-1] = AdBlock(
                start=min(previous.start, current.start),
                end=max(previous.end, current.end),
                start_line=(previous.start_line if previous.start <= current.start else current.start_line),
                end_line=(previous.end_line if previous.end >= current.end else current.end_line),
                category=previous.category or current.category,
                advertisers=tuple(dict.fromkeys(previous.advertisers + current.advertisers)),
                confidence=max(
                    value for value in (previous.confidence, current.confidence) if value is not None
                ) if previous.confidence is not None or current.confidence is not None else None,
            )
        else:
            merged.append(current)
    return merged


def fuse_episode(
    lexical_blocks: Iterable[AdBlock | Mapping[str, Any]],
    model_blocks: Iterable[AdBlock | Mapping[str, Any]],
) -> list[AdBlock]:
    return union_blocks(lexical_blocks, model_blocks, max_gap_sec=1.0)


def threshold_grid() -> tuple[float, ...]:
    return tuple(round(0.50 + i * 0.01, 2) for i in range(50))


def select_threshold_v2(curve: Iterable[Mapping[str, Any]]) -> dict[str, Any]:
    """Apply W6's precision-first, novel-recall threshold rule.

    A row is eligible only when the *fused* system has zero false-alarm
    blocks.  Among eligible rows, novel-block recall is maximized and higher
    thresholds win exact-recall ties.  There is no fallback threshold: a
    silent model is a failed v2 model.
    """
    rows = [dict(row) for row in curve]
    survivors = [row for row in rows if int(row.get("falseAlarmBlocks", 0)) == 0]
    positive = [row for row in survivors if float(row.get("novelBlockRecall", 0.0)) > 0.0]
    if not positive:
        return {
            "threshold": None,
            "failed": True,
            "reason": "no zero-false-alarm threshold has positive novel-block recall",
            "eligibleThresholds": [row.get("threshold") for row in survivors],
        }
    chosen = max(
        positive,
        key=lambda row: (
            float(row.get("novelBlockRecall", 0.0)),
            float(row.get("threshold", 0.0)),
        ),
    )
    return {
        "threshold": chosen.get("threshold"),
        "failed": False,
        "reason": "highest novel-block recall among zero-false-alarm thresholds; ties prefer higher threshold",
        "eligibleThresholds": [row.get("threshold") for row in survivors],
        "chosen": chosen,
    }


def select_threshold(
    dev_gold: Mapping[str, GoldEpisode | Iterable[AdBlock]],
    model_line_probabilities: Mapping[str, Mapping[int, float]],
    lexical_predictions: Mapping[str, Iterable[AdBlock]],
    lines_by_slug: Mapping[str, Iterable[Any]],
    *,
    merge_gap: int = 3,
    min_sec: float = 8.0,
    thresholds: Iterable[float] | None = None,
) -> dict[str, Any]:
    """Pick the smallest threshold with zero fused dev false alarms."""
    from .infer import decode_line_probabilities

    curve: list[dict[str, Any]] = []
    values = tuple(thresholds or threshold_grid())
    for threshold in values:
        false_alarms = 0
        block_misses = 0
        for slug, gold_value in dev_gold.items():
            gold_blocks = gold_value.blocks if isinstance(gold_value, GoldEpisode) or hasattr(gold_value, "blocks") else tuple(gold_value)
            model = decode_line_probabilities(
                list(lines_by_slug[slug]), model_line_probabilities[slug], threshold=threshold,
                merge_gap=merge_gap, min_sec=min_sec,
            )
            fused = fuse_episode(lexical_predictions.get(slug, []), model)
            false_alarms += false_alarm_count(gold_blocks, fused)
            from .score import block_miss_count

            block_misses += block_miss_count(gold_blocks, fused)
        curve.append({"threshold": threshold, "falseAlarmBlocks": false_alarms, "blockMisses": block_misses})
    zero = [row for row in curve if row["falseAlarmBlocks"] == 0]
    if zero:
        chosen = min(zero, key=lambda row: row["threshold"])
        flagged = False
    else:
        chosen = min(curve, key=lambda row: (row["falseAlarmBlocks"], row["threshold"]))
        flagged = True
    return {"threshold": chosen["threshold"], "curve": curve, "flaggedNoZero": flagged}


def evaluate_sets(
    gold: Mapping[str, GoldEpisode],
    lexical: Mapping[str, Iterable[AdBlock]],
    model: Mapping[str, Iterable[AdBlock]],
    *,
    duration: Mapping[str, float] | None = None,
) -> dict[str, Any]:
    fused = {slug: fuse_episode(lexical.get(slug, []), model.get(slug, [])) for slug in gold}
    return {
        "fused": score_report("fused", fused, gold, durations=duration),
        "lexical": score_report("lexical", lexical, gold, durations=duration),
        "model": score_report("model", model, gold, durations=duration),
    }


def _cli_evaluate(args: argparse.Namespace) -> None:
    root = Path(args.project_root).resolve()
    gold = read_gold_ads(root / "data" / "ground_truth" / "ads.json")
    # The CLI is intentionally conservative: it can score an existing model
    # prediction JSON without silently inventing model outputs.
    predictions = json.loads(Path(args.predictions).read_text(encoding="utf-8")) if args.predictions else {}
    model = {
        slug: [_to_block(value) for value in values]
        for slug, values in predictions.items()
    }
    lexical = {}
    from .lexical import load_stored

    baseline = root / "data" / "analysis" / "lexical_baseline.json"
    if baseline.exists():
        lexical = load_stored(baseline)
    result = evaluate_sets(gold, lexical, model)
    output = root / "reports" / "004-final-eval.json"
    output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(output, root, {"predictions": args.predictions})
    print(json.dumps(result, indent=2))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    evaluate = sub.add_parser("evaluate")
    evaluate.add_argument("--project-root", default=".")
    evaluate.add_argument("--predictions")
    args = parser.parse_args()
    if args.command == "evaluate":
        _cli_evaluate(args)


if __name__ == "__main__":
    main()
