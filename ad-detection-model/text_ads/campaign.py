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


def _run(parent: Path, seed: int, rate: float) -> Path:
    name = f"seed-{seed}-lr-{rate:.0e}"
    run = parent / name
    result_path = run / "training-result.json"
    if result_path.is_file():
        _rank(run)
        return run
    command = [sys.executable, "-m", "text_ads.train", "--run", str(run),
               "--seed", str(seed), "--lr", str(rate), "--epochs", "5",
               "--max-length", "2048", "--overlap", "512", "--batch", "16",
               "--checkpoint-every-windows", "512"]
    if (run / "training-state.pt").is_file():
        command.append("--resume")
    subprocess.run(command, check=True)
    _rank(run)
    return run


def campaign(parent: Path) -> dict:
    parent = Path(parent)
    parent.mkdir(parents=True, exist_ok=True)
    recipe = {"kind": "modernbert-text-only-campaign-v1",
              "source": "plans/AD-DETECTION-MODERNBERT-TRAINING.md",
              "first_seed": FIRST_SEED, "learning_rates": list(LEARNING_RATES),
              "repeat_seeds": list(REPEAT_SEEDS), "max_epochs": 5,
              "max_length": 2048, "overlap": 512, "effective_batch": 16,
              "checkpoint_every_windows": 512,
              "benchmark_role": "grade-once-after-candidate-freeze"}
    receipt = parent / "predeclared-recipe.json"
    encoded = json.dumps(recipe, indent=2, sort_keys=True) + "\n"
    if receipt.exists():
        if receipt.read_text() != encoded:
            raise ValueError("campaign recipe changed")
    else:
        receipt.write_text(encoded)
    initial = [_run(parent, FIRST_SEED, rate) for rate in LEARNING_RATES]
    winner = max(initial, key=_rank)
    rate = LEARNING_RATES[initial.index(winner)]
    repeats = [_run(parent, seed, rate) for seed in REPEAT_SEEDS]
    candidates = initial + repeats
    selected = max(candidates, key=_rank)
    result = {"runs": [{"path": str(run), "selection_rank": _rank(run)}
                       for run in candidates],
              "selected_run": str(selected),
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
    args = parser.parse_args()
    print(json.dumps(campaign(args.directory), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
