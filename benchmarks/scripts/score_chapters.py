#!/usr/bin/env python3
"""Score FoundationModels chapters against publisher chapter metadata.

Formal ground truth is taken from ``podcast:chapters``, Podlove Simple Chapters,
or embedded media chapters in the top-100 manifest.  Show-note timestamps are
excluded unless ``--include-show-notes`` is supplied because they are often
navigation links rather than a publisher chapter track.

The score is one-to-one matching of chapter starts within a configurable time
tolerance.  It reports precision/recall/F1 at 15, 30, and 60 seconds, matched
start error, title similarity, and interval IoU.  A missing model result is
reported as unavailable; it is never silently counted as an empty prediction.
"""

from __future__ import annotations

import argparse
import difflib
import json
import os
import re
import statistics
import string
from typing import Any


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORMAL_SOURCES = {"podcast:chapters", "psc:chapter", "embedded-media"}
STOPWORDS = {
    "a", "an", "and", "at", "by", "for", "from", "in", "into", "of", "on",
    "or", "the", "to", "with", "part", "episode", "chapter",
}


def normalize_title(value: Any) -> str:
    text = str(value or "").lower().translate(str.maketrans("", "", string.punctuation))
    tokens = [token for token in re.split(r"\s+", text) if token and token not in STOPWORDS]
    return " ".join(tokens)


def title_similarity(left: Any, right: Any) -> float:
    a, b = normalize_title(left), normalize_title(right)
    if not a and not b:
        return 1.0
    if not a or not b:
        return 0.0
    sequence = difflib.SequenceMatcher(None, a, b).ratio()
    aset, bset = set(a.split()), set(b.split())
    jaccard = len(aset & bset) / len(aset | bset) if aset | bset else 1.0
    return (sequence + jaccard) / 2.0


def chapters_for(row: dict[str, Any], include_show_notes: bool) -> list[dict[str, Any]]:
    chapters = row.get("manualChapters", []) or []
    if include_show_notes:
        return sorted(chapters, key=lambda item: float(item.get("startSec", 0)))
    return sorted([item for item in chapters if item.get("source") in FORMAL_SOURCES],
                  key=lambda item: float(item.get("startSec", 0)))


def load_predictions(path: str, pass_name: str) -> tuple[list[dict[str, Any]] | None, str]:
    if not os.path.exists(path):
        return None, "analysis file missing"
    try:
        with open(path, encoding="utf-8") as handle:
            analysis = json.load(handle)
    except (OSError, json.JSONDecodeError) as error:
        return None, f"analysis unreadable: {error}"
    passes = analysis.get("passes", []) or []
    selected = next((item for item in passes if item.get("pass") == pass_name), None)
    if selected is None:
        return None, f"pass {pass_name!r} missing"
    chapters = selected.get("chapters")
    if chapters is None:
        return None, "pass has no chapter array"
    return sorted(chapters, key=lambda item: float(item.get("startSec", 0))), "available"


def match_chapters(manual: list[dict[str, Any]], predicted: list[dict[str, Any]],
                   tolerance: float, duration: float) -> dict[str, Any]:
    pairs: list[tuple[int, int, float]] = []
    unused = set(range(len(predicted)))
    for manual_index, truth in enumerate(manual):
        truth_start = float(truth.get("startSec", 0))
        candidates = [(abs(float(predicted[i].get("startSec", 0)) - truth_start), i)
                      for i in unused
                      if abs(float(predicted[i].get("startSec", 0)) - truth_start) <= tolerance]
        if not candidates:
            continue
        error, prediction_index = min(candidates)
        unused.remove(prediction_index)
        pairs.append((manual_index, prediction_index, error))

    matched = []
    for truth_index, prediction_index, error in pairs:
        truth = manual[truth_index]
        prediction = predicted[prediction_index]
        truth_end = (float(manual[truth_index + 1].get("startSec"))
                     if truth_index + 1 < len(manual) else duration)
        pred_end = (float(predicted[prediction_index + 1].get("startSec"))
                    if prediction_index + 1 < len(predicted) else duration)
        interval_start = max(float(truth.get("startSec", 0)),
                             float(prediction.get("startSec", 0)))
        interval_end = min(truth_end, pred_end)
        intersection = max(0.0, interval_end - interval_start)
        union = max(truth_end, pred_end) - min(float(truth.get("startSec", 0)),
                                                float(prediction.get("startSec", 0)))
        matched.append({
            "manualIndex": truth_index,
            "predictedIndex": prediction_index,
            "startErrorSec": round(float(prediction.get("startSec", 0)) -
                                    float(truth.get("startSec", 0)), 3),
            "absStartErrorSec": round(error, 3),
            "titleSimilarity": round(title_similarity(truth.get("title"), prediction.get("title")), 4),
            "manualTitle": truth.get("title", ""),
            "predictedTitle": prediction.get("title", ""),
            "intervalIoU": round(intersection / union, 4) if union else 1.0,
        })

    tp = len(pairs)
    fp = len(predicted) - tp
    fn = len(manual) - tp
    precision = tp / (tp + fp) if tp + fp else None
    recall = tp / (tp + fn) if tp + fn else 0.0
    return {
        "toleranceSec": tolerance,
        "manualCount": len(manual),
        "predictedCount": len(predicted),
        "matched": tp,
        "falsePositives": fp,
        "missed": fn,
        "precision": round(precision, 4) if precision is not None else None,
        "recall": round(recall, 4),
        "f1": round(2 * precision * recall / (precision + recall), 4)
        if precision is not None and precision + recall else 0.0,
        "meanAbsStartErrorSec": round(statistics.mean([p["absStartErrorSec"] for p in matched]), 3)
        if matched else None,
        "meanTitleSimilarity": round(statistics.mean([p["titleSimilarity"] for p in matched]), 4)
        if matched else None,
        "meanIntervalIoU": round(statistics.mean([p["intervalIoU"] for p in matched]), 4)
        if matched else None,
        "matches": matched,
    }


