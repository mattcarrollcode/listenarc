"""Build the checked-in episode and split manifests from frozen benchmarks."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
from typing import Any

from .provenance import file_sha256, write_sidecar
from .schema import (
    SchemaError,
    read_gold_ads,
    read_top100_manifest,
    read_transcript,
    verify_gold_line_indices,
    write_json,
)


def _path(project_root: Path, value: str | os.PathLike[str]) -> Path:
    value_path = Path(value)
    return value_path if value_path.is_absolute() else project_root / value_path


def _relative_benchmark(path: Path, project_root: Path) -> str:
    # Manifest paths are relative to ad-detection-model/, matching the plan's
    # examples. Keeping them portable avoids embedding this checkout's prefix.
    return os.path.relpath(path, project_root).replace(os.sep, "/")


def _sha_if_file(path: Path) -> str:
    return file_sha256(path) if path.is_file() else "missing"


def _normalized_show(value: str) -> str:
    return " ".join(value.casefold().replace("’", "'").split())


def _gold_episode_metadata(project_root: Path) -> dict[str, dict[str, Any]]:
    path = project_root / ".." / "benchmarks" / "data" / "episodes.json"
    if not path.exists():
        return {}
    rows = json.loads(path.read_text(encoding="utf-8"))
    return {str(row["slug"]): row for row in rows}


def _build_episode_manifest(project_root: Path) -> tuple[list[dict[str, Any]], dict[str, Any], dict[str, Any]]:
    benchmarks = (project_root / "..").resolve() / "benchmarks"
    ground_truth_path = benchmarks / "ground_truth" / "ads.json"
    top100_path = benchmarks / "data" / "top100" / "manifest.json"
    gold = read_gold_ads(ground_truth_path)
    top100 = read_top100_manifest(top100_path)
    gold_meta = _gold_episode_metadata(project_root)

    gold_transcripts = {}
    for slug in gold:
        transcript_path = benchmarks / "data" / "transcripts" / f"{slug}.segments.jsonl"
        gold_transcripts[slug] = read_transcript(transcript_path, slug)
    verify_gold_line_indices(gold, gold_transcripts)

    top100_shows = {_normalized_show(str(row.get("show", ""))) for row in top100.get("episodes", [])}
    gold_show_names = {
        _normalized_show(str(gold_meta.get(slug, {}).get("show", slug))) for slug in gold
    }
    top100_feed_urls = {
        str(row.get("feedUrl", "")).strip().casefold()
        for row in top100.get("episodes", [])
        if row.get("feedUrl")
    }
    gold_feed_urls = {
        str(gold_meta.get(slug, {}).get("feed_url", "")).strip().casefold()
        for slug in gold
        if gold_meta.get(slug, {}).get("feed_url")
    }
    overlapping_shows = top100_shows.intersection(gold_show_names)
    overlapping_feeds = top100_feed_urls.intersection(gold_feed_urls)
    overlapping_shows.update(
        _normalized_show(str(row.get("show", "")))
        for row in top100.get("episodes", [])
        if str(row.get("feedUrl", "")).strip().casefold() in overlapping_feeds
    )

    episodes: list[dict[str, Any]] = []
    for slug, episode in sorted(gold.items()):
        row = gold_meta.get(slug, {})
        audio = benchmarks / str(row.get("file", f"data/audio/{slug}/episode.mp3"))
        transcript = benchmarks / "data" / "transcripts" / f"{slug}.segments.jsonl"
        episodes.append({
            "slug": slug,
            "show": str(row.get("show", slug)),
            "source": "gold",
            "audio": _relative_benchmark(audio, project_root),
            "transcript": _relative_benchmark(transcript, project_root),
            "durationSec": episode.duration,
            "sha256": _sha_if_file(audio),
            "tier": "gold",
            "split": "test",
            "feedUrl": str(row.get("feed_url", "")),
            "episodeTitle": str(row.get("episode_title", "")),
            "lexical": _relative_benchmark(
                benchmarks / "data" / "analysis" / "lexical_baseline.json", project_root
            ),
        })

    train_shows: set[str] = set()
    dev_shows: set[str] = set()
    candidates = [str(row.get("show", "")) for row in top100.get("episodes", []) if row.get("status", "ready") == "ready"]
    for show in sorted(set(candidates), key=_normalized_show):
        normalized = _normalized_show(show)
        digest = hashlib.sha256(normalized.encode("utf-8")).hexdigest()
        # 15% with the lowest hash values, exactly as specified.
        if int(digest, 16) < (1 << 256) * 15 // 100:
            dev_shows.add(show)
        else:
            train_shows.add(show)
    # This explicit check protects the split if a future chart includes one of
    # the hand-labeled feeds/titles.
    for show in list(train_shows):
        if _normalized_show(show) in overlapping_shows:
            train_shows.remove(show)
            dev_shows.add(show)

    for row in sorted(top100.get("episodes", []), key=lambda value: int(value.get("rank", 0))):
        if row.get("status", "ready") != "ready":
            continue
        slug = str(row.get("slug", ""))
        show = str(row.get("show", ""))
        transcript = benchmarks / str(row.get("transcript", ""))
        audio = benchmarks / str(row.get("audio", ""))
        duration = float(row.get("ffprobe", {}).get("durationSec") or row.get("itunesDurationSec") or 0.0)
        split = "dev" if show in dev_shows else "train"
        episodes.append({
            "slug": slug,
            "show": show,
            "source": "top100",
            "audio": _relative_benchmark(audio, project_root),
            "transcript": _relative_benchmark(transcript, project_root),
            "durationSec": duration,
            "sha256": str(row.get("audioSha256") or _sha_if_file(audio)),
            "tier": "silver",
            "split": split,
            "feedUrl": str(row.get("feedUrl", "")),
            "episodeTitle": str(row.get("episodeTitle", "")),
            "rank": row.get("rank"),
            "lexical": _relative_benchmark(benchmarks / str(row.get("lexical", "")), project_root),
        })

    splits = {
        "test": sorted(slug for slug in gold),
        "dev": sorted(dev_shows, key=_normalized_show),
        "train": sorted(train_shows, key=_normalized_show),
    }
    info = {
        "goldShowOverlap": sorted(overlapping_shows),
        "goldFeedOverlap": sorted(overlapping_feeds),
        "top100ReadyEpisodes": sum(1 for row in top100.get("episodes", []) if row.get("status", "ready") == "ready"),
        "top100FailedEpisodes": sum(1 for row in top100.get("episodes", []) if row.get("status") != "ready"),
    }
    return episodes, splits, info


def import_benchmarks(project_root: str | os.PathLike[str]) -> tuple[Path, Path]:
    root = Path(project_root).resolve()
    episodes, splits, info = _build_episode_manifest(root)
    manifest_dir = root / "data" / "manifests"
    episodes_path = manifest_dir / "episodes.json"
    splits_path = manifest_dir / "splits.json"
    write_json(episodes_path, episodes)
    write_json(splits_path, splits)
    write_sidecar(episodes_path, root, {"stage": "W1", "info": info}, {"episodeCount": len(episodes)})
    write_sidecar(splits_path, root, {"stage": "W1", "info": info})
    print(f"wrote {episodes_path} ({len(episodes)} episodes)")
    print(f"wrote {splits_path} ({len(splits['train'])} train shows, {len(splits['dev'])} dev shows)")
    if info["goldShowOverlap"]:
        print("gold show overlap forced to dev:", ", ".join(info["goldShowOverlap"]))
    return episodes_path, splits_path


def validate_manifests(project_root: str | os.PathLike[str]) -> None:
    root = Path(project_root).resolve()
    episodes = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    splits = json.loads((root / "data/manifests/splits.json").read_text(encoding="utf-8"))
    by_slug = {row["slug"]: row for row in episodes}
    if len(by_slug) != len(episodes):
        raise SchemaError("episodes.json contains duplicate slugs")
    for row in episodes:
        for field in ("slug", "show", "audio", "transcript", "durationSec", "sha256", "tier", "split"):
            if field not in row:
                raise SchemaError(f"episodes.json: {row.get('slug')}: missing {field}")
        if row["split"] == "test" and row["tier"] != "gold":
            raise SchemaError(f"episodes.json: non-gold test row {row['slug']}")
        if row["split"] not in {"train", "dev", "test"}:
            raise SchemaError(f"episodes.json: invalid split {row['split']}")
        transcript = _path(root, row["transcript"])
        if not transcript.exists():
            raise SchemaError(f"episodes.json: transcript missing for {row['slug']}: {transcript}")
    test = set(splits.get("test", []))
    if test != {row["slug"] for row in episodes if row["split"] == "test"}:
        raise SchemaError("splits.json test does not match episodes.json")
    train_shows = set(splits.get("train", []))
    dev_shows = set(splits.get("dev", []))
    if train_shows & dev_shows:
        raise SchemaError("splits.json assigns a show to both train and dev")
    for row in episodes:
        if row["tier"] == "gold":
            if row["split"] != "test":
                raise SchemaError(f"gold episode {row['slug']} is not in test")
            continue
        if row["split"] == "train" and row["show"] not in train_shows:
            raise SchemaError(f"train episode {row['slug']} missing from train show split")
        if row["split"] == "dev" and row["show"] not in dev_shows:
            raise SchemaError(f"dev episode {row['slug']} missing from dev show split")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    importer = sub.add_parser("import-benchmarks")
    importer.add_argument("--project-root", default=".")
    validator = sub.add_parser("validate")
    validator.add_argument("--project-root", default=".")
    args = parser.parse_args()
    if args.command == "import-benchmarks":
        import_benchmarks(args.project_root)
    else:
        validate_manifests(args.project_root)
        print("manifests valid")


if __name__ == "__main__":
    main()
