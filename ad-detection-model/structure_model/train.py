"""Train the structure model in JAX: on the Mac's CPU with ``--model tiny``,
or on TPU from a pruned T5Gemma 2 base (``structure_model.base``).

Selection uses the selection role only; held-out episodes never load.
``--overfit`` and ``--shuffle-labels`` are the proof controls: one fixed
batch must be learned almost perfectly, and real labels must beat shuffled
ones on selection. (Shuffled labels still beat the untrained model, since
the type base rates are learnable.)
"""

from __future__ import annotations

import argparse
from functools import partial
import json
from pathlib import Path
import time

import jax
import jax.numpy as jnp
import numpy as np
import optax

from structure_model import data as D
from structure_model import model as M
from structure_model import prune as P
from structure_model import t5gemma2 as T

FIELDS = ("input_ids", "attention_mask", "time", "type", "start",
          "title_inputs", "title_targets", "title_scored", "title_span")


def load_windows(windows_dir: Path, docs: list[dict], table: np.ndarray) -> dict[str, np.ndarray]:
    parts = []
    for d in docs:
        path = windows_dir / f"{d['episode_id']}.npz"
        if path.exists():
            with np.load(path) as z:
                parts.append({k: z[k] for k in FIELDS})
    batch = {k: np.concatenate([p[k] for p in parts]) for k in FIELDS}
    for k in ("input_ids", "title_inputs", "title_targets"):
        batch[k] = table[batch[k]]
    return batch


def tiny_params(vocab_size: int, seed: int):
    """A small random T5Gemma 2, for CPU development and the proof controls."""
    import torch
    from transformers import SiglipVisionConfig, T5Gemma2Config, T5Gemma2ForConditionalGeneration
    from transformers.models.t5gemma2.configuration_t5gemma2 import (
        T5Gemma2DecoderConfig, T5Gemma2EncoderConfig, T5Gemma2TextConfig)
    text = dict(vocab_size=vocab_size, hidden_size=64, intermediate_size=128, num_hidden_layers=2,
                num_attention_heads=4, num_key_value_heads=2, head_dim=16, sliding_window=512,
                query_pre_attn_scalar=16, layer_types=["sliding_attention", "full_attention"])
    vision = SiglipVisionConfig(hidden_size=16, intermediate_size=32, num_hidden_layers=1,
                                num_attention_heads=2, image_size=28, patch_size=14)
    config = T5Gemma2Config(
        encoder=T5Gemma2EncoderConfig(text_config=T5Gemma2TextConfig(**text),
                                      vision_config=vision, mm_tokens_per_image=4),
        decoder=T5Gemma2DecoderConfig(**text), eoi_token_index=vocab_size - 1)
    torch.manual_seed(seed)
    model = T5Gemma2ForConditionalGeneration(config)
    return T.Config.from_hf(model.config), T.text_params(model.state_dict())


def pretrained(model_id: str, vocab: dict):
    """T5Gemma 2's text weights with the vocabulary pruned; vision is dropped."""
    import dataclasses
    from huggingface_hub import hf_hub_download
    from safetensors.torch import load_file
    from transformers import AutoConfig
    cfg = T.Config.from_hf(AutoConfig.from_pretrained(model_id))
    params = T.text_params(load_file(hf_hub_download(model_id, "model.safetensors")))
    params = {k: jnp.asarray(v) for k, v in P.prune_params(params, vocab).items()}
    # The end-of-image token is not in the pruned vocabulary.
    resize = lambda c: dataclasses.replace(c, vocab_size=vocab["size"], eoi_token_index=-1)
    return T.Config(resize(cfg.encoder), resize(cfg.decoder)), params


