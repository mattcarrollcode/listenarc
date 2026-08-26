"""Score the deterministic five-episode v2 consistency re-label sample."""

from __future__ import annotations

import argparse
import json
import random
from pathlib import Path
from typing import Any, Iterable, Mapping

from .provenance import write_sidecar
from .schema import AdBlock
from .v2 import V2_LABELS, as_ad_blocks, interval_iou, labels_by_slug, project_root, read_episode_manifest, resolve_path, write_v2_artifact


def choose_sample(root: Path, *, count: int = 5, seed: int = 42) -> list[str]:
    slugs = sorted(
        str(row["slug"])
        for row in read_episode_manifest(root)
        if row.get("tier") == "silver" and row.get("source") == "top100"
    )
    rng = random.Random(seed)
    rng.shuffle(slugs)
    return sorted(slugs[:count])


def pair_f1(left: Iterable[AdBlock], right: Iterable[AdBlock], threshold: float = 0.5) -> dict[str, Any]:
    first = list(left)
    second = list(right)
    used: set[int] = set()
    matches: list[dict[str, Any]] = []
    for first_index, candidate in enumerate(first):
        options = [
            (index, interval_iou(candidate.start, candidate.end, other.start, other.end))
            for index, other in enumerate(second)
            if index not in used
        ]
        if not options:
            continue
        index, score = max(options, key=lambda value: value[1])
        if score >= threshold:
            used.add(index)
            matches.append({"leftIndex": first_index, "rightIndex": index, "iou": round(score, 6)})
    tp = len(matches)
    fp = len(first) - tp
    fn = len(second) - tp
    precision = tp / (tp + fp) if tp + fp else 1.0
    recall = tp / (tp + fn) if tp + fn else 1.0
    f1 = 2.0 * precision * recall / (precision + recall) if precision + recall else 1.0
    return {
        "precision": precision,
        "recall": recall,
        "f1": f1,
        "leftBlocks": len(first),
        "rightBlocks": len(second),
        "matches": matches,
    }


def run(
    root: Path,
    *,
    first_labels: str = V2_LABELS,
    relabels: str,
    output: str = "reports/013-corpus-v2-consistency.json",
    count: int = 5,
    seed: int = 42,
) -> dict[str, Any]:
    first = labels_by_slug(root, first_labels)
    second = labels_by_slug(root, relabels)
    sample = choose_sample(root, count=count, seed=seed)
    rows = []
    for slug in sample:
        if slug not in first or slug not in second:
            raise RuntimeError(f"consistency sample is missing {slug}")
        score = pair_f1(as_ad_blocks(first[slug]), as_ad_blocks(second[slug]))
        rows.append({"slug": slug, **score})
    total_left = sum(row["leftBlocks"] for row in rows)
    total_right = sum(row["rightBlocks"] for row in rows)
    matched = sum(len(row["matches"]) for row in rows)
    precision = matched / total_left if total_left else 1.0
    recall = matched / total_right if total_right else 1.0
    f1 = 2.0 * precision * recall / (precision + recall) if precision + recall else 1.0
    payload = {
        "schemaVersion": 2,
        "seed": seed,
        "sampleCount": len(sample),
        "sampleSlugs": sample,
        "episodes": rows,
        "precision": precision,
        "recall": recall,
        "f1": f1,
        "bar": 0.85,
        "pass": f1 >= 0.85,
        "firstLabels": str(resolve_path(root, first_labels)),
        "relabelLabels": str(resolve_path(root, relabels)),
    }
    write_v2_artifact(output, payload, root, {"stage": "W4 consistency-v2"})
    return payload


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--first-labels", default=V2_LABELS)
    parser.add_argument("--relabels", required=True)
    parser.add_argument("--output", default="reports/013-corpus-v2-consistency.json")
    parser.add_argument("--count", type=int, default=5)
    parser.add_argument("--seed", type=int, default=42)
    args = parser.parse_args(argv)
    result = run(
        project_root(args.project_root),
        first_labels=args.first_labels,
        relabels=args.relabels,
        output=args.output,
        count=args.count,
        seed=args.seed,
    )
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

