"""Build the v2 show-disjoint train/dev/test split."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
from typing import Any

from .schema import SchemaError
from .v2 import V2_SPLITS, episode_rows, project_root, read_episode_manifest, resolve_path, write_v2_artifact


def normalized_show(value: str) -> str:
    return " ".join(str(value).casefold().replace("’", "'").split())


def _gold_metadata(root: Path) -> dict[str, dict[str, Any]]:
    rows = read_episode_manifest(root)
    return {str(row["slug"]): row for row in rows if row.get("tier") == "gold"}


def _hash_is_dev(show: str) -> bool:
    digest = int(hashlib.sha256(normalized_show(show).encode("utf-8")).hexdigest(), 16)
    return digest < (1 << 256) * 15 // 100


def build_splits_v2(root: Path, *, require_complete: bool = True) -> tuple[dict[str, list[str]], dict[str, Any]]:
    rows = read_episode_manifest(root)
    silver = [row for row in rows if row.get("tier") == "silver" and row.get("source") == "top100"]
    gold = [row for row in rows if row.get("tier") == "gold"]
    silver_shows = {str(row.get("show", "")): row for row in silver}
    if require_complete:
        labels_path = root / "data" / "manifests" / "labels-v2.json"
        if not labels_path.exists():
            raise SchemaError("W4 requires labels-v2.json covering all silver episodes")
        labels = json.loads(labels_path.read_text(encoding="utf-8"))
        labeled = {str(row.get("slug")) for row in labels if isinstance(row, dict)}
        missing = sorted(str(row.get("slug")) for row in silver if str(row.get("slug")) not in labeled)
        if missing:
            raise SchemaError(f"W4 labels-v2 is incomplete: {len(missing)} silver episodes remain")

    gold_shows = {normalized_show(str(row.get("show", ""))) for row in gold}
    gold_feeds = {
        str(row.get("feedUrl", "")).strip().casefold()
        for row in gold
        if str(row.get("feedUrl", "")).strip()
    }
    forced_dev: set[str] = set()
    for row in silver:
        show = str(row.get("show", ""))
        feed = str(row.get("feedUrl", "")).strip().casefold()
        if normalized_show(show) in gold_shows or (feed and feed in gold_feeds):
            forced_dev.add(show)

    train: list[str] = []
    dev: list[str] = []
    for show in sorted(silver_shows, key=normalized_show):
        if show in forced_dev or _hash_is_dev(show):
            dev.append(show)
        else:
            train.append(show)
    payload = {
        # dev/train are show names, which is what dataset.py matches on. test is
        # kept as gold episode slugs because the gold regression addresses those
        # four episodes directly; testShows carries the same set as show names so
        # every list can also be read show-wise.
        "test": sorted(str(row.get("slug")) for row in gold),
        "testShows": sorted({str(row.get("show", "")) for row in gold}, key=normalized_show),
        "dev": dev,
        "train": train,
    }
    info = {
        "silverEpisodes": len(silver),
        "silverShows": len(silver_shows),
        "goldEpisodes": len(gold),
        "devShows": len(dev),
        "trainShows": len(train),
        "forcedDevShows": sorted(forced_dev, key=normalized_show),
        "rule": "sha256(normalized show), lowest 15 percent to dev; gold-overlap shows forced to dev",
    }
    return payload, info


def run(root: Path, *, output: str = V2_SPLITS, require_complete: bool = True) -> dict[str, Any]:
    payload, info = build_splits_v2(root, require_complete=require_complete)
    write_v2_artifact(output, payload, root, {"stage": "W4 splits-v2", "info": info})
    return {"splits": payload, "info": info}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--output", default=V2_SPLITS)
    parser.add_argument("--allow-incomplete", action="store_true")
    args = parser.parse_args(argv)
    result = run(
        project_root(args.project_root),
        output=args.output,
        require_complete=not args.allow_incomplete,
    )
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