def take(batch, index):
    return {k: jnp.asarray(v[index]) for k, v in batch.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--windows", type=Path, required=True)
    parser.add_argument("--corpus", type=Path, default=Path("data/structure-corpus-v1"))
    parser.add_argument("--model", default="tiny",
                        help="'tiny', a base directory from structure_model.base, or a Hugging Face id")
    parser.add_argument("--steps", type=int, default=200)
    parser.add_argument("--batch", type=int, default=4)
    parser.add_argument("--lr", type=float, default=1e-3)
    parser.add_argument("--warmup", type=int, default=20)
    parser.add_argument("--title-weight", type=float, default=0.3)
    parser.add_argument("--start-weight", type=float, default=1.0)
    parser.add_argument("--eval-every", type=int, default=50)
    parser.add_argument("--eval-limit", type=int, default=0, help="selection windows (0 = all)")
    parser.add_argument("--epochs", type=float, default=0, help="overrides --steps when set")
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--overfit", action="store_true", help="proof: train on one fixed batch")
    parser.add_argument("--shuffle-labels", action="store_true",
                        help="proof: permute training labels across windows")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)

    base = Path(args.model)
    if (base / "params.npz").exists():
        vocab = P.load(base / "vocab.json")
        cfg = T.Config.from_dict(json.loads((base / "config.json").read_text()))
        params = {k: jnp.asarray(v) for k, v in M.load_params(base / "params.npz").items()}
    else:
        from structure_model.base import vocabulary
        vocab = vocabulary(args.windows)
        if args.model == "tiny":
            cfg, params = tiny_params(vocab["size"], args.seed)
        else:
            cfg, params = pretrained(args.model, vocab)
    table = P.lookup(vocab, vocab["unk"])
    P.save(vocab, args.out / "vocab.json")
    params.update(M.init_heads(jax.random.PRNGKey(args.seed), cfg.encoder.hidden_size))

    sets = D.split(D.corpus_docs(args.corpus))
    train = load_windows(args.windows, sets["train"], table)
    selection = load_windows(args.windows, sets["selection"], table)
    if args.eval_limit:
        keep = np.random.default_rng(1).choice(len(selection["type"]), args.eval_limit, replace=False)
        selection = {k: v[np.sort(keep)] for k, v in selection.items()}
    rng = np.random.default_rng(args.seed)
    if args.shuffle_labels:
        order = rng.permutation(len(train["type"]))
        for k in ("type", "start", "title_targets", "title_scored"):
            train[k] = train[k][order]
    if args.epochs:
        args.steps = max(1, round(args.epochs * len(train["type"]) / args.batch))
    print(f"train windows {len(train['type'])}, selection windows {len(selection['type'])}, "
          f"vocab {len(vocab['kept'])} of {vocab['original_size']}", flush=True)

    weights = M.LossWeights(start=args.start_weight, title=args.title_weight)
    schedule = optax.warmup_cosine_decay_schedule(0.0, args.lr, args.warmup, max(args.steps, args.warmup + 1))
    optimizer = optax.chain(optax.clip_by_global_norm(1.0), optax.adamw(schedule, weight_decay=0.01))
    state = optimizer.init(params)

    # Donated: the old parameters and optimizer state are not kept alongside the new.
    @partial(jax.jit, donate_argnums=(0, 1))
    def step(params, state, batch):
        (loss, parts), grads = jax.value_and_grad(
            lambda p: M.losses(p, cfg, batch, weights), has_aux=True)(params)
        updates, state = optimizer.update(grads, state, params)
        return optax.apply_updates(params, updates), state, loss, parts

    @jax.jit
    def evaluate(params, batch):
        # Default weights, so runs trained with other weights compare.
        return M.losses(params, cfg, batch)

    def selection_loss(params):
        totals, n = {}, 0
        for i in range(0, len(selection["type"]), args.batch):
            index = np.arange(i, min(i + args.batch, len(selection["type"])))
            loss, parts = evaluate(params, take(selection, index))
            for k, v in {"loss": loss, **parts}.items():
                totals[k] = totals.get(k, 0.0) + float(v) * len(index)
            n += len(index)
        return {k: v / n for k, v in totals.items()}

    log = (args.out / "log.jsonl").open("w")
    fixed = rng.choice(len(train["type"]), args.batch, replace=False)
    record = {"step": 0, "selection": selection_loss(params)}
    print(json.dumps(record), flush=True)
    log.write(json.dumps(record) + "\n")
    started = time.time()
    for i in range(1, args.steps + 1):
        index = fixed if args.overfit else rng.choice(len(train["type"]), args.batch, replace=False)
        params, state, loss, parts = step(params, state, take(train, index))
        # Checked every 25 steps: reading the loss waits for the device.
        if i % 25 == 0 and not np.isfinite(float(loss)):
            raise SystemExit(f"non-finite loss at step {i}")
        if i % args.eval_every == 0 or i == args.steps:
            record = {"step": i, "train": {"loss": float(loss), **{k: float(v) for k, v in parts.items()}},
                      "seconds": round(time.time() - started, 1)}
            if not args.overfit:
                record["selection"] = selection_loss(params)
            print(json.dumps(record), flush=True)
            log.write(json.dumps(record) + "\n")
            log.flush()
    M.save_params(args.out / "params.npz", params)
    (args.out / "result.json").write_text(json.dumps({
        "args": {k: str(v) if isinstance(v, Path) else v for k, v in vars(args).items()},
        "steps": args.steps, "seconds": round(time.time() - started, 1),
        "final": record}, indent=1))


if __name__ == "__main__":
    main()