def aggregate(rows: list[dict[str, Any]], tolerance: float) -> dict[str, Any]:
    scored = [row for row in rows if row.get("status") == "scored"]
    manual = sum(row["score"][str(tolerance)]["manualCount"] for row in scored)
    predicted = sum(row["score"][str(tolerance)]["predictedCount"] for row in scored)
    matched = sum(row["score"][str(tolerance)]["matched"] for row in scored)
    fp = predicted - matched
    fn = manual - matched
    precision = matched / predicted if predicted else None
    recall = matched / manual if manual else 0.0
    all_matches = [match for row in scored for match in row["score"][str(tolerance)]["matches"]]
    return {
        "toleranceSec": tolerance,
        "episodesScored": len(scored),
        "manualChapters": manual,
        "predictedChapters": predicted,
        "matched": matched,
        "falsePositives": fp,
        "missed": fn,
        "precision": round(precision, 4) if precision is not None else None,
        "recall": round(recall, 4),
        "f1": round(2 * precision * recall / (precision + recall), 4)
        if precision is not None and precision + recall else 0.0,
        "meanAbsStartErrorSec": round(statistics.mean([m["absStartErrorSec"] for m in all_matches]), 3)
        if all_matches else None,
        "meanTitleSimilarity": round(statistics.mean([m["titleSimilarity"] for m in all_matches]), 4)
        if all_matches else None,
        "meanIntervalIoU": round(statistics.mean([m["intervalIoU"] for m in all_matches]), 4)
        if all_matches else None,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", default=os.path.join(ROOT, "data", "top100", "manifest.json"))
    parser.add_argument("--analysis-dir", default=os.path.join(ROOT, "data", "analysis", "top100"))
    parser.add_argument("--pass", dest="pass_name", default="chapters", choices=("chapters", "chapters+app", "chapters-text",
                                 "chapters-text+app", "combined"))
    parser.add_argument("--include-show-notes", action="store_true")
    parser.add_argument("--out", default=os.path.join(ROOT, "data", "analysis", "top100_chapter_scores.json"))
    args = parser.parse_args()
    if not os.path.exists(args.manifest):
        parser.error(f"manifest not found: {args.manifest}")
    with open(args.manifest, encoding="utf-8") as handle:
        manifest = json.load(handle)

    tolerances = [15.0, 30.0, 60.0]
    rows = []
    for row in manifest.get("episodes", []):
        manual = chapters_for(row, args.include_show_notes)
        if not manual:
            rows.append({"rank": row.get("rank"), "slug": row.get("slug"),
                         "status": "no-formal-manual-chapters",
                         "chapterSources": row.get("chapterSources", [])})
            continue
        analysis_path = row.get("analysis") or os.path.join(
            "data", "analysis", "top100", row.get("slug", "") + ".analysis.json")
        if not os.path.isabs(analysis_path):
            analysis_path = os.path.join(ROOT, analysis_path)
        predicted, status = load_predictions(analysis_path, args.pass_name)
        base = {"rank": row.get("rank"), "slug": row.get("slug"),
                "episodeTitle": row.get("episodeTitle", ""),
                "manualCount": len(manual), "status": "scored" if predicted is not None else status,
                "chapterSources": row.get("chapterSources", [])}
        if predicted is not None:
            duration = float(row.get("ffprobe", {}).get("durationSec") or
                             row.get("itunesDurationSec") or
                             (manual[-1]["startSec"] + 1))
            base["score"] = {
                str(tolerance): match_chapters(manual, predicted, tolerance, duration)
                for tolerance in tolerances
            }
        rows.append(base)

    scored = [row for row in rows if row.get("status") == "scored"]
    result = {
        "schemaVersion": 1,
        "manifest": os.path.relpath(os.path.abspath(args.manifest), ROOT),
        "pass": args.pass_name,
        "groundTruth": "formal publisher chapter metadata" if not args.include_show_notes
        else "formal publisher chapter metadata plus show-note timestamp candidates",
        "episodesInManifest": len(manifest.get("episodes", [])),
        "episodesWithManualChapters": sum(1 for row in rows if row.get("status") != "no-formal-manual-chapters"),
        "episodesScored": len(scored),
        "episodesUnavailable": sum(1 for row in rows if row.get("status") not in {"scored", "no-formal-manual-chapters"}),
        "aggregate": {str(tolerance): aggregate(rows, tolerance) for tolerance in tolerances},
        "episodes": rows,
    }
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(result, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    print(json.dumps({
        "out": os.path.relpath(os.path.abspath(args.out), ROOT),
        "manifestEpisodes": result["episodesInManifest"],
        "manualChapterEpisodes": result["episodesWithManualChapters"],
        "scoredEpisodes": result["episodesScored"],
        "at15s": result["aggregate"]["15.0"],
        "at30s": result["aggregate"]["30.0"],
    }, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
