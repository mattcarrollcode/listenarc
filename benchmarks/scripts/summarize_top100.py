#!/usr/bin/env python3
"""Summarize a completed top-100 run without treating missing work as zero."""

from __future__ import annotations

import argparse
import json
import os
import statistics
from typing import Any


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def read_json(path: str) -> Any | None:
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, json.JSONDecodeError):
        return None


def percentile(values: list[float], fraction: float) -> float | None:
    if not values:
        return None
    values = sorted(values)
    index = min(len(values) - 1, max(0, int(round((len(values) - 1) * fraction))))
    return round(values[index], 4)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", default=os.path.join(ROOT, "data", "top100", "manifest.json"))
    parser.add_argument("--lexical", default=os.path.join(ROOT, "data", "analysis", "top100_lexical.json"))
    parser.add_argument("--chapters", default=os.path.join(ROOT, "data", "analysis", "top100_chapter_scores.json"))
    parser.add_argument("--out", default=os.path.join(ROOT, "data", "analysis", "top100_summary.json"))
    args = parser.parse_args()
    manifest = read_json(args.manifest)
    if manifest is None:
        parser.error(f"manifest not found or invalid: {args.manifest}")

    episodes = manifest.get("episodes", [])
    transcript_rows = []
    blocked_rows = []
    analysis_rows = []
    audio_durations = []
    for row in episodes:
        slug = row.get("slug", "")
        audio = row.get("audio")
        transcript_path = os.path.join(ROOT, row.get("transcript", ""))
        metrics_path = os.path.splitext(transcript_path)[0] + ".metrics.json"
        blocked_path = os.path.splitext(transcript_path)[0] + ".blocked.json"
        transcript = read_json(transcript_path)
        metrics = read_json(metrics_path)
        blocked = read_json(blocked_path)
        if blocked is not None:
            blocked_rows.append({"slug": slug, "rank": row.get("rank"), "blocked": blocked})
        if row.get("ffprobe", {}).get("durationSec"):
            audio_durations.append(float(row["ffprobe"]["durationSec"]))
        if transcript is not None:
            transcript_rows.append({
                "slug": slug,
                "rank": row.get("rank"),
                "durationSec": transcript.get("audioDurationSec"),
                "segments": transcript.get("segmentCount", len(transcript.get("segments", []))),
                "metrics": metrics or {},
            })
        analysis_path = os.path.join(ROOT, row.get("analysis", ""))
        analysis = read_json(analysis_path)
        if analysis is not None:
            for pass_row in analysis.get("passes", []):
                analysis_rows.append({
                    "slug": slug,
                    "rank": row.get("rank"),
                    "pass": pass_row.get("pass"),
                    "chunks": pass_row.get("chunkCount", 0),
                    "okChunks": pass_row.get("okChunks", 0),
                    "failedChunks": pass_row.get("failedChunks", 0),
                    "modelSeconds": pass_row.get("modelSeconds", 0),
                    "chapters": len(pass_row.get("chapters", [])),
                })

    rtfs = [float(row["metrics"]["realTimeFactor"]) for row in transcript_rows
            if row.get("metrics", {}).get("realTimeFactor") is not None]
    transcript_duration = sum(float(row.get("durationSec") or 0) for row in transcript_rows)
    lexical = read_json(args.lexical) or {}
    lexical_blocks = sum(len(row.get("ads", [])) for row in lexical.values()) if isinstance(lexical, dict) else 0
    lexical_seconds = sum(sum(float(ad.get("endSec", 0)) - float(ad.get("startSec", 0))
                             for ad in row.get("ads", []))
                         for row in lexical.values()) if isinstance(lexical, dict) else 0.0
    chapter_scores = read_json(args.chapters)
    manual_episode_count = sum(1 for row in episodes if row.get("hasFormalManualChapters"))
    corpus_audio_duration = sum(audio_durations)
    corpus_audio_bytes = sum(int(row.get("fileSizeBytes") or 0) for row in episodes)
    summary = {
        "schemaVersion": 1,
        "manifest": os.path.relpath(os.path.abspath(args.manifest), ROOT),
        "source": manifest.get("source"),
        "chartUrl": manifest.get("chartUrl"),
        "retrievedAt": manifest.get("retrievedAt"),
        "requested": manifest.get("requestedLimit", len(episodes)),
        "ready": len(episodes),
        "failures": len(manifest.get("failures", [])),
        "audioDownloaded": sum(1 for row in episodes if row.get("audio")),
        "audioDurationSec": round(corpus_audio_duration, 2),
        "audioBytes": corpus_audio_bytes,
        "formalManualChapterEpisodes": manual_episode_count,
        "formalManualChapterCount": sum(int(row.get("formalManualChapterCount", 0)) for row in episodes),
        "transcripts": {
            "completed": len(transcript_rows),
            "blocked": len(blocked_rows),
            "audioDurationSec": round(transcript_duration, 2),
            "segments": sum(int(row.get("segments") or 0) for row in transcript_rows),
            "rtfMean": round(statistics.mean(rtfs), 3) if rtfs else None,
            "rtfMedian": round(statistics.median(rtfs), 3) if rtfs else None,
            "rtfP05": percentile(rtfs, 0.05),
            "rtfP95": percentile(rtfs, 0.95),
        },
        "analysis": {
            "filesCompleted": len({row["slug"] for row in analysis_rows}),
            "passes": {
                name: {
                    "episodes": sum(1 for row in analysis_rows if row["pass"] == name),
                    "chunks": sum(row["chunks"] for row in analysis_rows if row["pass"] == name),
                    "okChunks": sum(row["okChunks"] for row in analysis_rows if row["pass"] == name),
                    "failedChunks": sum(row["failedChunks"] for row in analysis_rows if row["pass"] == name),
                    "modelSeconds": round(sum(row["modelSeconds"] for row in analysis_rows if row["pass"] == name), 2),
                    "chapters": sum(row["chapters"] for row in analysis_rows if row["pass"] == name),
                }
                for name in sorted({row["pass"] for row in analysis_rows})
            },
        },
        "lexical": {
            "transcriptsScored": len(lexical),
            "blocks": lexical_blocks,
            "predictedAdSeconds": round(lexical_seconds, 2),
            "secondsPerTranscript": round(lexical_seconds / transcript_duration, 4)
            if transcript_duration else None,
        },
        "chapters": chapter_scores.get("aggregate", {}) if chapter_scores else None,
        "episodes": transcript_rows,
        "blockedEpisodes": blocked_rows,
    }
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(summary, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    print(json.dumps({
        "out": os.path.relpath(os.path.abspath(args.out), ROOT),
        "requested": summary["requested"],
        "ready": summary["ready"],
        "transcripts": summary["transcripts"]["completed"],
        "blocked": summary["transcripts"]["blocked"],
        "analysisFiles": summary["analysis"]["filesCompleted"],
        "formalChapterEpisodes": summary["formalManualChapterEpisodes"],
        "lexicalTranscripts": summary["lexical"]["transcriptsScored"],
    }, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
