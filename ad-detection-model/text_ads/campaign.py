"""Predeclared local ModernBERT training campaign; never reads human32 labels.

Run from ad-detection-model with ``python -m text_ads.campaign runs/full-v1``.
The first seed compares the two planned learning rates. The selected rate is
then repeated with the two fixed additional seeds. Each interrupted run resumes
from its own identity-checked optimizer/data-position checkpoint.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys
import uuid


FIRST_SEED = 20260924
REPEAT_SEEDS = (20260925, 20260926)
LEARNING_RATES = (1e-5, 2e-5)


def _rank(run: Path) -> tuple:
    result = json.loads((run / "training-result.json").read_text())
    row = next(row for row in result["history"] if row["epoch"] == result["best_epoch"])
    metrics = row["selection_metrics"]
    return (bool(row["selection_safety_met"]), metrics["ad_time_recall"],
            metrics["complete_ad_rate"], -metrics["content_loss_fraction"],
            -row["selection_loss"])


def _run(parent: Path, seed: int, rate: float, *, run_id: str,
         device: str = "auto", precision: str = "fp32",
         log_every_windows: int = 16) -> Path:
    name = f"{run_id}-seed-{seed}-lr-{rate:.0e}"
    run = parent / name
    result_path = run / "training-result.json"
    if result_path.is_file():
        _rank(run)
        return run
    command = [sys.executable, "-m", "text_ads.train", "--run", str(run),
               "--seed", str(seed), "--lr", str(rate), "--epochs", "5",
               "--max-length", "2048", "--overlap", "512", "--batch", "16",
               "--checkpoint-every-windows", "512", "--device", device,
               "--precision", precision, "--log-every-windows", str(log_every_windows)]
    if any((run / name).is_file() for name in
           ("training-state.pt", "training-state.previous.pt")):
        command.append("--resume")
    subprocess.run(command, check=True)
    _rank(run)
    return run


def campaign(parent: Path, *, device: str = "auto", precision: str = "fp32",
             log_every_windows: int = 16) -> dict:
    if device not in ("auto", "cuda", "mps", "cpu") or precision not in ("fp32", "bf16"):
        raise ValueError("invalid device/precision policy")
    if precision == "bf16" and device not in ("auto", "cuda"):
        raise ValueError("bf16 requires CUDA")
    if log_every_windows < 1:
        raise ValueError("log_every_windows must be positive")
    parent = Path(parent)
    parent.mkdir(parents=True, exist_ok=True)
    receipt = parent / "predeclared-recipe.json"
    previous = json.loads(receipt.read_text()) if receipt.exists() else None
    run_id = previous.get("run_id") if previous is not None else uuid.uuid4().hex
    if not isinstance(run_id, str) or len(run_id) != 32 or any(
            char not in "0123456789abcdef" for char in run_id):
        raise ValueError("legacy/invalid campaign identity; use a fresh campaign directory")
    recipe = {"kind": "modernbert-text-only-campaign-v2", "run_id": run_id,
              "source": "plans/AD-DETECTION-MODERNBERT-TRAINING.md",
              "first_seed": FIRST_SEED, "learning_rates": list(LEARNING_RATES),
              "repeat_seeds": list(REPEAT_SEEDS), "max_epochs": 5,
              "max_length": 2048, "overlap": 512, "effective_batch": 16,
              "checkpoint_every_windows": 512,
              "device_policy": device, "precision": precision,
              "benchmark_role": "grade-once-after-candidate-freeze"}
    encoded = json.dumps(recipe, indent=2, sort_keys=True) + "\n"
    if receipt.exists():
        if receipt.read_text() != encoded:
            raise ValueError("campaign recipe changed")
    else:
        receipt.write_text(encoded)
    options = {"run_id": run_id, "device": device, "precision": precision,
               "log_every_windows": log_every_windows}
    initial = [_run(parent, FIRST_SEED, rate, **options) for rate in LEARNING_RATES]
    winner = max(initial, key=_rank)
    rate = LEARNING_RATES[initial.index(winner)]
    repeats = [_run(parent, seed, rate, **options) for seed in REPEAT_SEEDS]
    candidates = initial + repeats
    selected = max(candidates, key=_rank)
    result = {"runs": [{"path": run.name, "selection_rank": _rank(run)}
                       for run in candidates],
              "selected_run": selected.name,
              "all_selection_safety_met": all(_rank(run)[0] for run in candidates),
              "human32_labels_read": False}
    output = parent / "campaign-result.json"
    final = json.dumps(result, indent=2, sort_keys=True) + "\n"
    if output.exists() and output.read_text() != final:
        raise ValueError("completed campaign result changed")
    output.write_text(final)
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    parser.add_argument("--device", choices=("auto", "cuda", "mps", "cpu"), default="auto")
    parser.add_argument("--precision", choices=("fp32", "bf16"), default="fp32")
    parser.add_argument("--log-every-windows", type=int, default=16)
    args = parser.parse_args()
    print(json.dumps(campaign(args.directory, device=args.device, precision=args.precision,
                              log_every_windows=args.log_every_windows), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
