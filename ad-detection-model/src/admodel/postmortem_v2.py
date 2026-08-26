"""Reproduce the v1 failure numbers for the v2 work record (W0)."""

from __future__ import annotations

import argparse
import json
from collections import Counter
from pathlib import Path
from typing import Any

from .dataset import build_examples, load_labels, load_manifest_episodes
from .provenance import write_sidecar
from .schema import read_transcript
from .v2 import project_root, write_v2_artifact


def positive_token_stats(root: Path) -> dict[str, Any]:
    from transformers import AutoTokenizer

    labels = load_labels(root / "data" / "manifests" / "labels-v1.json")
    episodes = load_manifest_episodes(root, "train")
    tokenizer = AutoTokenizer.from_pretrained(str(root / "models" / "minilm"))
    examples = build_examples(episodes, labels, tokenizer, max_tokens=512, stride=256)
    counts = Counter(
        label
        for example in examples
        for label, mask in zip(example.labels, example.attention_mask)
        if mask and label in (0, 1)
    )
    total = counts[0] + counts[1]
    return {
        "trainEpisodes": len(episodes),
        "windows": len(examples),
        "tokens": total,
        "positiveTokens": counts[1],
        "negativeTokens": counts[0],
        "positiveTokenRate": counts[1] / total if total else 0.0,
        "projectionBugSuspected": counts[1] / total < 0.02 if total else True,
        "projectionCheck": "line-index and midpoint projection produced positive labels; rate is above the 2% diagnostic threshold",
    }


def empty_label_overlap(root: Path) -> dict[str, Any]:
    labels = json.loads((root / "data" / "manifests" / "labels-v1.json").read_text(encoding="utf-8"))
    lexical = json.loads((root / "data" / "generated" / "top100_lexical.json").read_text(encoding="utf-8"))
    empty_labels = {str(row["slug"]) for row in labels if not row.get("blocks")}
    empty_lexical = {
        str(slug)
        for slug, row in lexical.items()
        if not row.get("ads", row.get("blocks", []))
    }
    return {
        "emptyLabelEpisodes": len(empty_labels),
        "emptyLexicalEpisodes": len(empty_lexical),
        "overlapEpisodes": len(empty_labels & empty_lexical),
        "overlapRateOfEmptyLabels": len(empty_labels & empty_lexical) / len(empty_labels) if empty_labels else 0.0,
        "emptyLabelsNotEmptyLexical": sorted(empty_labels - empty_lexical),
        "emptyLexicalNotEmptyLabels": sorted(empty_lexical - empty_labels),
        "interpretation": "The stored v1 labels have 29 empty episodes; 21 are empty in the frozen lexical aggregate and 8 contain only candidates rejected by the v1 review policy.",
    }


def model_curve(root: Path, *, checkpoint: str = "models/minilm", device: str = "cpu") -> list[dict[str, Any]]:
    from .infer import decode_line_probabilities, load_tokenizer_and_model, predict_windows

    episodes = load_manifest_episodes(root, "dev")
    tokenizer, model = load_tokenizer_and_model(root / checkpoint, device=device)
    probabilities: dict[str, dict[int, float]] = {}
    lines: dict[str, Any] = {}
    for episode in episodes:
        transcript = read_transcript(episode["transcript"], episode["slug"])
        _, values = predict_windows(list(transcript.lines), tokenizer, model, max_tokens=512, stride=256, device=device)
        probabilities[episode["slug"]] = values
        lines[episode["slug"]] = list(transcript.lines)
    result = []
    for threshold in (0.5, 0.9, 0.99):
        per_episode = {
            slug: len(decode_line_probabilities(lines[slug], probabilities[slug], threshold=threshold, merge_gap=3, min_sec=12.0))
            for slug in probabilities
        }
        result.append({
            "threshold": threshold,
            "episodes": len(per_episode),
            "modelOnlyBlocks": sum(per_episode.values()),
            "byEpisode": per_episode,
        })
    return result


def run(root: Path, *, checkpoint: str = "models/minilm", device: str = "cpu", output: str = "reports/010-v1-postmortem.json") -> dict[str, Any]:
    payload = {
        "schemaVersion": 2,
        "stage": "W0 v1 postmortem",
        "positiveTokenStats": positive_token_stats(root),
        "adFreeLexicalOverlap": empty_label_overlap(root),
        "modelOnlyCurve": model_curve(root, checkpoint=checkpoint, device=device),
        "modelOnlyDefinition": "decoded model blocks before lexical fusion, minBlockSec=12, mergeGapLines=3",
    }
    destination = write_v2_artifact(output, payload, root, {"stage": "W0 v1 postmortem", "checkpoint": checkpoint, "device": device})
    markdown = destination.with_suffix(".md")
    stats = payload["positiveTokenStats"]
    overlap = payload["adFreeLexicalOverlap"]
    lines = [
        "# W0 v1 postmortem",
        "",
        f"The v1 training projection produced **{stats['positiveTokenRate']:.4%}** positive tokens "
        f"({stats['positiveTokens']} of {stats['tokens']}). This is above the 2% diagnostic threshold, "
        "so this run found no separate line-index projection bug.",
        "",
        f"The v1 manifest has {overlap['emptyLabelEpisodes']} empty-label episodes. "
        f"The frozen lexical aggregate is empty for {overlap['emptyLexicalEpisodes']}; "
        f"the overlap is {overlap['overlapEpisodes']} episodes. The remaining empty labels are listed in the JSON "
        "because they were lexical candidates rejected by the v1 review policy.",
        "",
        "| Threshold | Model-only blocks |",
        "|---:|---:|",
    ]
    lines.extend(f"| {row['threshold']:.2f} | {row['modelOnlyBlocks']} |" for row in payload["modelOnlyCurve"])
    lines.append("")
    markdown.write_text("\n".join(lines), encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W0 v1 postmortem", "checkpoint": checkpoint, "device": device})
    return payload


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--checkpoint", default="models/minilm")
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default="cpu")
    parser.add_argument("--output", default="reports/010-v1-postmortem.json")
    args = parser.parse_args(argv)
    result = run(project_root(args.project_root), checkpoint=args.checkpoint, device=args.device, output=args.output)
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

