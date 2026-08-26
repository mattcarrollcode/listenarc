"""Run-order orchestration and deterministic model selection for W6."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
from typing import Any, Mapping

from .fuse import fuse_episode
from .lexical import lexical_predictions_for_manifest, load_stored
from .provenance import write_sidecar
from .report import render_report
from .schema import AdBlock, GoldEpisode, read_transcript
from .score import report as score_report


def _miss_rate(row: Mapping[str, Any]) -> float:
    if row.get("blockMissRate") is not None:
        return float(row["blockMissRate"])
    total = max(1, int(row.get("gtBlocks", 0)))
    return float(row.get("blockMisses", total - int(row.get("blocksDetected", 0)))) / total


def select_model(minilm: Mapping[str, Any], modernbert: Mapping[str, Any]) -> str:
    """Apply the exact lowest-miss, then smaller-within-one-point rule."""
    minilm_rate, modern_rate = _miss_rate(minilm), _miss_rate(modernbert)
    if round(abs(minilm_rate - modern_rate), 8) <= 0.01:
        return "minilm"
    return "minilm" if minilm_rate < modern_rate else "modernbert"


def _labels_as_gold(root: Path, episodes: list[dict[str, Any]]) -> dict[str, GoldEpisode]:
    payload = json.loads((root / "data/manifests/labels-v1.json").read_text(encoding="utf-8"))
    by_slug = {str(row["slug"]): row for row in payload}
    result = {}
    for episode in episodes:
        blocks = tuple(
            AdBlock(
                start=float(block["startSec"]), end=float(block["endSec"]),
                start_line=block.get("startLine"), end_line=block.get("endLine"),
            )
            for block in by_slug.get(episode["slug"], {}).get("blocks", [])
        )
        result[episode["slug"]] = GoldEpisode(episode["slug"], float(episode["durationSec"]), blocks)
    return result


def evaluate_checkpoint(root: Path, checkpoint: Path, config: Mapping[str, Any], *, device: str = "mps") -> dict[str, Any]:
    from .infer import decode_line_probabilities, predict_windows, load_tokenizer_and_model
    from .fuse import select_threshold

    episodes = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    dev_rows = [row for row in episodes if row.get("split") == "dev"]
    gold = _labels_as_gold(root, dev_rows)
    lexical_path = root / "data/generated/top100_lexical.json"
    if not lexical_path.exists():
        lexical_path = root / "data/analysis/top100_lexical.json"
    lexical = (
        load_stored(lexical_path)
        if lexical_path.exists()
        else lexical_predictions_for_manifest(root, {"episodes": episodes})
    )
    tokenizer, model = load_tokenizer_and_model(checkpoint, device=device)
    model_blocks: dict[str, list[AdBlock]] = {}
    dev_probabilities: dict[str, dict[int, float]] = {}
    dev_lines: dict[str, list[Any]] = {}
    for row in dev_rows:
        transcript = read_transcript(root / row["transcript"], row["slug"])
        _, probabilities = predict_windows(
            list(transcript.lines), tokenizer, model,
            max_tokens=int(config["windowTokens"]), stride=int(config["strideTokens"]), device=device,
        )
        dev_probabilities[row["slug"]] = probabilities
        dev_lines[row["slug"]] = list(transcript.lines)
    selected = select_threshold(gold, dev_probabilities, lexical, dev_lines)
    threshold = float(selected["threshold"])
    for slug, probabilities in dev_probabilities.items():
        model_blocks[slug] = decode_line_probabilities(dev_lines[slug], probabilities, threshold=threshold)
    fused = {slug: fuse_episode(lexical.get(slug, []), model_blocks.get(slug, [])) for slug in gold}
    return {
        "model": score_report("model", model_blocks, gold),
        "fused": score_report("fused", fused, gold),
        "tokenF1": json.loads((checkpoint / "training.json").read_text()).get("metrics", {}).get("eval_token_f1_ad"),
        "threshold": threshold,
        "thresholdSelection": selected,
    }


def run_all(root: Path, *, device: str = "mps") -> dict[str, Any]:
    from .train import train

    labels_path = root / "data/manifests/labels-v1.json"
    if not labels_path.exists():
        raise FileNotFoundError("W6 requires W4 labels-v1.json; run `make label` to create the offline structured labels")
    export_report_path = root / "reports/001-export-spike.json"
    if not export_report_path.exists():
        raise FileNotFoundError("W6 requires the W3 export verdict at reports/001-export-spike.json")
    export_report = json.loads(export_report_path.read_text(encoding="utf-8"))
    verdict = str(export_report.get("verdict", ""))
    rows: dict[str, Any] = {}
    skip_modernbert = os.environ.get("ADM_SKIP_MODERNBERT", "").lower() in {"1", "true", "yes"}
    baseline_path = root / "reports/000-lexical-baseline.json"
    if baseline_path.exists():
        baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
        rows["lexical"] = {"run": "lexical", **baseline}
    for name in ("minilm", "modernbert"):
        if name == "modernbert" and skip_modernbert:
            rows[name] = {
                "run": name,
                "status": "blocked",
                "reason": "ModernBERT MPS training exceeded practical host runtime; W3 already selected MiniLM primary",
                "device": device,
            }
            continue
        config_path = root / "configs" / f"{name}.yaml"
        payload = train(config_path, root, device=device)
        evaluation = evaluate_checkpoint(root, root / "models" / name, payload["config"], device=device)
        rows[name] = {"run": name, **evaluation, "config": payload["config"]}
    dev_winner = (
        "minilm"
        if skip_modernbert
        else select_model(rows["minilm"]["fused"], rows["modernbert"]["fused"])
    )
    winner = "modernbert" if verdict == "modernbert-primary" else dev_winner
    augmented_name = winner + "-aug"
    config_path = root / "configs" / f"{augmented_name}.yaml"
    teacher_checkpoint = (
        root / "models" / "modernbert"
        if winner == "minilm" and verdict != "modernbert-primary" and not skip_modernbert
        else None
    )
    payload = train(config_path, root, device=device, teacher_checkpoint=teacher_checkpoint)
    evaluation = evaluate_checkpoint(root, root / "models" / augmented_name, payload["config"], device=device)
    rows[augmented_name] = {"run": augmented_name, **evaluation, "config": payload["config"]}
    selected = select_model(
        rows["minilm"].get("fused", rows["minilm"]),
        rows["modernbert"].get("fused", rows["minilm"].get("fused", rows["minilm"])),
    )
    distillation_enabled = verdict != "modernbert-primary" and teacher_checkpoint is not None
    result = {
        "runs": rows,
        "devSelectedUnaugmented": dev_winner,
        "selectedUnaugmented": winner,
        "selectedModel": augmented_name,
        "teacherCheckpoint": str(teacher_checkpoint) if teacher_checkpoint else None,
        "blockedRuns": ["modernbert"] if skip_modernbert else [],
        "selectionRule": "lowest fused dev block-miss; <=1 percentage point chooses MiniLM",
        "primaryModelConstraint": f"W3 verdict: {verdict}",
        "distillation": {
            "enabled": distillation_enabled,
            "enabledWhen": "W3 selects MiniLM primary",
            "temperature": 2.0,
            "alpha": 0.5,
            "loss": "KL on token logits blended with weighted CE",
        },
    }
    output = root / "reports/003-training.json"
    output.write_text(json.dumps(result, indent=2, sort_keys=True, default=str) + "\n", encoding="utf-8")
    write_sidecar(output, root, {"stage": "W6", "device": device})
    markdown = root / "reports/003-training.md"
    score_rows = {}
    for name, row in rows.items():
        if "fused" in row:
            score_rows[name] = row["fused"]
        elif row.get("status") == "blocked":
            score_rows[name] = {}
    notes = f"Selected unaugmented: `{winner}`; augmented run: `{augmented_name}`."
    if skip_modernbert:
        notes += " ModernBERT was recorded as hardware-blocked; W3 already selected MiniLM primary."
    markdown.write_text(render_report("W6 training", score_rows, notes=notes), encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W6", "device": device})
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--device", choices=("mps", "cuda", "cpu"), default="mps")
    args = parser.parse_args()
    print(json.dumps(run_all(Path(args.project_root).resolve(), device=args.device), indent=2, default=str))


if __name__ == "__main__":
    main()
