#!/usr/bin/env python3
"""Evaluate the lexical detector against the read-only v3/v4 corpora.

The model corpora are inputs, never outputs.  This harness deliberately lives
under ``benchmarks`` so tuning the lexical parser cannot mutate a frozen model
manifest or a concurrent model-training worktree.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
from pathlib import Path
from typing import Iterable

from lexical_detector import VERSION, detect


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
MODEL_ROOT = REPOSITORY_ROOT / "ad-detection-model"
BENCHMARK_ROOT = REPOSITORY_ROOT / "benchmarks"


def _load(path: Path):
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _interval(value: dict) -> tuple[float, float]:
    return (float(value.get("startSec", value.get("start", 0.0))),
            float(value.get("endSec", value.get("end", 0.0))))


def _union(values: Iterable[tuple[float, float]]) -> list[tuple[float, float]]:
    ordered = sorted((start, end) for start, end in values if end > start)
    merged: list[list[float]] = []
    for start, end in ordered:
        if merged and start <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return [(start, end) for start, end in merged]


def _length(values: Iterable[tuple[float, float]]) -> float:
    return sum(end - start for start, end in _union(values))


def _intersection(left: Iterable[tuple[float, float]],
                  right: Iterable[tuple[float, float]]) -> float:
    a, b = _union(left), _union(right)
    total = 0.0
    i = j = 0
    while i < len(a) and j < len(b):
        total += max(0.0, min(a[i][1], b[j][1]) - max(a[i][0], b[j][0]))
        if a[i][1] < b[j][1]:
            i += 1
        else:
            j += 1
    return total


def _resolve_segments(row: dict) -> list[dict] | None:
    relative = row.get("episodePath")
    if relative:
        path = MODEL_ROOT / relative
        if path.exists():
            episode = _load(path)
            if isinstance(episode.get("transcript"), list):
                return episode["transcript"]

    slug = row.get("slug", "")
    gold = BENCHMARK_ROOT / "data" / "transcripts" / f"{slug}.json"
    if gold.exists():
        return _load(gold).get("segments", [])

    manifest = BENCHMARK_ROOT / "data" / "top100" / "manifest.json"
    if manifest.exists():
        match = next((item for item in _load(manifest).get("episodes", [])
                      if item.get("slug") == slug), None)
        if match and match.get("transcript"):
            path = BENCHMARK_ROOT / match["transcript"]
            if path.exists():
                return _load(path).get("segments", [])
    return None


def _labels(version: str) -> tuple[dict[str, list[dict]], dict[str, str]]:
    payload = _load(MODEL_ROOT / "data" / "manifests" / f"{version}-labels.json")
    result: dict[str, list[dict]] = {}
    origins: dict[str, str] = {}
    for row in payload.get("episodes", []):
        slug = row["slug"]
        if slug in result:
            raise ValueError(f"{version}: duplicate base label row for {slug}")
        result[slug] = row.get("blocks", [])
        origins[slug] = str(row.get("labelOrigin", "base-manifest"))
    gold_path = MODEL_ROOT / "data" / "manifests" / f"{version}-gold.json"
    if gold_path.exists():
        for row in _load(gold_path).get("episodes", []):
            slug = row["slug"]
            if slug in result:
                raise ValueError(
                    f"{version}: gold label row unexpectedly overrides base labels for {slug}")
            result[slug] = row.get("ads", row.get("blocks", []))
            origins[slug] = "manual-gold"
    return result, origins


def _score_episode(slug: str, partition: str, duration: float,
                   truth: list[dict], predictions: list[dict],
                   segments: list[dict], *, audio_verified: bool,
                   label_origin: str) -> dict:
    gold = [_interval(value) for value in truth]
    predicted = [_interval(value) for value in predictions]
    for kind, intervals in (("label", gold), ("prediction", predicted)):
        for start, end in intervals:
            if start < 0.0 or end <= start or end > duration + 1.0:
                raise ValueError(
                    f"{slug}: invalid {kind} interval {start}-{end} for duration {duration}")
    tp = _intersection(gold, predicted)
    predicted_seconds = _length(predicted)
    ad_seconds = _length(gold)
    fp = max(0.0, predicted_seconds - tp)
    false_alarms = 0
    for block in predicted:
        overlap = _intersection([block], gold)
        if overlap < 0.5 * (block[1] - block[0]):
            false_alarms += 1
    detected = sum(
        _intersection([block], predicted) >= 0.5 * (block[1] - block[0])
        for block in gold
    )
    excerpts = []
    for prediction, block in zip(predictions, predicted):
        overlap = _intersection([block], gold)
        if overlap < 0.5 * (block[1] - block[0]):
            start_line = max(0, int(prediction.get("startLine", 0)) - 1)
            end_line = min(len(segments), int(prediction.get("endLine", 0)) + 2)
            excerpts.append({
                "startSec": round(block[0], 3),
                "endSec": round(block[1], 3),
                "evidence": prediction.get("evidence", []),
                "text": " ".join(line.get("text", "") for line in segments[start_line:end_line]),
            })
    return {
        "slug": slug,
        "partition": partition,
        "audioVerified": audio_verified,
        "labelOrigin": label_origin,
        "durationSec": duration,
        "adSec": ad_seconds,
        "tpSec": tp,
        "fpSec": fp,
        "gtBlocks": len(gold),
        "blocksDetected": detected,
        "predBlocks": len(predicted),
        "falseAlarmBlocks": false_alarms,
        "falseAlarms": excerpts,
    }


def _summary(name: str, rows: list[dict]) -> dict:
    duration = sum(row["durationSec"] for row in rows)
    ad = sum(row["adSec"] for row in rows)
    tp = sum(row["tpSec"] for row in rows)
    fp = sum(row["fpSec"] for row in rows)
    non_ad = max(0.0, duration - ad)
    predicted = tp + fp
    false_alarm_episodes = sum(row["falseAlarmBlocks"] > 0 for row in rows)
    return {
        "name": name,
        "episodes": len(rows),
        "precisionSec": tp / predicted if predicted else None,
        "recallSec": tp / ad if ad else None,
        "contentPreservationRate": 1.0 - fp / non_ad if non_ad else None,
        "contentWronglySkippedSec": fp,
        "blocksDetected": sum(row["blocksDetected"] for row in rows),
        "gtBlocks": sum(row["gtBlocks"] for row in rows),
        "predBlocks": sum(row["predBlocks"] for row in rows),
        "falseAlarmBlocks": sum(row["falseAlarmBlocks"] for row in rows),
        "falseAlarmEpisodes": false_alarm_episodes,
        "falseAlarmEpisodeRate": false_alarm_episodes / len(rows) if rows else None,
        # Exact one-sided Clopper-Pearson bound for the zero-error case. This
        # keeps a small stress set from being described as statistical proof.
        "zeroFalseAlarmEpisodeUpper95": (1.0 - 0.05 ** (1.0 / len(rows))
                                          if rows and false_alarm_episodes == 0 else None),
        "audioVerifiedEpisodes": sum(bool(row["audioVerified"]) for row in rows),
        "unverifiedEpisodes": sum(not bool(row["audioVerified"]) for row in rows),
    }


def evaluate(version: str, partitions: set[str] | None = None) -> dict:
    split_path = MODEL_ROOT / "data" / "manifests" / f"splits-{version}.json"
    labels_path = MODEL_ROOT / "data" / "manifests" / f"{version}-labels.json"
    episodes_path = MODEL_ROOT / "data" / "manifests" / f"{version}-episodes.json"
    gold_path = MODEL_ROOT / "data" / "manifests" / f"{version}-gold.json"
    split = _load(split_path)
    labels, label_origins = _labels(version)
    rows: list[dict] = []
    available = ("train", "dev", "calibration", "test", "hard_negative")
    missing_transcripts: list[str] = []
    missing_labels: list[str] = []
    requested_rows = 0
    for partition in available:
        if partitions and partition not in partitions:
            continue
        for item in split.get(partition, []):
            requested_rows += 1
            slug = item["slug"]
            segments = _resolve_segments(item)
            if segments is None:
                missing_transcripts.append(f"{partition}:{slug}")
                continue
            if slug not in labels:
                missing_labels.append(f"{partition}:{slug}")
                continue
            predictions = detect(segments)
            duration = float(item.get("durationSec") or
                             (segments[-1].get("end", 0.0) if segments else 0.0))
            rows.append(_score_episode(slug, partition, duration,
                                       labels[slug], predictions, segments,
                                       audio_verified=bool(item.get("audioVerified", False)),
                                       label_origin=label_origins[slug]))
    if missing_transcripts or missing_labels:
        details = []
        if missing_transcripts:
            details.append("missing transcripts: " + ", ".join(missing_transcripts))
        if missing_labels:
            details.append("missing labels: " + ", ".join(missing_labels))
        raise ValueError(f"{version}: incomplete evaluation inputs; " + "; ".join(details))
    if not rows or len(rows) != requested_rows:
        raise ValueError(f"{version}: scored {len(rows)} of {requested_rows} requested episodes")
    grouped = {partition: _summary(f"{version}:{partition}", [
        row for row in rows if row["partition"] == partition
    ]) for partition in available if any(row["partition"] == partition for row in rows)}
    return {
        "corpus": version,
        "detectorVersion": VERSION,
        "evaluationStatus": {
            "diagnosticOnly": version == "v4",
            "heldOut": False,
            "qualityEvaluationAvailable": bool(split.get("qualityEvaluationAvailable", version != "v4")),
            "reason": split.get("qualityEvaluationReason") if version == "v4" else
                      "mixed partitions; consult per-partition provenance",
        },
        "coverage": {
            "requestedEpisodes": requested_rows,
            "scoredEpisodes": len(rows),
            "skippedEpisodes": 0,
            "skippedSlugs": [],
        },
        "provenance": {
            "generatedAt": dt.datetime.now(dt.timezone.utc).isoformat(),
            "evaluatorSha256": _sha256(Path(__file__)),
            "detectorSha256": _sha256(Path(__file__).with_name("lexical_detector.py")),
            "inputs": {
                str(path.relative_to(REPOSITORY_ROOT)): _sha256(path)
                for path in (split_path, labels_path, episodes_path, gold_path)
                if path.exists()
            },
        },
        "summary": _summary(version, rows),
        "partitions": grouped,
        "perEpisode": rows,
        "falseAlarms": [row for row in rows if row["falseAlarmBlocks"]],
    }


def _fmt(value: float | None, digits: int = 4) -> str:
    return "n/a" if value is None or not math.isfinite(value) else f"{value:.{digits}f}"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--corpus", choices=("v3", "v4", "both"), default="both")
    parser.add_argument("--partitions", help="comma-separated partition names")
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    valid_partitions = {"train", "dev", "calibration", "test", "hard_negative"}
    versions = ("v3", "v4") if args.corpus == "both" else (args.corpus,)
    partitions = set(args.partitions.split(",")) if args.partitions else None
    if partitions and not partitions <= valid_partitions:
        parser.error("unknown partition(s): " + ", ".join(sorted(partitions - valid_partitions)))
    result = {version: evaluate(version, partitions) for version in versions}
    for version, report in result.items():
        for name, row in report["partitions"].items():
            print(f"{name:20} P={_fmt(row['precisionSec'])} "
                  f"R={_fmt(row['recallSec'])} CPR={_fmt(row['contentPreservationRate'], 6)} "
                  f"blocks={row['blocksDetected']}/{row['gtBlocks']} "
                  f"FA={row['falseAlarmBlocks']} ({row['falseAlarmEpisodes']} ep) "
                  f"FP={row['contentWronglySkippedSec']:.2f}s")
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        with args.out.open("w", encoding="utf-8") as handle:
            json.dump(result, handle, indent=2, sort_keys=True)


if __name__ == "__main__":
    main()
