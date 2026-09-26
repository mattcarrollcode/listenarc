"""Predeclared timing-baseline campaign; never reads human32 labels.

Run from ad-detection-model::

    python -m text_ads.campaign runs/timing-v1 --stage A
    python -m text_ads.campaign runs/timing-v1 --stage B   # only after a passed gate

Stage A trains the timed baseline and a same-seed text-only ablation. Its gate
requires the baseline to meet the selection safety constraint and the ad-free
edge check; being worse than text is reported but does not stop the campaign.
Stage B (timed only) tries the second learning rate and repeats the better one
at two more seeds. Each interrupted run resumes from its own identity-checked
checkpoint, and completed runs are reused.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import sys
import uuid


FIRST_SEED = 20260924
REPEAT_SEEDS = (20260925, 20260926)
LEARNING_RATES = (1e-5, 2e-5)
KIND = "modernbert-timing-campaign-v1"
CONTENT_LOSS_LIMIT = 0.0005


def _best_row(run: Path) -> dict:
    result = json.loads((run / "training-result.json").read_text())
    return next(row for row in result["history"] if row["epoch"] == result["best_epoch"])


def _rank(run: Path) -> tuple:
    row = _best_row(run)
    metrics = row["selection_metrics"]
    return (bool(row["selection_safety_met"]), metrics["ad_time_recall"],
            metrics["complete_ad_rate"], -metrics["content_loss_fraction"],
            -row["selection_loss"])


def _name(run_id: str, architecture: str, seed: int, rate: float) -> str:
    return f"{run_id}-{architecture}-seed-{seed}-lr-{rate:.0e}"


def _run(parent: Path, architecture: str, seed: int, rate: float, *, run_id: str,
         device: str = "auto", precision: str = "fp32", microbatch: int = 1,
         attention: str = "sdpa", log_every_windows: int = 16) -> Path:
    run = parent / _name(run_id, architecture, seed, rate)
    if (run / "training-result.json").is_file():
        _rank(run)
        return run
    command = [sys.executable, "-m", "text_ads.train", "--run", str(run),
               "--architecture", architecture,
               "--seed", str(seed), "--lr", str(rate), "--epochs", "5",
               "--max-length", "2048", "--overlap", "512", "--batch", "16",
               "--checkpoint-every-windows", "2048", "--microbatch", str(microbatch),
               "--attention", attention, "--cache-dir", str(parent / "window-cache"),
               "--device", device, "--precision", precision,
               "--log-every-windows", str(log_every_windows)]
    if any((run / name).is_file() for name in
           ("training-state.pt", "training-state.previous.pt")):
        command.append("--resume")
    subprocess.run(command, check=True)
    _rank(run)
    return run


def gate(baseline: Path, ablation: Path) -> dict:
    """Stage A decision from development (selection) metrics only."""
    timed, text = _best_row(baseline), _best_row(ablation)
    edge = timed["selection_metrics"].get("ad_free_edge_false_fraction")
    reasons = []
    if not timed["selection_safety_met"]:
        reasons.append("baseline_content_loss_above_limit")
    if edge is not None and edge > CONTENT_LOSS_LIMIT:
        reasons.append("baseline_ad_free_edge_false_skips_above_limit")
    deltas = {key: timed["selection_metrics"][key] - text["selection_metrics"][key]
              for key in ("content_loss_fraction", "ad_time_recall", "complete_ad_rate")}
    return {"passed": not reasons, "reasons": reasons,
            "edge_check": {"false_fraction": edge, "limit": CONTENT_LOSS_LIMIT,
                           "evaluated": edge is not None},
            "timed_minus_text": deltas,
            "timed_worse_than_text": deltas["content_loss_fraction"] > 0 or deltas["ad_time_recall"] < 0,
            "baseline": baseline.name, "ablation": ablation.name}


def _write_once(path: Path, value: dict) -> dict:
    encoded = json.dumps(value, indent=2, sort_keys=True) + "\n"
    if path.exists() and path.read_text() != encoded:
        raise ValueError(f"completed campaign receipt changed: {path.name}")
    path.write_text(encoded)
    return value


def _gpu_name(device: str) -> str:
    import torch

    return torch.cuda.get_device_name(0) if device in ("auto", "cuda") and torch.cuda.is_available() else device


def campaign(parent: Path, *, stage: str, device: str = "auto", precision: str = "fp32",
             microbatch: int = 1, attention: str = "sdpa", log_every_windows: int = 16,
             override_gate: str | None = None) -> dict:
    if stage not in ("A", "B"):
        raise ValueError("stage must be A or B")
    if device not in ("auto", "cuda", "mps", "cpu") or precision not in ("fp32", "bf16"):
        raise ValueError("invalid device/precision policy")
    if precision == "bf16" and device not in ("auto", "cuda"):
        raise ValueError("bf16 requires CUDA")
    if log_every_windows < 1 or microbatch < 1 or 16 % microbatch:
        raise ValueError("invalid logging or microbatch policy")
    parent = Path(parent)
    parent.mkdir(parents=True, exist_ok=True)
    receipt = parent / "predeclared-recipe.json"
    previous = json.loads(receipt.read_text()) if receipt.exists() else None
    run_id = previous.get("run_id") if previous is not None else uuid.uuid4().hex
    if not isinstance(run_id, str) or len(run_id) != 32 or any(
            char not in "0123456789abcdef" for char in run_id):
        raise ValueError("legacy/invalid campaign identity; use a fresh campaign directory")
    recipe = {"kind": KIND, "run_id": run_id,
              "source": "plans/archive/AD-DETECTION-MODERNBERT-POD-1-LOCAL.md",
              "baseline_architecture": "timed", "ablation_architecture": "text",
              "first_seed": FIRST_SEED, "learning_rates": list(LEARNING_RATES),
              "repeat_seeds": list(REPEAT_SEEDS), "max_epochs": 5,
              "max_length": 2048, "overlap": 512, "effective_batch": 16,
              "checkpoint_every_windows": 2048, "microbatch": microbatch,
              "attention": attention, "device_policy": device, "precision": precision,
              "gpu": previous.get("gpu") if previous else _gpu_name(device),
              "content_loss_limit": CONTENT_LOSS_LIMIT,
              "benchmark_role": "grade-once-after-candidate-freeze"}
    encoded = json.dumps(recipe, indent=2, sort_keys=True) + "\n"
    if receipt.exists():
        if receipt.read_text() != encoded:
            raise ValueError("campaign recipe changed")
    else:
        receipt.write_text(encoded)
    if _gpu_name(device) != recipe["gpu"]:
        raise ValueError(f"campaign GPU changed from {recipe['gpu']}; all runs must share one type")
    options = {"run_id": run_id, "device": device, "precision": precision,
               "microbatch": microbatch, "attention": attention,
               "log_every_windows": log_every_windows}
    a1 = _run(parent, "timed", FIRST_SEED, LEARNING_RATES[0], **options)
    a2 = _run(parent, "text", FIRST_SEED, LEARNING_RATES[0], **options)
    decision = _write_once(parent / "stage-a-gate.json", gate(a1, a2))
    timed_runs = [a1]
    override = None
    if stage == "B":
        if not decision["passed"]:
            if not override_gate:
                raise ValueError(f"Stage A gate failed: {decision['reasons']}; Stage B is not allowed "
                                 "(pass --override-gate REASON only on the user's explicit decision)")
            # A recorded human decision, never silent: the failed gate stays in
            # stage-a-gate.json and the reason travels with every result.
            path = parent / "stage-a-override.json"
            prior = json.loads(path.read_text()) if path.exists() else None
            override = prior or {"reason": override_gate, "gate_reasons": decision["reasons"],
                                 "decided_utc": datetime.now(timezone.utc).isoformat(timespec="seconds")}
            if override["reason"] != override_gate:
                raise ValueError("a different gate override is already recorded")
            _write_once(path, override)
        b1 = _run(parent, "timed", FIRST_SEED, LEARNING_RATES[1], **options)
        rate = LEARNING_RATES[0] if _rank(a1) >= _rank(b1) else LEARNING_RATES[1]
        timed_runs += [b1] + [_run(parent, "timed", seed, rate, **options) for seed in REPEAT_SEEDS]
    selected = max(timed_runs, key=_rank)
    runs = timed_runs[:1] + [a2] + timed_runs[1:]
    result = {"kind": KIND, "stage": stage, "gate": decision, "gate_override": override,
              "runs": [{"path": run.name, "architecture": "text" if run == a2 else "timed",
                        "selection_rank": _rank(run)} for run in runs],
              "selected_run": selected.name,
              "selected_architecture": "timed",
              "human32_labels_read": False}
    result = json.loads(json.dumps(result))  # rank tuples as stored JSON lists
    output = parent / "campaign-result.json"
    if output.exists():
        prior = json.loads(output.read_text())
        # Stage B extends a completed Stage A result; nothing else may change it.
        if not (prior.get("stage") == "A" and stage == "B" and prior["gate"] == decision) and prior != result:
            raise ValueError("completed campaign result changed")
    output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    parser.add_argument("--stage", choices=("A", "B"), required=True)
    parser.add_argument("--device", choices=("auto", "cuda", "mps", "cpu"), default="auto")
    parser.add_argument("--precision", choices=("fp32", "bf16"), default="fp32")
    parser.add_argument("--microbatch", type=int, default=1)
    parser.add_argument("--attention", choices=("sdpa", "eager", "flash_attention_2"), default="sdpa")
    parser.add_argument("--log-every-windows", type=int, default=16)
    parser.add_argument("--override-gate", metavar="REASON",
                        help="run Stage B despite a failed Stage A gate; recorded with the results")
    args = parser.parse_args()
    print(json.dumps(campaign(args.directory, stage=args.stage, device=args.device,
                              precision=args.precision, microbatch=args.microbatch,
                              attention=args.attention, log_every_windows=args.log_every_windows,
                              override_gate=args.override_gate), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
