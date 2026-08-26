"""Ad scoring harness, ported from ``benchmarks/scripts/score.py``.

The second-level mask and block-level rules intentionally retain the reference
constants and formulas. The only addition is block-miss rate.
"""

from __future__ import annotations

import json
import argparse
from pathlib import Path
from typing import Any, Iterable, Mapping

from .schema import AdBlock, GoldEpisode, read_gold_ads

COVER = 0.5
RES = 0.1


def _pair(value: AdBlock | Mapping[str, Any] | tuple[float, float] | list[float]) -> tuple[float, float]:
    if isinstance(value, AdBlock):
        return value.start, value.end
    if isinstance(value, Mapping):
        if "startSec" in value:
            return float(value["startSec"]), float(value["endSec"])
        return float(value["start"]), float(value["end"])
    return float(value[0]), float(value[1])


def mask(spans: Iterable[AdBlock | Mapping[str, Any] | tuple[float, float]], dur: float) -> bytearray:
    n = int(dur / RES) + 1
    result = bytearray(n)
    for value in spans:
        start, end = _pair(value)
        a = max(0, int(start / RES))
        b = min(n, int(end / RES))
        for index in range(a, b):
            result[index] = 1
    return result


def overlap_sec(a: AdBlock | tuple[float, float], b: AdBlock | tuple[float, float]) -> float:
    aa = _pair(a)
    bb = _pair(b)
    return max(0.0, min(aa[1], bb[1]) - max(aa[0], bb[0]))


def block_miss_count(
    gt_spans: Iterable[AdBlock | Mapping[str, Any] | tuple[float, float]],
    pred_spans: Iterable[AdBlock | Mapping[str, Any] | tuple[float, float]],
) -> int:
    gt = list(gt_spans)
    pred = list(pred_spans)
    return sum(
        1
        for gold in gt
        if sum(overlap_sec(gold, prediction) for prediction in pred) < COVER * (_pair(gold)[1] - _pair(gold)[0])
    )


def false_alarm_count(
    gt_spans: Iterable[AdBlock | Mapping[str, Any] | tuple[float, float]],
    pred_spans: Iterable[AdBlock | Mapping[str, Any] | tuple[float, float]],
) -> int:
    gt = list(gt_spans)
    return sum(
        1
        for prediction in pred_spans
        if sum(overlap_sec(prediction, gold) for gold in gt) < COVER * (_pair(prediction)[1] - _pair(prediction)[0])
    )


def score_episode(
    gt_spans: Iterable[AdBlock | Mapping[str, Any] | tuple[float, float]],
    pred_spans: Iterable[AdBlock | Mapping[str, Any] | tuple[float, float]],
    dur: float,
) -> dict[str, Any]:
    gt = list(gt_spans)
    pred = list(pred_spans)
    g, p = mask(gt, dur), mask(pred, dur)
    tp = fp = fn = 0
    for index in range(len(g)):
        if g[index] and p[index]:
            tp += 1
        elif p[index]:
            fp += 1
        elif g[index]:
            fn += 1
    tp, fp, fn = tp * RES, fp * RES, fn * RES
    non_ad = dur - sum(_pair(value)[1] - _pair(value)[0] for value in gt)
    ad_total = sum(_pair(value)[1] - _pair(value)[0] for value in gt)

    detected, boundary = 0, []
    for gold in gt:
        cov = sum(overlap_sec(gold, prediction) for prediction in pred)
        if cov >= COVER * (_pair(gold)[1] - _pair(gold)[0]):
            detected += 1
            best = max(pred, key=lambda prediction: overlap_sec(gold, prediction))
            boundary.append((_pair(best)[0] - _pair(gold)[0], _pair(best)[1] - _pair(gold)[1]))
    false_alarms = false_alarm_count(gt, pred)
    return {
        "tpSec": round(tp, 1),
        "fpSec": round(fp, 1),
        "fnSec": round(fn, 1),
        "precisionSec": round(tp / (tp + fp), 4) if tp + fp else None,
        "recallSec": round(tp / (tp + fn), 4) if tp + fn else 0.0,
        "contentPreservationRate": round(1 - fp / non_ad, 4) if non_ad else None,
        "contentWronglySkippedSec": round(fp, 1),
        "adRemovalRate": round(tp / ad_total, 4) if ad_total else None,
        "gtBlocks": len(gt),
        "predBlocks": len(pred),
        "blocksDetected": detected,
        "falseAlarmBlocks": false_alarms,
        "blockMisses": len(gt) - detected,
        "blockMissRate": round((len(gt) - detected) / len(gt), 4) if gt else 0.0,
        "boundaryStartErrs": [round(value[0], 1) for value in boundary],
        "boundaryEndErrs": [round(value[1], 1) for value in boundary],
    }


def _episode_blocks(value: GoldEpisode | Iterable[AdBlock] | Mapping[str, Any]) -> tuple[AdBlock, ...]:
    if isinstance(value, GoldEpisode):
        return value.blocks
    if isinstance(value, Mapping):
        raw = value.get("blocks", value.get("ads", []))
        return tuple(
            item if isinstance(item, AdBlock) else AdBlock(
                start=float(item.get("startSec", item.get("start"))),
                end=float(item.get("endSec", item.get("end"))),
                start_line=item.get("startLine"),
                end_line=item.get("endLine"),
            )
            for item in raw
        )
    return tuple(value)


