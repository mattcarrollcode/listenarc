"""Train-role-only overfit and shuffled-label control for the training stack."""

from __future__ import annotations

import argparse
import copy
import json
from pathlib import Path
import random
import time

import torch

from .data import Catalog
from .model import ModernBertAdModel, load_tokenizer, masked_loss
from .windows import make_windows


def run(root: Path, *, steps=24, length=128, seed=20260924):
    if steps < 2 or length < 16:
        raise ValueError("invalid proof configuration")
    torch.manual_seed(seed)
    rng = random.Random(seed)
    catalog = Catalog(root)
    eid = next(eid for eid in sorted(catalog.rows)
               if catalog.roles[eid] == "train" and catalog.eligibility(eid)["eligible"])
    episode = catalog.episode(eid, role="train")
    tokenizer = load_tokenizer()
    windows = make_windows(episode, tokenizer, max_length=length, overlap=length // 4)
    # Choose real, mixed ad/content supervision. No benchmark data is accessed.
    window = next((w for w in windows if 0 < sum(x == 1 for x in w.ad_labels)
                   < sum(w.supervised_center)), None)
    if window is None:
        raise ValueError("no mixed ad/content training window")
    device = "mps" if torch.backends.mps.is_available() else "cpu"
    inputs = torch.tensor([window.input_ids], dtype=torch.long, device=device)
    attention = torch.tensor([window.attention_mask], dtype=torch.long, device=device)
    truth = torch.tensor([list(zip(window.ad_labels, window.ad_start_labels,
                                   window.ad_end_labels))], dtype=torch.float32, device=device)
    mask = torch.tensor([window.supervised_center], dtype=torch.bool, device=device)
    positions = [i for i, keep in enumerate(window.supervised_center) if keep]
    if len(positions) < 4:
        raise ValueError("too few supervised words")
    shuffled = truth.clone()
    order = positions[:]
    rng.shuffle(order)
    shuffled[:, positions, :] = truth[:, order, :]
    model = ModernBertAdModel.from_pretrained(attention="sdpa").to(device)
    initial = {key: value.detach().clone() for key, value in model.state_dict().items()}
    experiments = {}
    start = time.monotonic()
    for kind, labels in (("real", truth), ("shuffled", shuffled)):
        model.load_state_dict(initial)
        optimizer = torch.optim.AdamW(model.parameters(), lr=1e-4)
        trajectory = []
        for step in range(steps + 1):
            model.train()
            logits = model(inputs, attention)
            true_loss = masked_loss(logits, truth, mask, pos_weight=5)
            trajectory.append(float(true_loss.detach().item()))
            if step == steps:
                break
            objective = masked_loss(logits, labels, mask, pos_weight=5)
            if not torch.isfinite(objective):
                raise FloatingPointError("nonfinite proof loss")
            optimizer.zero_grad(set_to_none=True)
            objective.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1)
            optimizer.step()
        experiments[kind] = {"initial_true_loss": trajectory[0],
                             "final_true_loss": trajectory[-1],
                             "trajectory": trajectory}
    return {"kind": "train-role-overfit-control", "episode_id": eid,
            "role": "train", "steps": steps, "sequence_length": length,
            "device": device, "seed": seed,
            "elapsed_seconds": time.monotonic() - start,
            "real_overfits": experiments["real"]["final_true_loss"] <
                experiments["real"]["initial_true_loss"] * 0.7,
            "real_beats_shuffled_control": experiments["real"]["final_true_loss"] <
                experiments["shuffled"]["final_true_loss"],
            "experiments": experiments}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1] / "data")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--steps", type=int, default=24)
    parser.add_argument("--length", type=int, default=128)
    args = parser.parse_args()
    if args.out.exists():
        raise FileExistsError(args.out)
    result = run(args.root, steps=args.steps, length=args.length)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps({k: result[k] for k in ("episode_id", "real_overfits",
                    "real_beats_shuffled_control", "elapsed_seconds")}, sort_keys=True))


if __name__ == "__main__":
    main()
