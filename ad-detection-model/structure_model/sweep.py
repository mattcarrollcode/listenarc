"""The structure model's fine-tuning sweep, run on one TPU VM.

    python -m structure_model.sweep runs/sweep --base base \
        --windows windows-2k --windows-4k windows-4k

Each stage starts from the best run so far (lowest selection loss under the
default loss weights):

1. a proof check: 50 steps on one batch, where the loss must stay finite
   and fall by half, before any real run;
2. learning rate;
3. loss weights (title, start);
4. training length and window size;
5. two more seeds of the winner.

A run with a ``result.json`` is not rerun, so a VM that replaces a preempted
one picks up where it stopped; the seed runs are rerun if their parameters
were lost with it. Only the seed runs keep their parameters at the end. ``summary.json`` names the winner and its seed runs.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys

# Windows per step: the same 16K tokens either way, and 4K windows at batch
# 8 would need about 28 GB of a v6e-1's 32.
BATCH = {"2k": 8, "4k": 4}
LEARNING_RATES = (2e-6, 5e-6, 1e-5, 2e-5, 5e-5, 1e-4)  # lower beat higher in sweep-1
LOSS_WEIGHTS = ((0.1, 1.0), (1.0, 1.0), (0.3, 0.3), (0.3, 3.0))  # (title, start)
DEFAULT = {"lr": 1e-4, "title": 0.3, "start": 1.0, "epochs": 2.0, "window": "2k", "seed": 0}


def name(c: dict) -> str:
    return (f"lr{c['lr']:g}-t{c['title']:g}-s{c['start']:g}-e{c['epochs']:g}-"
            f"{c['window']}-seed{c['seed']}")


class Sweep:
    def __init__(self, args):
        self.args, self.results = args, {}
        self.windows = {"2k": args.windows, "4k": args.windows_4k}

    def train(self, out: Path, extra: list[str], window: str = "2k") -> None:
        command = [sys.executable, "-m", "structure_model.train", str(out),
                   "--windows", str(self.windows[window]), "--corpus", str(self.args.corpus),
                   "--model", str(self.args.base), "--batch", str(BATCH[window]), *extra]
        print(" ".join(command[2:]), flush=True)
        subprocess.run(command, check=True)

    def run(self, c: dict, keep_params: bool = False) -> float:
        out = self.args.out / name(c)
        done = out / "result.json"
        if not done.exists() or (keep_params and not (out / "params.npz").exists()):
            self.train(out, ["--lr", f"{c['lr']:g}", "--title-weight", f"{c['title']:g}",
                             "--start-weight", f"{c['start']:g}", "--epochs", f"{c['epochs']:g}",
                             "--seed", str(c["seed"]), "--warmup", "100", "--eval-every", "500"],
                       c["window"])
        score = json.loads(done.read_text())["final"]["selection"]["loss"]
        self.results[name(c)] = {"config": c, "selection_loss": score}
        print(f"{name(c)}: selection loss {score:.4f}", flush=True)
        return score

    def best(self, configs: list[dict]) -> dict:
        return min(configs, key=self.run)

    def proof(self) -> None:
        out = self.args.out / "proof-overfit"
        self.train(out, ["--overfit", "--steps", "50", "--lr", f"{self.args.proof_lr:g}", "--warmup", "5",
                         "--eval-every", "5", "--eval-limit", "16"])
        losses = [r["train"]["loss"] for r in map(json.loads, (out / "log.jsonl").read_text().splitlines())
                  if "train" in r]
        if not losses[-1] < losses[0] / 2:
            raise SystemExit(f"proof check failed: train loss {losses[0]:.3f} -> {losses[-1]:.3f}")
        print(f"proof check passed: train loss {losses[0]:.3f} -> {losses[-1]:.3f}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--windows", type=Path, required=True)
    parser.add_argument("--windows-4k", type=Path)
    parser.add_argument("--corpus", type=Path, default=Path("data/structure-corpus-v1"))
    parser.add_argument("--proof-lr", type=float, default=2e-4,
                        help="the proof check's learning rate (a tiny CPU model needs more)")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    sweep = Sweep(args)

    sweep.proof()
    best = sweep.best([{**DEFAULT, "lr": lr} for lr in LEARNING_RATES])
    best = sweep.best([best] + [{**best, "title": t, "start": s} for t, s in LOSS_WEIGHTS])
    best = sweep.best([best] + [{**best, "epochs": e} for e in (1.0, 4.0)]
                      + ([{**best, "window": "4k"}] if args.windows_4k and args.windows_4k.exists() else []))
    finals = [{**best, "seed": seed} for seed in (0, 1, 2)]
    for c in finals:
        sweep.run(c, keep_params=True)
    for path in args.out.glob("*/params.npz"):
        if path.parent.name not in {name(c) for c in finals}:
            path.unlink()
    summary = {"winner": name(best), "seed_runs": [name(c) for c in finals],
               "runs": sweep.results}
    (args.out / "summary.json").write_text(json.dumps(summary, indent=1))
    print(json.dumps({k: summary[k] for k in ("winner", "seed_runs")}), flush=True)


if __name__ == "__main__":
    main()
