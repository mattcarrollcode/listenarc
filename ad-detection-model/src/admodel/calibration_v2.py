"""Score the four manually labeled calibration episodes against audio truth."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Iterable, Mapping

from .provenance import write_sidecar
from .schema import AdBlock, GoldEpisode, read_gold_ads
from .v2 import (
    V2_LABELS,
    as_ad_blocks,
    interval_iou,
    labels_by_slug,
    project_root,
    resolve_path,
    validate_all_labels,
    write_v2_artifact,
)


GOLD_SLUGS = ("indicator", "everyday-things", "p1-matt-tommy", "waveform")


def _match(predicted: list[AdBlock], actual: list[AdBlock], threshold: float = 0.5) -> tuple[list[tuple[int, int, float]], list[int], list[int]]:
    matches: list[tuple[int, int, float]] = []
    used_pred: set[int] = set()
    for gold_index, gold in enumerate(actual):
        candidates = [
            (pred_index, interval_iou(gold.start, gold.end, candidate.start, candidate.end))
            for pred_index, candidate in enumerate(predicted)
            if pred_index not in used_pred
        ]
        if not candidates:
            continue
        pred_index, score = max(candidates, key=lambda value: value[1])
        if score >= threshold:
            used_pred.add(pred_index)
            matches.append((gold_index, pred_index, score))
    unmatched_gold = [index for index in range(len(actual)) if index not in {value[0] for value in matches}]
    unmatched_pred = [index for index in range(len(predicted)) if index not in used_pred]
    return matches, unmatched_gold, unmatched_pred


def score_calibration(
    predicted: Mapping[str, Iterable[AdBlock]],
    gold: Mapping[str, GoldEpisode],
) -> dict[str, Any]:
    true_positive = false_positive = false_negative = 0
    boundary_errors: list[float] = []
    per_episode: list[dict[str, Any]] = []
    disagreements: list[dict[str, Any]] = []
    for slug in GOLD_SLUGS:
        actual = list(gold.get(slug, GoldEpisode(slug, 0.0, ())).blocks)
        candidates = list(predicted.get(slug, ()))
        matches, missing, extra = _match(candidates, actual)
        true_positive += len(matches)
        false_negative += len(missing)
        false_positive += len(extra)
        for gold_index, pred_index, score in matches:
            start_error = candidates[pred_index].start - actual[gold_index].start
            end_error = candidates[pred_index].end - actual[gold_index].end
            boundary_errors.extend([
                abs(start_error),
                abs(end_error),
            ])
            if abs(start_error) > 0.05 or abs(end_error) > 0.05:
                disagreements.append({
                    "slug": slug,
                    "kind": "boundaryDrift",
                    "goldIndex": gold_index,
                    "predictedIndex": pred_index,
                    "startErrorSec": round(start_error, 3),
                    "endErrorSec": round(end_error, 3),
                    "cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry",
                })
        row = {
            "slug": slug,
            "tp": len(matches),
            "fp": len(extra),
            "fn": len(missing),
            "matches": [
                {
                    "goldIndex": gold_index,
                    "predictedIndex": pred_index,
                    "iou": round(score, 6),
                    "startErrorSec": round(candidates[pred_index].start - actual[gold_index].start, 3),
                    "endErrorSec": round(candidates[pred_index].end - actual[gold_index].end, 3),
                }
                for gold_index, pred_index, score in matches
            ],
            "missingGoldIndices": missing,
            "extraPredictedIndices": extra,
        }
        per_episode.append(row)
        for index in missing:
            disagreements.append({"slug": slug, "kind": "missedBlock", "goldIndex": index, "cause": "manual label did not mark the audio-verified block"})
        for index in extra:
            disagreements.append({"slug": slug, "kind": "falsePositive", "predictedIndex": index, "cause": "manual label marked a block absent from audio-verified truth"})
    precision = true_positive / (true_positive + false_positive) if true_positive + false_positive else 0.0
    recall = true_positive / (true_positive + false_negative) if true_positive + false_negative else 0.0
    f1 = 2.0 * precision * recall / (precision + recall) if precision + recall else 0.0
    ordered = sorted(boundary_errors)
    p50 = ordered[len(ordered) // 2] if ordered else None
    return {
        "precision": precision,
        "recall": recall,
        "f1": f1,
        "boundaryP50Sec": p50,
        "matched": true_positive,
        "falsePositives": false_positive,
        "misses": false_negative,
        "perEpisode": per_episode,
        "disagreements": disagreements,
        "pass": f1 >= 0.90 and (p50 is None or p50 <= 3.0),
    }


def run(
    root: Path,
    *,
    labels_path: str = V2_LABELS,
    attempt_labels: Iterable[str] | None = None,
    refinements: Iterable[str] | None = None,
    output: str = "reports/011-calibration-v2.json",
) -> dict[str, Any]:
    gold = read_gold_ads(root / "data" / "ground_truth" / "ads.json")
    paths = [labels_path, *(attempt_labels or ())]
    # W2 allows a retry only after writing down what the previous attempt got
    # wrong, so the note travels with the attempt into the report.
    notes = list(refinements or ())
    attempts: list[dict[str, Any]] = []
    for number, path in enumerate(paths, start=1):
        # Validate every supplied annotation before scoring it. This keeps a
        # retry from quietly changing the contract while refining a boundary.
        validated = validate_all_labels(root, labels=path)
        label_map = {str(row["slug"]): row for row in validated}
        predictions = {
            slug: as_ad_blocks(label_map[slug])
            for slug in GOLD_SLUGS
            if slug in label_map
        }
        missing = [slug for slug in GOLD_SLUGS if slug not in predictions]
        if missing:
            raise RuntimeError(
                f"calibration labels are missing from attempt {number}: {', '.join(missing)}"
            )
        metrics = score_calibration(predictions, gold)
        attempts.append({
            "attempt": number,
            "labelsPath": str(resolve_path(root, path)),
            "metrics": metrics,
            "refinement": (
                notes[number - 1] if number - 1 < len(notes)
                else "initial reading of section 3" if number == 1
                else "refined reading of section 3 after the preceding disagreement report"
            ),
        })
    if not attempts:
        raise RuntimeError("at least one calibration labels manifest is required")
    best = max(
        attempts,
        key=lambda row: (
            bool(row["metrics"]["pass"]),
            float(row["metrics"]["f1"]),
            -float(row["metrics"]["boundaryP50Sec"] or 10**9),
        ),
    )
    payload = {
        "schemaVersion": 2,
        "attempts": attempts,
        "bestAttempt": best["attempt"],
        "bar": {"blockF1": 0.90, "boundaryP50Sec": 3.0},
        "pass": bool(best["metrics"]["pass"]),
        "labelsPath": [row["labelsPath"] for row in attempts],
    }
    destination = write_v2_artifact(output, payload, root, {"stage": "W2 calibration-v2"})
    markdown = destination.with_suffix(".md")
    lines = [
        "# W2 calibration v2",
        "",
        "| Attempt | Block precision | Block recall | Block F1 | Boundary p50 (s) | Pass |",
        "|---:|---:|---:|---:|---:|:---:|",
    ]
    for attempt in payload["attempts"]:
        value = attempt["metrics"]
        lines.append(
            f"| {attempt['attempt']} | {value['precision']:.4f} | {value['recall']:.4f} | "
            f"{value['f1']:.4f} | {value['boundaryP50Sec'] if value['boundaryP50Sec'] is not None else '—'} | "
            f"{'PASS' if value['pass'] else 'FAIL'} |"
        )
    lines.extend(["", f"Verdict: **{'PASS' if payload['pass'] else 'FAIL'}**", ""])
    lines.extend(["## What each attempt changed", ""])
    for attempt in payload["attempts"]:
        lines.append(f"- **Attempt {attempt['attempt']}:** {attempt['refinement']}")
    lines.append("")
    for attempt in payload["attempts"]:
        metrics = attempt["metrics"]
        lines.extend([f"## Attempt {attempt['attempt']} disagreements", ""])
        if metrics["disagreements"]:
            lines.extend(f"- `{json.dumps(item, sort_keys=True)}`" for item in metrics["disagreements"])
        else:
            lines.append("None.")
        lines.append("")
    markdown.write_text("\n".join(lines) + "\n", encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W2 calibration-v2"})
    return payload


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--labels", default=V2_LABELS)
    parser.add_argument(
        "--attempt-labels",
        action="append",
        default=[],
        help="additional retry manifests; repeat up to two times",
    )
    parser.add_argument(
        "--refinement",
        action="append",
        default=[],
        help="what the corresponding attempt got wrong, in attempt order",
    )
    parser.add_argument("--output", default="reports/011-calibration-v2.json")
    args = parser.parse_args(argv)
    if len(args.attempt_labels) > 2:
        parser.error("W2 permits at most three calibration attempts")
    result = run(
        project_root(args.project_root),
        labels_path=args.labels,
        attempt_labels=args.attempt_labels,
        refinements=args.refinement,
        output=args.output,
    )
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
