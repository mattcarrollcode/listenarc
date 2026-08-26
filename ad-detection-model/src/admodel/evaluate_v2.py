"""Evaluate v2 on held-out shows and select a safe threshold (W6/W7)."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Iterable, Mapping

from .fuse import fuse_episode, select_threshold_v2, threshold_grid
from .novelty import load_lexical_map
from .provenance import write_sidecar
from .schema import AdBlock, GoldEpisode, read_gold_ads, read_transcript, read_lexical_output
from .score import report as score_report
from .v2 import V2_LABELS, V2_NOVELTY, as_ad_blocks, labels_by_slug, project_root, resolve_path, validate_all_labels, write_v2_artifact


def _gold_map_from_labels(
    root: Path,
    labels: Mapping[str, Mapping[str, Any]],
    episodes: Iterable[Mapping[str, Any]],
) -> tuple[dict[str, GoldEpisode], dict[str, float], dict[str, list[Any]]]:
    gold: dict[str, GoldEpisode] = {}
    durations: dict[str, float] = {}
    lines: dict[str, list[Any]] = {}
    for episode in episodes:
        slug = str(episode["slug"])
        if slug not in labels:
            raise RuntimeError(f"evaluation labels are missing {slug}")
        transcript = read_transcript(resolve_path(root, str(episode["transcript"])), slug)
        blocks = tuple(as_ad_blocks(labels[slug]))
        gold[slug] = GoldEpisode(slug, transcript.duration, blocks)
        durations[slug] = transcript.duration
        lines[slug] = list(transcript.lines)
    return gold, durations, lines


def _novel_lookup(payload: Mapping[str, Any]) -> dict[tuple[str, int], bool]:
    result: dict[tuple[str, int], bool] = {}
    for episode in payload.get("episodes", []):
        slug = str(episode.get("slug", ""))
        for block in episode.get("blocks", []):
            result[(slug, int(block["blockIndex"]))] = bool(block.get("novel"))
    return result


def _coverage(gold: AdBlock, predictions: Iterable[AdBlock]) -> float:
    overlap = sum(max(0.0, min(gold.end, candidate.end) - max(gold.start, candidate.start)) for candidate in predictions)
    return overlap / gold.duration if gold.duration else 0.0


def novel_block_recall(
    labels: Mapping[str, Mapping[str, Any]],
    novelty: Mapping[str, Any],
    model_predictions: Mapping[str, Iterable[AdBlock]],
    slugs: Iterable[str],
) -> dict[str, Any]:
    flags = _novel_lookup(novelty)
    total = detected = 0
    missed: list[dict[str, Any]] = []
    for slug in slugs:
        entry = labels.get(slug)
        if entry is None:
            continue
        predictions = list(model_predictions.get(slug, ()))
        for index, block in enumerate(as_ad_blocks(entry)):
            if not flags.get((slug, index), False):
                continue
            total += 1
            coverage = _coverage(block, predictions)
            if coverage >= 0.5:
                detected += 1
            else:
                missed.append({
                    "slug": slug,
                    "blockIndex": index,
                    "coverage": coverage,
                    "startLine": block.start_line,
                    "endLine": block.end_line,
                })
    return {
        "novelBlocks": total,
        "novelBlocksDetected": detected,
        "novelBlockRecall": detected / total if total else 0.0,
        "missed": missed,
    }


def score_threshold(
    threshold: float,
    *,
    gold: Mapping[str, GoldEpisode],
    durations: Mapping[str, float],
    lines: Mapping[str, list[Any]],
    line_probabilities: Mapping[str, Mapping[int, float]],
    lexical: Mapping[str, Iterable[AdBlock]],
    labels: Mapping[str, Mapping[str, Any]],
    novelty: Mapping[str, Any],
    min_sec: float = 8.0,
) -> dict[str, Any]:
    from .infer import decode_line_probabilities

    model = {
        slug: decode_line_probabilities(
            lines[slug], line_probabilities.get(slug, {}),
            threshold=threshold, merge_gap=3, min_sec=min_sec,
        )
        for slug in gold
    }
    fused = {slug: fuse_episode(lexical.get(slug, []), model[slug]) for slug in gold}
    fused_score = score_report("fused", fused, gold, durations=durations)
    model_score = score_report("model", model, gold, durations=durations)
    novel = novel_block_recall(labels, novelty, model, gold)
    return {
        "threshold": threshold,
        "falseAlarmBlocks": int(fused_score["falseAlarmBlocks"]),
        "contentPreservationRate": fused_score["contentPreservationRate"],
        "novelBlockRecall": novel["novelBlockRecall"],
        "novelBlocks": novel["novelBlocks"],
        "novelBlocksDetected": novel["novelBlocksDetected"],
        "modelBlockMisses": model_score["blockMisses"],
        "modelBlocksDetected": model_score["blocksDetected"],
        "modelPredBlocks": model_score["predBlocks"],
        "fused": fused_score,
        "model": model_score,
        "modelBlocks": {slug: [block.as_dict() for block in values] for slug, values in model.items()},
        "fusedBlocks": {slug: [block.as_dict() for block in values] for slug, values in fused.items()},
        "novelMisses": novel["missed"],
    }


def _load_gold_safety(root: Path) -> tuple[dict[str, GoldEpisode], dict[str, float], dict[str, list[Any]]]:
    gold = read_gold_ads(root / "data" / "ground_truth" / "ads.json")
    rows = [row for row in json.loads((root / "data" / "manifests" / "episodes.json").read_text(encoding="utf-8")) if row.get("tier") == "gold"]
    durations = {slug: value.duration for slug, value in gold.items()}
    lines = {
        str(row["slug"]): list(read_transcript(resolve_path(root, str(row["transcript"])), str(row["slug"])).lines)
        for row in rows
    }
    return gold, durations, lines


def _miss_excerpts(lines: Mapping[str, list[Any]], misses: Iterable[Mapping[str, Any]]) -> list[dict[str, Any]]:
    result = []
    for miss in misses:
        slug = str(miss["slug"])
        values = lines.get(slug, [])
        start = max(0, int(miss["startLine"]) - 2)
        end = min(len(values), int(miss["endLine"]) + 3)
        result.append({
            **dict(miss),
            "excerpt": [
                {"index": line.index, "start": line.start, "end": line.end, "text": line.text}
                for line in values[start:end]
            ],
        })
    return result


def run(
    root: Path,
    *,
    checkpoint: str,
    labels_path: str = V2_LABELS,
    novelty_path: str = V2_NOVELTY,
    splits_path: str = "data/manifests/splits-v2.json",
    output: str = "reports/015-final-eval-v2.json",
    device: str = "cpu",
    min_sec: float = 8.0,
    force_threshold: float | None = None,
) -> dict[str, Any]:
    labels = {str(row["slug"]): row for row in validate_all_labels(root, labels=labels_path)}
    novelty = json.loads(resolve_path(root, novelty_path).read_text(encoding="utf-8"))
    splits = json.loads(resolve_path(root, splits_path).read_text(encoding="utf-8"))
    episodes = json.loads((root / "data" / "manifests" / "episodes.json").read_text(encoding="utf-8"))
    dev_rows = [row for row in episodes if row.get("tier") == "silver" and str(row.get("show", "")) in set(splits.get("dev", []))]
    gold, durations, lines = _gold_map_from_labels(root, labels, dev_rows)
    lexical = load_lexical_map(root)

    from .infer import load_tokenizer_and_model, predict_windows

    tokenizer, model = load_tokenizer_and_model(resolve_path(root, checkpoint), device=device)
    probabilities: dict[str, dict[int, float]] = {}
    for slug, values in lines.items():
        _, line_values = predict_windows(values, tokenizer, model, max_tokens=512, stride=256, device=device)
        probabilities[slug] = line_values

    curve = [
        score_threshold(
            threshold,
            gold=gold,
            durations=durations,
            lines=lines,
            line_probabilities=probabilities,
            lexical=lexical,
            labels=labels,
            novelty=novelty,
            min_sec=min_sec,
        )
        for threshold in threshold_grid()
    ]
    # The safety criteria are stated on the *fused* system, and fusion is a
    # union that can never shrink a lexical block. So whatever the frozen
    # lexical detector scores on its own is a floor no threshold can get under.
    # Measuring it separates "the model is unsafe" from "the criterion is
    # unreachable", which are very different findings for W7.
    lexical_floor = score_report(
        "lexical-only", {slug: list(lexical.get(slug, [])) for slug in gold},
        gold, durations=durations,
    )
    floor = {
        "falseAlarmBlocks": int(lexical_floor["falseAlarmBlocks"]),
        "contentPreservationRate": lexical_floor["contentPreservationRate"],
        "blocksDetected": lexical_floor["blocksDetected"],
        "gtBlocks": lexical_floor["gtBlocks"],
        "note": (
            "Scored with the model fully disabled. Any criterion the fused "
            "system fails at or below these values is failed by the lexical "
            "floor, not by the model."
        ),
    }

    selection = select_threshold_v2(curve)
    if force_threshold is not None:
        # Reporting aid only: when the selection rule finds no eligible
        # threshold, the gold safety regression still has to be measured
        # somewhere or W7 has no evidence about whether the model breaks the
        # audio-verified set. The verdict below is unaffected - `pass` still
        # comes from the criteria, and `failed` stays on the record.
        selection = {
            **selection,
            "threshold": force_threshold,
            "forced": True,
            "forcedReason": "operator-supplied threshold for the gold safety regression; does not change the verdict",
        }
    chosen = next((row for row in curve if row.get("threshold") == selection.get("threshold")), None)

    safety = {"status": "not-run"}
    if selection.get("threshold") is not None:
        gold_truth, gold_durations, gold_lines = _load_gold_safety(root)
        gold_lexical = read_lexical_output(root / "data" / "analysis" / "lexical_baseline.json")
        gold_probs: dict[str, dict[int, float]] = {}
        for slug, values in gold_lines.items():
            _, line_values = predict_windows(values, tokenizer, model, max_tokens=512, stride=256, device=device)
            gold_probs[slug] = line_values
        gold_labels = {
            slug: {"slug": slug, "blocks": [block.as_dict() for block in episode.blocks]}
            for slug, episode in gold_truth.items()
        }
        # Gold is a safety regression, so novelty is irrelevant here.
        gold_novelty = {"episodes": [], "counts": {}}
        safety_row = score_threshold(
            float(selection["threshold"]),
            gold=gold_truth,
            durations=gold_durations,
            lines=gold_lines,
            line_probabilities=gold_probs,
            lexical=gold_lexical,
            labels=gold_labels,
            novelty=gold_novelty,
            min_sec=min_sec,
        )
        safety = {
            "status": "scored",
            "threshold": selection["threshold"],
            "fused": safety_row["fused"],
            "model": safety_row["model"],
            "all13BlocksDetected": safety_row["fused"]["blocksDetected"] == 13,
        }

    primary_pass = not selection.get("failed", True)
    if chosen is not None:
        primary_pass = primary_pass and chosen["falseAlarmBlocks"] == 0
    payload: dict[str, Any] = {
        "schemaVersion": 2,
        "stage": "W6/W7 v2 final evaluation",
        "evaluationSet": "dev shows from splits-v2; four gold episodes are safety-only",
        "checkpoint": str(resolve_path(root, checkpoint)),
        "minBlockSec": min_sec,
        "curve": [
            {
                "threshold": row["threshold"],
                "falseAlarmBlocks": row["falseAlarmBlocks"],
                "novelBlockRecall": row["novelBlockRecall"],
                "contentPreservationRate": row["contentPreservationRate"],
                "novelBlocks": row["novelBlocks"],
                "novelBlocksDetected": row["novelBlocksDetected"],
                "modelBlockMisses": row["modelBlockMisses"],
            }
            for row in curve
        ],
        "selection": selection,
        "chosen": chosen,
        "lexicalFloorDev": floor,
        "falseAlarmsAttributableToModel": (
            int(chosen["falseAlarmBlocks"]) - floor["falseAlarmBlocks"] if chosen else None
        ),
        "safetyRegression": safety,
        "primaryPass": primary_pass,
        "missedNovelBlockExcerpts": _miss_excerpts(lines, chosen["novelMisses"] if chosen else []),
        "criteria": {
            "novelBlockRecall": float(chosen["novelBlockRecall"]) >= 0.30 if chosen else False,
            "zeroFusedFalseAlarmsDev": bool(chosen and chosen["falseAlarmBlocks"] == 0),
            "fusedCprDev": float(chosen["contentPreservationRate"] or 0.0) >= 0.999 if chosen else False,
            "zeroFusedFalseAlarmsGold": bool(safety.get("status") == "scored" and safety["fused"]["falseAlarmBlocks"] == 0),
            "goldCpr": bool(safety.get("status") == "scored" and safety["fused"]["contentPreservationRate"] == 1.0),
            "gold13of13": bool(safety.get("all13BlocksDetected", False)),
        },
    }
    payload["pass"] = all(payload["criteria"].values())
    write_v2_artifact(output, payload, root, {"stage": "W6/W7 v2 evaluation", "checkpoint": checkpoint, "device": device})
    _write_markdown(root, output, payload)
    return payload


def _write_markdown(root: Path, output: str, payload: Mapping[str, Any]) -> None:
    destination = resolve_path(root, output).with_suffix(".md")
    lines = [
        "# W6/W7 v2 final evaluation",
        "",
        "| τ | Fused false alarms | Novel-block recall | Fused CPR |",
        "|---:|---:|---:|---:|",
    ]
    for row in payload["curve"]:
        lines.append(
            f"| {row['threshold']:.2f} | {row['falseAlarmBlocks']} | "
            f"{row['novelBlockRecall']:.4f} | "
            f"{row['contentPreservationRate'] if row['contentPreservationRate'] is not None else '—'} |"
        )
    selection = payload["selection"]
    lines.extend([
        "",
        f"Selected τ: **{selection.get('threshold') if selection.get('threshold') is not None else 'none'}**",
        f"Selection verdict: **{'PASS' if not selection.get('failed') else 'FAIL'}** — {selection.get('reason', '')}",
        "",
        f"Overall W7 verdict: **{'PASS' if payload['pass'] else 'FAIL'}**",
        "",
        "## Missed novel blocks",
        "",
    ])
    misses = payload.get("missedNovelBlockExcerpts", [])
    if misses:
        for miss in misses:
            lines.append(f"### {miss['slug']} block {miss['blockIndex']} (coverage {miss['coverage']:.4f})")
            lines.extend(f"- [{line['index']}] {line['text']}" for line in miss["excerpt"])
            lines.append("")
    else:
        lines.append("None at the selected threshold.")
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text("\n".join(lines) + "\n", encoding="utf-8")
    write_sidecar(destination, root, {"stage": "W6/W7 v2 evaluation", "selection": selection})


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--checkpoint", required=True)
    parser.add_argument("--labels", default=V2_LABELS)
    parser.add_argument("--novelty", default=V2_NOVELTY)
    parser.add_argument("--splits", default="data/manifests/splits-v2.json")
    parser.add_argument("--output", default="reports/015-final-eval-v2.json")
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default="cpu")
    parser.add_argument("--min-block-sec", type=float, default=8.0)
    parser.add_argument(
        "--force-threshold",
        type=float,
        help="measure the gold safety regression at this threshold; does not change the verdict",
    )
    args = parser.parse_args(argv)
    result = run(
        project_root(args.project_root),
        checkpoint=args.checkpoint,
        labels_path=args.labels,
        novelty_path=args.novelty,
        splits_path=args.splits,
        output=args.output,
        device=args.device,
        min_sec=args.min_block_sec,
        force_threshold=args.force_threshold,
    )
    print(json.dumps({"selection": result["selection"], "pass": result["pass"]}, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
