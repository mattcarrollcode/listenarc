"""Compare v2 manual blocks with frozen lexical blocks after checkpointing."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Iterable, Mapping

from .provenance import write_sidecar
from .schema import AdBlock, SchemaError, read_lexical_output
from .v2 import (
    NOVELTY_IOU,
    V2_LABELS,
    V2_NOVELTY,
    as_ad_blocks,
    episode_rows,
    interval_iou,
    label_stats,
    labels_by_slug,
    project_root,
    read_episode_manifest,
    resolve_path,
    validate_all_labels,
    write_v2_artifact,
)


def _lexical_candidates(root: Path, override: str | None = None) -> list[Path]:
    if override:
        return [resolve_path(root, override)]
    return [
        root / "data" / "generated" / "top100_lexical.json",
        root / "data" / "analysis" / "top100_lexical.json",
        root / "data" / "analysis" / "lexical_baseline.json",
    ]


def load_lexical_map(root: Path, override: str | None = None) -> dict[str, list[AdBlock]]:
    for candidate in _lexical_candidates(root, override):
        if candidate.exists():
            return read_lexical_output(candidate)
    # A manifest can point to a frozen per-episode aggregate in a checkout
    # where the generated convenience file has not been made yet.
    merged: dict[str, list[AdBlock]] = {}
    for row in read_episode_manifest(root):
        value = row.get("lexical")
        if not value:
            continue
        path = resolve_path(root, str(value))
        if not path.exists():
            continue
        loaded = read_lexical_output(path)
        slug = str(row.get("slug", ""))
        if slug in loaded:
            merged[slug] = loaded[slug]
        elif len(loaded) == 1:
            merged[slug] = next(iter(loaded.values()))
    if merged:
        return merged
    raise FileNotFoundError("no frozen lexical output was found for novelty comparison")


def block_novelty(block: AdBlock, lexical_blocks: Iterable[AdBlock]) -> dict[str, Any]:
    """Classify one labeled block against the frozen lexical output.

    ``novel`` is the work order's definition (IoU < 0.5).  That definition
    silently merges two very different situations, so ``novelKind`` separates
    them: a block lexical does not touch at all is signal the model can learn,
    whereas a block lexical *does* find but delimits differently is only a
    boundary dispute.  A corpus whose novelty is mostly the latter teaches
    boundary redrawing, not detection, so both are counted separately.
    """
    candidates = list(lexical_blocks)
    scored = [
        (index, interval_iou(block.start, block.end, candidate.start, candidate.end))
        for index, candidate in enumerate(candidates)
    ]
    best_index, best_iou = max(scored, key=lambda value: value[1], default=(None, 0.0))
    matched = best_iou >= NOVELTY_IOU
    overlap = max(
        (
            max(0.0, min(block.end, candidate.end) - max(block.start, candidate.start))
            for candidate in candidates
        ),
        default=0.0,
    )
    if matched:
        kind = None
    elif overlap <= 0.0:
        kind = "noLexicalOverlap"
    else:
        kind = "boundaryDisagreement"
    return {
        "lexicalFound": matched,
        "novel": not matched,
        "novelKind": kind,
        "lexicalOverlapSec": round(overlap, 3),
        "bestLexicalIoU": round(best_iou, 6),
        "matchedLexicalIndex": best_index if matched else None,
    }


def compute_novelty(
    labels: Iterable[Mapping[str, Any]],
    lexical: Mapping[str, Iterable[AdBlock]],
) -> dict[str, Any]:
    episodes: list[dict[str, Any]] = []
    all_rows = list(labels)
    counts = {
        "episodes": len(all_rows),
        "blocks": 0,
        "novelBlocks": 0,
        "matchedBlocks": 0,
        "novelShare": 0.0,
        "novelPerEpisode": 0.0,
        # novelBlocks split by cause, plus the label-side signals that say
        # whether this corpus contains anything a pattern matcher cannot see.
        "strictNovelBlocks": 0,
        "boundaryDisagreementBlocks": 0,
        "strictNovelShare": 0.0,
        "strictNovelPerEpisode": 0.0,
        "unannouncedBlocks": 0,
        "passBBlocks": 0,
        "byAnnounced": {
            "true": {"blocks": 0, "novelBlocks": 0},
            "false": {"blocks": 0, "novelBlocks": 0},
        },
        "byFoundInPass": {
            "A": {"blocks": 0, "novelBlocks": 0},
            "B": {"blocks": 0, "novelBlocks": 0},
        },
    }
    for entry in all_rows:
        slug = str(entry.get("slug", ""))
        manual_blocks = as_ad_blocks(entry)
        lexical_blocks = list(lexical.get(slug, ()))
        output_blocks: list[dict[str, Any]] = []
        for index, (raw, block) in enumerate(zip(entry.get("blocks", []), manual_blocks)):
            result = block_novelty(block, lexical_blocks)
            result.update({
                "blockIndex": index,
                "startLine": block.start_line,
                "endLine": block.end_line,
                "startSec": block.start,
                "endSec": block.end,
                "announced": bool(raw.get("announced")),
                "foundInPass": str(raw.get("foundInPass")),
            })
            output_blocks.append(result)
            counts["blocks"] += 1
            if result["novel"]:
                counts["novelBlocks"] += 1
                if result["novelKind"] == "noLexicalOverlap":
                    counts["strictNovelBlocks"] += 1
                else:
                    counts["boundaryDisagreementBlocks"] += 1
            else:
                counts["matchedBlocks"] += 1
            if not result["announced"]:
                counts["unannouncedBlocks"] += 1
            if result["foundInPass"] == "B":
                counts["passBBlocks"] += 1
            announced_key = "true" if result["announced"] else "false"
            pass_key = result["foundInPass"]
            counts["byAnnounced"].setdefault(announced_key, {"blocks": 0, "novelBlocks": 0})
            counts["byFoundInPass"].setdefault(pass_key, {"blocks": 0, "novelBlocks": 0})
            counts["byAnnounced"][announced_key]["blocks"] += 1
            counts["byAnnounced"][announced_key]["novelBlocks"] += int(result["novel"])
            counts["byFoundInPass"][pass_key]["blocks"] += 1
            counts["byFoundInPass"][pass_key]["novelBlocks"] += int(result["novel"])
        episodes.append({
            "slug": slug,
            "lexicalBlocks": len(lexical_blocks),
            "manualBlocks": len(manual_blocks),
            "blocks": output_blocks,
        })
    counts["novelShare"] = counts["novelBlocks"] / counts["blocks"] if counts["blocks"] else 0.0
    counts["novelPerEpisode"] = counts["novelBlocks"] / counts["episodes"] if counts["episodes"] else 0.0
    counts["strictNovelShare"] = counts["strictNovelBlocks"] / counts["blocks"] if counts["blocks"] else 0.0
    counts["strictNovelPerEpisode"] = (
        counts["strictNovelBlocks"] / counts["episodes"] if counts["episodes"] else 0.0
    )
    return {
        "schemaVersion": 2,
        "iouThreshold": NOVELTY_IOU,
        "episodes": episodes,
        "bySlug": {row["slug"]: row["blocks"] for row in episodes},
        "counts": counts,
    }


def corpus_gate(
    labels: Iterable[Mapping[str, Any]],
    novelty: Mapping[str, Any],
    *,
    minimum_episodes: int = 30,
    minimum_novel_share: float = 0.30,
    minimum_novel_per_episode: float = 0.5,
    maximum_ad_free_rate: float = 0.10,
    minimum_unannounced_share: float = 0.05,
) -> dict[str, Any]:
    """Apply the W3/W4 corpus gate.

    The first three checks are the work order's, unchanged.  Two are added:

    ``episodeCount`` refuses to report a verdict on a partial tranche — the
    thresholds are ratios, so three episodes could otherwise "pass" a gate
    defined over thirty.

    ``unannouncedShare`` encodes the rule stated in the labeling protocol but
    left out of the numeric gate: a corpus whose blocks are all announced is one
    the lexical detector can already see in principle, and training on it cannot
    produce the capability this project exists to add.
    """
    rows = list(labels)
    counts = dict(novelty.get("counts", {}))
    ad_free = sum(bool(row.get("adFree")) for row in rows)
    ad_free_rate = ad_free / len(rows) if rows else 0.0
    novel_share = float(counts.get("novelShare", 0.0))
    novel_per_episode = float(counts.get("novelPerEpisode", 0.0))
    blocks = int(counts.get("blocks", 0))
    unannounced = int(counts.get("unannouncedBlocks", 0))
    unannounced_share = unannounced / blocks if blocks else 0.0
    checks = {
        "episodeCount": len(rows) >= minimum_episodes,
        "novelShare": novel_share >= minimum_novel_share,
        "novelPerEpisode": novel_per_episode >= minimum_novel_per_episode,
        "adFreeRate": ad_free_rate <= maximum_ad_free_rate,
        "unannouncedShare": unannounced_share >= minimum_unannounced_share,
    }
    return {
        "episodes": len(rows),
        "blocks": blocks,
        "novelBlocks": int(counts.get("novelBlocks", 0)),
        "novelShare": novel_share,
        "novelPerEpisode": novel_per_episode,
        "strictNovelBlocks": int(counts.get("strictNovelBlocks", 0)),
        "strictNovelShare": float(counts.get("strictNovelShare", 0.0)),
        "boundaryDisagreementBlocks": int(counts.get("boundaryDisagreementBlocks", 0)),
        "unannouncedBlocks": unannounced,
        "unannouncedShare": unannounced_share,
        "passBBlocks": int(counts.get("passBBlocks", 0)),
        "adFreeEpisodes": ad_free,
        "adFreeRate": ad_free_rate,
        "thresholds": {
            "episodes": minimum_episodes,
            "novelShare": minimum_novel_share,
            "novelPerEpisode": minimum_novel_per_episode,
            "adFreeRate": maximum_ad_free_rate,
            "unannouncedShare": minimum_unannounced_share,
        },
        "checks": checks,
        "pass": all(checks.values()),
    }


def _select_rows(root: Path, labels: list[dict[str, Any]], limit: int | None) -> list[dict[str, Any]]:
    order = {str(row["slug"]): index for index, row in enumerate(episode_rows(root, source="top100"))}
    silver = [row for row in labels if str(row.get("slug")) in order]
    silver.sort(key=lambda row: order[str(row["slug"])])
    return silver[:limit] if limit is not None else silver


def run(root: Path, *, labels_path: str = V2_LABELS, output: str = V2_NOVELTY, lexical_path: str | None = None, limit: int | None = None) -> dict[str, Any]:
    all_labels = validate_all_labels(root, labels=labels_path)
    selected = _select_rows(root, all_labels, limit)
    lexical = load_lexical_map(root, lexical_path)
    payload = compute_novelty(selected, lexical)
    payload["labelsPath"] = str(resolve_path(root, labels_path))
    payload["lexicalPath"] = lexical_path or "auto"
    payload["gate"] = corpus_gate(selected, payload)
    write_v2_artifact(output, payload, root, {"stage": "W3/W4 novelty", "labels": labels_path})
    return payload


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--labels", default=V2_LABELS)
    parser.add_argument("--output", default=V2_NOVELTY)
    parser.add_argument("--lexical")
    parser.add_argument("--limit", type=int, help="only the first N silver episodes, for W3")
    args = parser.parse_args(argv)
    root = project_root(args.project_root)
    payload = run(root, labels_path=args.labels, output=args.output, lexical_path=args.lexical, limit=args.limit)
    print(json.dumps({"counts": payload["counts"], "gate": payload["gate"]}, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
