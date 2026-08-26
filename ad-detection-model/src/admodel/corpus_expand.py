"""W5 corpus extension and deterministic drift checks.

The network/transcription scripts in ``benchmarks/scripts`` remain frozen. This
module consumes their manifests and performs only the model-corpus bookkeeping.
"""

from __future__ import annotations

import argparse
import json
import random
from pathlib import Path
from typing import Any, Iterable, Mapping

from .labeler import calibration_metrics, chunk_transcript, parse_response_payload
from .provenance import write_sidecar
from .schema import AdBlock, read_transcript, write_json


def show_split(shows: Iterable[str], *, forced_dev: Iterable[str] = ()) -> tuple[list[str], list[str]]:
    import hashlib

    forced = {str(value).casefold() for value in forced_dev}
    train, dev = [], []
    for show in sorted(set(str(value) for value in shows), key=str.casefold):
        digest = int(hashlib.sha256(show.casefold().encode("utf-8")).hexdigest(), 16)
        if show.casefold() in forced or digest < (1 << 256) * 15 // 100:
            dev.append(show)
        else:
            train.append(show)
    return train, dev


def merge_episode_manifests(
    existing: Iterable[Mapping[str, Any]],
    additions: Iterable[Mapping[str, Any]],
    *,
    project_root: str | Path,
) -> list[dict[str, Any]]:
    """Merge ready rows by slug, retaining the first row's provenance."""
    by_slug = {str(row["slug"]): dict(row) for row in existing}
    for row in additions:
        slug = str(row.get("slug", ""))
        if not slug:
            continue
        if slug in by_slug:
            continue
        copied = dict(row)
        copied.setdefault("tier", "silver")
        copied.setdefault("split", "train")
        by_slug[slug] = copied
    rows = list(by_slug.values())
    gold_feed_urls = {
        str(row.get("feedUrl", "")).strip().casefold()
        for row in rows
        if row.get("tier") == "gold" and row.get("feedUrl")
    }
    forced_feed_shows = [
        row.get("show", "")
        for row in rows
        if str(row.get("feedUrl", "")).strip().casefold() in gold_feed_urls
    ]
    train, dev = show_split(
        [row.get("show", "") for row in rows if row.get("tier") == "silver"],
        forced_dev=[
            row.get("show", "") for row in rows if row.get("source") == "gold"
        ] + forced_feed_shows,
    )
    for row in rows:
        if row.get("tier") == "gold":
            row["split"] = "test"
        else:
            row["split"] = "dev" if row.get("show") in dev else "train"
    return sorted(rows, key=lambda row: (row.get("split", ""), row.get("show", "").casefold(), row.get("slug", "")))


def drift_agreement(first_pass: Mapping[str, Iterable[AdBlock]], verification_pass: Mapping[str, Iterable[AdBlock]]) -> dict[str, Any]:
    rows = []
    matches = 0
    total = 0
    for slug in sorted(set(first_pass) | set(verification_pass)):
        left = list(first_pass.get(slug, []))
        right = list(verification_pass.get(slug, []))
        used: set[int] = set()
        episode_matches = 0
        for candidate in left:
            overlaps = [
                (index, max(0.0, min(candidate.end, other.end) - max(candidate.start, other.start)) /
                 max(candidate.duration + other.duration - max(0.0, min(candidate.end, other.end) - max(candidate.start, other.start)), 1e-9))
                for index, other in enumerate(right) if index not in used
            ]
            if overlaps and max(overlaps, key=lambda value: value[1])[1] >= 0.5:
                used.add(max(overlaps, key=lambda value: value[1])[0])
                episode_matches += 1
        total += max(len(left), len(right))
        matches += episode_matches
        rows.append({"slug": slug, "firstPassBlocks": len(left), "verificationBlocks": len(right), "iouMatches": episode_matches})
    return {"agreement": matches / total if total else 1.0, "matched": matches, "compared": total, "episodes": rows}


def random_drift_sample(labels: Mapping[str, Iterable[AdBlock]], *, count: int = 5, seed: int = 42) -> list[str]:
    values = sorted(labels)
    random.Random(seed).shuffle(values)
    return sorted(values[:count])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    merge = sub.add_parser("merge")
    merge.add_argument("--project-root", default=".")
    merge.add_argument("--additions", required=True)
    merge.add_argument("--output", default="data/manifests/episodes.json")
    drift = sub.add_parser("drift")
    drift.add_argument("--project-root", default=".")
    drift.add_argument("--first-pass", required=True)
    drift.add_argument("--verification-pass", required=True)
    drift.add_argument("--output", default="reports/005-drift-check.json")
    drift.add_argument("--sample-count", type=int, default=5)
    args = parser.parse_args()
    root = Path(args.project_root).resolve()
    if args.command == "merge":
        existing = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
        additions_path = Path(args.additions)
        if not additions_path.is_absolute():
            additions_path = root / additions_path
        additions = json.loads(additions_path.read_text(encoding="utf-8"))
        output = root / args.output
        merged = merge_episode_manifests(existing, additions, project_root=root)
        write_json(output, merged)
        train, dev = show_split(
            [row.get("show", "") for row in merged if row.get("tier") == "silver"],
            forced_dev=[
                row.get("show", "") for row in merged if row.get("tier") == "gold"
            ] + [
                row.get("show", "") for row in merged
                if str(row.get("feedUrl", "")).strip().casefold() in {
                    str(gold.get("feedUrl", "")).strip().casefold()
                    for gold in merged if gold.get("tier") == "gold" and gold.get("feedUrl")
                }
            ],
        )
        splits = {
            "test": sorted(row["slug"] for row in merged if row.get("split") == "test"),
            "train": train,
            "dev": dev,
        }
        write_json(root / "data/manifests/splits.json", splits)
        write_sidecar(output, root, {"stage": "W5"})
        write_sidecar(root / "data/manifests/splits.json", root, {"stage": "W5"})
    else:
        first_raw = json.loads(Path(args.first_pass).read_text(encoding="utf-8"))
        verify_raw = json.loads(Path(args.verification_pass).read_text(encoding="utf-8"))
        # Accept the same labels-v1 list shape as well as slug-keyed maps.
        def normalize(value: Any) -> dict[str, list[AdBlock]]:
            rows = value if isinstance(value, list) else [{"slug": key, **item} for key, item in value.items()]
            return {str(row["slug"]): [AdBlock(start=b["startSec"], end=b["endSec"]) for b in row.get("blocks", [])] for row in rows}
        first = normalize(first_raw)
        verification = normalize(verify_raw)
        sample = random_drift_sample(first, count=max(0, args.sample_count))
        report = drift_agreement(
            {slug: first.get(slug, []) for slug in sample},
            {slug: verification.get(slug, []) for slug in sample},
        )
        report["sampleSlugs"] = sample
        report["sampleCount"] = len(sample)
        output = root / args.output
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        write_sidecar(output, root, {"stage": "W5 drift"})
        print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