def report(
    name: str,
    per_slug_preds: Mapping[str, Iterable[AdBlock | Mapping[str, Any] | tuple[float, float]]],
    gtmap: Mapping[str, GoldEpisode | Mapping[str, Any]],
    *,
    durations: Mapping[str, float] | None = None,
) -> dict[str, Any]:
    scored = {slug: value for slug, value in gtmap.items() if slug in per_slug_preds}
    rows: list[dict[str, Any]] = []
    aggregate = {"tpSec": 0.0, "fpSec": 0.0, "fnSec": 0.0, "nonAd": 0.0, "ad": 0.0,
                 "gtBlocks": 0, "det": 0, "fa": 0, "predBlocks": 0, "misses": 0,
                 "bs": [], "be": []}
    for slug, gold_value in scored.items():
        gold = _episode_blocks(gold_value)
        if isinstance(gold_value, GoldEpisode):
            duration = gold_value.duration
        elif durations and slug in durations:
            duration = durations[slug]
        else:
            duration = max((_pair(value)[1] for value in gold), default=0.0)
        predictions = list(per_slug_preds.get(slug, []))
        row = score_episode(gold, predictions, duration)
        row["slug"] = slug
        rows.append(row)
        aggregate["tpSec"] += row["tpSec"]
        aggregate["fpSec"] += row["fpSec"]
        aggregate["fnSec"] += row["fnSec"]
        aggregate["nonAd"] += duration - sum(_pair(value)[1] - _pair(value)[0] for value in gold)
        aggregate["ad"] += sum(_pair(value)[1] - _pair(value)[0] for value in gold)
        aggregate["gtBlocks"] += row["gtBlocks"]
        aggregate["det"] += row["blocksDetected"]
        aggregate["fa"] += row["falseAlarmBlocks"]
        aggregate["predBlocks"] += row["predBlocks"]
        aggregate["misses"] += row["blockMisses"]
        aggregate["bs"].extend(row["boundaryStartErrs"])
        aggregate["be"].extend(row["boundaryEndErrs"])
    tp, fp, fn = aggregate["tpSec"], aggregate["fpSec"], aggregate["fnSec"]
    return {
        "detector": name,
        "precisionSec": round(tp / (tp + fp), 4) if tp + fp else None,
        "recallSec": round(tp / (tp + fn), 4) if tp + fn else 0.0,
        "contentPreservationRate": round(1 - fp / aggregate["nonAd"], 4) if aggregate["nonAd"] else None,
        "contentWronglySkippedSec": round(fp, 1),
        "adRemovalRate": round(tp / aggregate["ad"], 4) if aggregate["ad"] else None,
        "blocksDetected": aggregate["det"],
        "gtBlocks": aggregate["gtBlocks"],
        "predBlocks": aggregate["predBlocks"],
        "falseAlarmBlocks": aggregate["fa"],
        "blockMisses": aggregate["misses"],
        "blockMissRate": round(aggregate["misses"] / aggregate["gtBlocks"], 4) if aggregate["gtBlocks"] else 0.0,
        "meanAbsStartErrSec": round(sum(abs(x) for x in aggregate["bs"]) / len(aggregate["bs"]), 2) if aggregate["bs"] else None,
        "meanAbsEndErrSec": round(sum(abs(x) for x in aggregate["be"]) / len(aggregate["be"]), 2) if aggregate["be"] else None,
        "medianStartErrSec": round(sorted(aggregate["bs"])[len(aggregate["bs"]) // 2], 2) if aggregate["bs"] else None,
        "medianEndErrSec": round(sorted(aggregate["be"])[len(aggregate["be"]) // 2], 2) if aggregate["be"] else None,
        "episodesScored": sorted(scored),
        "perEpisode": rows,
    }


def load_ground_truth(path: str | Path) -> dict[str, GoldEpisode]:
    return read_gold_ads(path)


def score_predictions(
    gold_path: str | Path,
    predictions: Mapping[str, Iterable[AdBlock]],
) -> dict[str, Any]:
    return report("predictions", predictions, read_gold_ads(gold_path))


def boundary_percentiles(summary: Mapping[str, Any]) -> dict[str, float | None]:
    values_start = sorted(abs(float(x)) for row in summary.get("perEpisode", []) for x in row.get("boundaryStartErrs", []))
    values_end = sorted(abs(float(x)) for row in summary.get("perEpisode", []) for x in row.get("boundaryEndErrs", []))

    def percentile(values: list[float], q: float) -> float | None:
        if not values:
            return None
        index = min(len(values) - 1, int(round((len(values) - 1) * q)))
        return round(values[index], 2)

    return {
        "p50StartSec": percentile(values_start, 0.50),
        "p95StartSec": percentile(values_start, 0.95),
        "p50EndSec": percentile(values_end, 0.50),
        "p95EndSec": percentile(values_end, 0.95),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    baseline = sub.add_parser("baseline", help="score the frozen lexical baseline on gold")
    baseline.add_argument("--project-root", default=".")
    baseline.add_argument("--output", default="reports/000-lexical-baseline.json")
    args = parser.parse_args()
    if args.command == "baseline":
        root = Path(args.project_root).resolve()
        from .lexical import load_stored
        from .provenance import write_sidecar

        gold = read_gold_ads(root / "data" / "ground_truth" / "ads.json")
        baseline_path = root / "data" / "analysis" / "lexical_baseline.json"
        lexical = load_stored(baseline_path)
        summary = report("lexical (patterns only)", lexical, gold)
        output = root / args.output
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        write_sidecar(output, root, {"stage": "W2", "source": str(baseline_path)})
        print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
