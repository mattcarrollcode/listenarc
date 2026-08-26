"""W7 development τ selection and one-shot gold evaluation."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

from .fuse import fuse_episode, select_threshold
from .infer import decode_line_probabilities, predict_windows, load_tokenizer_and_model
from .lexical import lexical_predictions_for_manifest, load_stored
from .provenance import write_sidecar
from .report import render_report
from .schema import AdBlock, GoldEpisode, read_gold_ads, read_transcript
from .score import block_miss_count, boundary_percentiles, report as score_report


def _labels(root: Path) -> dict[str, GoldEpisode]:
    rows = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    labels = json.loads((root / "data/manifests/labels-v1.json").read_text(encoding="utf-8"))
    by_slug = {row["slug"]: row for row in labels}
    return {
        row["slug"]: GoldEpisode(
            row["slug"], float(row["durationSec"]), tuple(
                AdBlock(start=value["startSec"], end=value["endSec"], start_line=value.get("startLine"), end_line=value.get("endLine"))
                for value in by_slug.get(row["slug"], {}).get("blocks", [])
            )
        )
        for row in rows if row.get("split") == "dev"
    }


def _rows(root: Path, split: str) -> list[dict[str, Any]]:
    rows = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    return [row for row in rows if row.get("split") == split]


def evaluate(
    root: Path,
    checkpoint: Path,
    *,
    base_config: dict[str, Any],
    device: str = "mps",
) -> dict[str, Any]:
    tokenizer, model = load_tokenizer_and_model(checkpoint, device=device)
    lexical_path = root / "data/generated/top100_lexical.json"
    if not lexical_path.exists():
        lexical_path = root / "data/analysis/top100_lexical.json"
    lexical = (
        load_stored(lexical_path)
        if lexical_path.exists()
        else lexical_predictions_for_manifest(root, {"episodes": json.loads((root / "data/manifests/episodes.json").read_text())})
    )
    gold_lexical_path = root / "data/analysis/lexical_baseline.json"
    if gold_lexical_path.exists():
        lexical.update(load_stored(gold_lexical_path))
    dev_gold = _labels(root)
    dev_rows = _rows(root, "dev")
    dev_probs: dict[str, dict[int, float]] = {}
    dev_lines: dict[str, list[Any]] = {}
    for row in dev_rows:
        transcript = read_transcript(root / row["transcript"], row["slug"])
        _, probabilities = predict_windows(transcript.lines, tokenizer, model, max_tokens=base_config["windowTokens"], stride=base_config["strideTokens"], device=device)
        dev_probs[row["slug"]] = probabilities
        dev_lines[row["slug"]] = list(transcript.lines)
    selection = select_threshold(dev_gold, dev_probs, lexical, dev_lines)
    remediation: dict[str, Any] = {"attempted": False, "reason": "none"}
    if selection["flaggedNoZero"]:
        # Bounded W7 precision remediation: raise only minSec, and select τ
        # once more. No further tuning is permitted by the work order.
        stricter = select_threshold(dev_gold, dev_probs, lexical, dev_lines, min_sec=12.0)
        selection = stricter
        remediation = {"attempted": True, "rule": "precision constraint unreachable at τ; minBlockSec 8→12", "selection": stricter}
    threshold = float(selection["threshold"])

    gold = read_gold_ads(root / "data/ground_truth/ads.json")
    model_blocks: dict[str, list[AdBlock]] = {}
    test_lines: dict[str, list[Any]] = {}
    for slug in gold:
        row = next(row for row in _rows(root, "test") if row["slug"] == slug)
        transcript = read_transcript(root / row["transcript"], slug)
        _, probabilities = predict_windows(transcript.lines, tokenizer, model, max_tokens=base_config["windowTokens"], stride=base_config["strideTokens"], device=device)
        model_blocks[slug] = decode_line_probabilities(transcript.lines, probabilities, threshold=threshold, min_sec=12.0 if remediation["attempted"] else 8.0)
        test_lines[slug] = list(transcript.lines)
    fused = {slug: fuse_episode(lexical.get(slug, []), model_blocks.get(slug, [])) for slug in gold}
    metrics = {
        "fused": score_report("fused", fused, gold),
        "lexical": score_report("lexical", lexical, gold),
        "model": score_report("model", model_blocks, gold),
    }
    fused_summary = metrics["fused"]
    boundaries = boundary_percentiles(fused_summary)
    p50_values = [value for value in (boundaries["p50StartSec"], boundaries["p50EndSec"]) if value is not None]
    p95_values = [value for value in (boundaries["p95StartSec"], boundaries["p95EndSec"]) if value is not None]
    targets = {
        "contentPreservationAndFalseAlarms": fused_summary["contentPreservationRate"] >= 0.999 and fused_summary["falseAlarmBlocks"] == 0,
        "adTimeRemoval": fused_summary["adRemovalRate"] >= 0.97,
        "blockMissRate": fused_summary["blockMissRate"] <= 0.1,
        "boundaryP50": not p50_values or max(p50_values) <= 2.0,
        "boundaryP95": not p95_values or max(p95_values) <= 8.0,
    }
    min_block_sec = 12.0 if remediation["attempted"] else 8.0
    result = {
        "threshold": threshold,
        "minBlockSec": min_block_sec,
        "devSelection": selection,
        "metrics": metrics,
        "predictionBlocks": {
            "fused": {slug: [block.as_dict() for block in values] for slug, values in fused.items()},
            "model": {slug: [block.as_dict() for block in values] for slug, values in model_blocks.items()},
            "lexical": {slug: [block.as_dict() for block in values] for slug, values in lexical.items() if slug in gold},
        },
        "boundaryPercentiles": boundaries,
        "targets": targets,
        "missExcerpts": _miss_excerpts(gold, fused, test_lines),
        "remediation": remediation,
    }
    output = root / "reports/004-final-eval.json"
    output.write_text(json.dumps(result, indent=2, sort_keys=True, default=str) + "\n", encoding="utf-8")
    write_sidecar(output, root, {"stage": "W7", "checkpoint": str(checkpoint), "threshold": threshold})
    markdown = root / "reports/004-final-eval.md"
    markdown.write_text(render_report("W7 final gold evaluation", result["metrics"], notes=f"Frozen dev threshold: `{threshold:.2f}`.\n\n```json\n{json.dumps(result['devSelection']['curve'], indent=2)}\n```"), encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W7", "checkpoint": str(checkpoint), "threshold": threshold})
    config_output = root / "models" / "selected-threshold.json"
    config_output.write_text(json.dumps({"threshold": threshold, "windowTokens": base_config["windowTokens"], "strideTokens": base_config["strideTokens"], "mergeGapLines": 3, "minBlockSec": min_block_sec}, indent=2) + "\n", encoding="utf-8")
    write_sidecar(config_output, root, {"stage": "W7", "threshold": threshold})
    return result


def _miss_excerpts(gold: dict[str, GoldEpisode], predictions: dict[str, list[AdBlock]], lines: dict[str, list[Any]]) -> list[dict[str, Any]]:
    misses = []
    for slug, episode in gold.items():
        for block in episode.blocks:
            if block_miss_count([block], predictions.get(slug, [])):
                excerpt = [line.text for line in lines[slug] if block.start_line is not None and block.end_line is not None and block.start_line - 2 <= line.index <= block.end_line + 2]
                misses.append({"slug": slug, "startSec": block.start, "endSec": block.end, "transcriptExcerpt": excerpt})
    return misses


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--checkpoint", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--device", choices=("mps", "cuda", "cpu"), default="mps")
    args = parser.parse_args()
    import yaml

    config = yaml.safe_load(Path(args.config).read_text(encoding="utf-8"))
    print(json.dumps(evaluate(Path(args.project_root).resolve(), Path(args.checkpoint), base_config=config, device=args.device), indent=2, default=str))


if __name__ == "__main__":
    main()
