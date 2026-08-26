"""Write the W3 tranche and W4 corpus acceptance reports."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

from .novelty import corpus_gate
from .provenance import write_sidecar
from .schema import read_transcript
from .v2 import V2_LABELS, V2_NOVELTY, as_ad_blocks, episode_by_slug, label_stats, labels_by_slug, project_root, read_episode_manifest, resolve_path, validate_all_labels, write_v2_artifact


def _novel_rows(payload: dict[str, Any]) -> list[dict[str, Any]]:
    return [block for episode in payload.get("episodes", []) for block in episode.get("blocks", []) if block.get("novel")]


def _excerpt(root: Path, slug: str, block: dict[str, Any]) -> str:
    row = episode_by_slug(root, slug)
    transcript = read_transcript(resolve_path(root, str(row["transcript"])), slug)
    start = int(block["startLine"])
    end = int(block["endLine"])
    return "\n".join(f"[{line.index}] {line.text}" for line in transcript.lines[start : end + 1])


def write_tranche1(
    root: Path,
    *,
    labels_path: str = V2_LABELS,
    novelty_path: str = V2_NOVELTY,
    output: str = "reports/012-tranche1.json",
) -> dict[str, Any]:
    labels = labels_by_slug(root, labels_path)
    novelty = json.loads(resolve_path(root, novelty_path).read_text(encoding="utf-8"))
    selected_slugs = [str(row["slug"]) for row in novelty.get("episodes", [])]
    selected = [labels[slug] for slug in selected_slugs if slug in labels]
    gate = corpus_gate(selected, novelty)
    novel = _novel_rows(novelty)
    excerpts = [
        {"slug": str(next(episode["slug"] for episode in novelty["episodes"] if block in episode.get("blocks", []))), "block": block}
        for block in novel[:3]
    ]
    for item in excerpts:
        item["text"] = _excerpt(root, item["slug"], item["block"])
    payload = {
        "schemaVersion": 2,
        "stage": "W3 tranche 1",
        "requiredEpisodes": 30,
        "episodes": len(selected),
        "gate": gate,
        "novelByAnnounced": novelty.get("counts", {}).get("byAnnounced", {}),
        "novelByFoundInPass": novelty.get("counts", {}).get("byFoundInPass", {}),
        "novelExcerpts": excerpts,
        "pass": len(selected) == 30 and gate.get("pass", False) and len(excerpts) >= 3,
    }
    destination = write_v2_artifact(output, payload, root, {"stage": "W3 tranche1-v2"})
    markdown = destination.with_suffix(".md")
    lines = [
        "# W3 tranche 1 v2",
        "",
        f"Episodes: **{gate['episodes']}**; blocks: **{gate['blocks']}**; novel blocks: **{gate['novelBlocks']}**.",
        "",
        f"Novel share: **{gate['novelShare']:.4f}**; novel blocks/episode: **{gate['novelPerEpisode']:.4f}**; "
        f"ad-free rate: **{gate['adFreeRate']:.4f}**.",
        "",
        "Novelty decomposed — a block lexical never touches is signal the model "
        "can learn; a block lexical finds but delimits differently is only a "
        "boundary dispute, and a corpus made mostly of those teaches boundary "
        "redrawing rather than detection:",
        "",
        f"- No lexical overlap at all: **{gate['strictNovelBlocks']}** "
        f"(**{gate['strictNovelShare']:.4f}** of all blocks)",
        f"- Boundary disagreement only: **{gate['boundaryDisagreementBlocks']}**",
        f"- Unannounced blocks: **{gate['unannouncedBlocks']}** "
        f"(**{gate['unannouncedShare']:.4f}**); found in Pass B: **{gate['passBBlocks']}**",
        "",
        f"Gate: **{'PASS' if payload['pass'] else 'FAIL'}** — checks: {gate['checks']}",
        f"Required tranche size: **30**; observed: **{len(selected)}**.",
        "",
        "## Novel-block excerpts",
        "",
    ]
    for item in excerpts:
        lines.extend([f"### {item['slug']} block {item['block']['blockIndex']}", "```text", item["text"], "```", ""])
    markdown.write_text("\n".join(lines), encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W3 tranche1-v2"})
    return payload


def write_corpus_report(
    root: Path,
    *,
    labels_path: str = V2_LABELS,
    novelty_path: str = V2_NOVELTY,
    splits_path: str = "data/manifests/splits-v2.json",
    consistency_path: str = "reports/013-corpus-v2-consistency.json",
    output: str = "reports/013-corpus-v2.json",
) -> dict[str, Any]:
    labels = validate_all_labels(root, labels=labels_path)
    silver_rows = [row for row in labels if any(str(item.get("slug")) == str(row.get("slug")) and item.get("tier") == "silver" for item in read_episode_manifest(root))]
    novelty = json.loads(resolve_path(root, novelty_path).read_text(encoding="utf-8"))
    consistency_file = resolve_path(root, consistency_path)
    consistency = json.loads(consistency_file.read_text(encoding="utf-8")) if consistency_file.exists() else {"status": "missing", "pass": False}
    splits = json.loads(resolve_path(root, splits_path).read_text(encoding="utf-8"))
    stats = label_stats(silver_rows)
    gate = corpus_gate(silver_rows, novelty)
    novelty_episode_count = len(novelty.get("episodes", []))
    payload = {
        "schemaVersion": 2,
        "stage": "W4 corpus-v2",
        "labelStats": stats,
        "gate": gate,
        "consistency": consistency,
        "splits": {
            "testEpisodes": len(splits.get("test", [])),
            "devShows": len(splits.get("dev", [])),
            "trainShows": len(splits.get("train", [])),
        },
        "labelsCover99Silver": len(silver_rows) == 99,
        "noveltyCovers99Silver": novelty_episode_count == 99,
        "pass": (
            len(silver_rows) == 99
            and novelty_episode_count == 99
            and gate.get("pass", False)
            and consistency.get("pass", False)
        ),
    }
    destination = write_v2_artifact(output, payload, root, {"stage": "W4 corpus-v2"})
    markdown = destination.with_suffix(".md")
    lines = [
        "# W4 corpus v2",
        "",
        f"Episodes: **{stats['episodes']}**; blocks: **{stats['blocks']}**; novel blocks: **{gate['novelBlocks']}**; "
        f"ad-free rate: **{stats['adFreeRate']:.4f}**.",
        "",
        f"Announced: {stats['announced']}; found in pass: {stats['foundInPass']}.",
        "",
        f"Novel share: **{gate['novelShare']:.4f}**; novel/episode: **{gate['novelPerEpisode']:.4f}**.",
        f"Of those, **{gate['strictNovelBlocks']}** have no lexical overlap at all "
        f"(**{gate['strictNovelShare']:.4f}** of blocks) and "
        f"**{gate['boundaryDisagreementBlocks']}** are boundary disagreements.",
        f"Unannounced blocks: **{gate['unannouncedBlocks']}** "
        f"(**{gate['unannouncedShare']:.4f}**); found in Pass B: **{gate['passBBlocks']}**.",
        f"Consistency F1: **{consistency.get('f1', '—')}**.",
        f"Novelty coverage: **{novelty_episode_count}/99** silver episodes.",
        "",
        f"Splits: {payload['splits']}.",
        "",
        f"Verdict: **{'PASS' if payload['pass'] else 'FAIL'}**",
        "",
    ]
    markdown.write_text("\n".join(lines), encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W4 corpus-v2"})
    return payload


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("tranche1", "corpus"))
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--labels", default=V2_LABELS)
    parser.add_argument("--novelty", default=V2_NOVELTY)
    parser.add_argument("--splits", default="data/manifests/splits-v2.json")
    parser.add_argument("--consistency", default="reports/013-corpus-v2-consistency.json")
    parser.add_argument("--output")
    args = parser.parse_args(argv)
    root = project_root(args.project_root)
    if args.command == "tranche1":
        result = write_tranche1(root, labels_path=args.labels, novelty_path=args.novelty, output=args.output or "reports/012-tranche1.json")
    else:
        result = write_corpus_report(root, labels_path=args.labels, novelty_path=args.novelty, splits_path=args.splits, consistency_path=args.consistency, output=args.output or "reports/013-corpus-v2.json")
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if result.get("pass") else 1


if __name__ == "__main__":
    raise SystemExit(main())
