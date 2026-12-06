"""The structure model: T5Gemma 2 with timing input, type and start heads, and
span-masked title decoding.

Parameters are one flat dict: the T5Gemma 2 text weights (see ``t5gemma2``)
plus ``time_proj``, ``type_head`` and ``start_head``. The timing projection
starts at zero, so the pretrained encoder is unchanged at step 0.
"""

from __future__ import annotations

from dataclasses import dataclass

import jax
import jax.numpy as jnp
import ml_dtypes
import numpy as np

from structure_model import t5gemma2 as T
from structure_model.data import AD, TYPES
from text_ads import time_features
from text_ads.windows import IGNORE


@dataclass(frozen=True)
class LossWeights:
    type: float = 1.0
    start: float = 1.0
    title: float = 0.3
    start_positive: float = 20.0  # chapter starts are about 0.2% of words


def init_heads(key, hidden: int) -> dict:
    k1, k2 = jax.random.split(key)
    return {
        "time_proj.weight": jnp.zeros((hidden, time_features.COUNT), jnp.float32),
        "type_head.weight": jax.random.normal(k1, (len(TYPES), hidden)) * 0.02,
        "type_head.bias": jnp.zeros((len(TYPES),), jnp.float32),
        "start_head.weight": jax.random.normal(k2, (1, hidden)) * 0.02,
        # Starts are rare; begin near their base rate.
        "start_head.bias": jnp.full((1,), -6.0, jnp.float32),
    }


def encode(params, cfg: T.Config, batch):
    extra = batch["time"] @ params["time_proj.weight"].T
    states = T.encode(params, cfg.encoder, batch["input_ids"], batch["attention_mask"], extra)
    type_logits = states @ params["type_head.weight"].T + params["type_head.bias"]
    start_logits = (states @ params["start_head.weight"].T + params["start_head.bias"])[..., 0]
    return states, type_logits, start_logits


def title_logits(params, cfg: T.Config, states, batch):
    """``[B, K, T, vocab]`` for every title slot, each attending to its span."""
    b, k, t = batch["title_inputs"].shape
    flat_states = jnp.repeat(states, k, axis=0)  # [B*K, L, H]
    span = batch["title_span"].reshape(b * k, -1) * jnp.repeat(batch["attention_mask"], k, axis=0)
    logits = T.decode(params, cfg.decoder, batch["title_inputs"].reshape(b * k, t), flat_states, span)
    return logits.reshape(b, k, t, -1)


def losses(params, cfg: T.Config, batch, weights: LossWeights = LossWeights()):
    states, type_logits, start_logits = encode(params, cfg, batch)
    logp = jax.nn.log_softmax(type_logits.astype(jnp.float32), axis=-1)
    kind = batch["type"]
    known = kind >= 0
    picked = jnp.take_along_axis(logp, jnp.clip(kind, 0)[..., None], axis=-1)[..., 0]
    # Ad-only episodes: the word is known not to be an ad, its type is not.
    not_ad = jax.nn.logsumexp(jnp.delete(logp, AD, axis=-1, assume_unique_indices=True), axis=-1)
    type_nll = jnp.where(known, -picked, jnp.where(kind == -1, -not_ad, 0.0))
    type_count = jnp.maximum(jnp.sum(kind != IGNORE), 1)
    type_loss = jnp.sum(type_nll) / type_count

    target = batch["start"]
    valid = target >= 0
    z = start_logits.astype(jnp.float32)
    bce = (weights.start_positive * jnp.clip(target, 0) * jax.nn.softplus(-z)
           + (1 - jnp.clip(target, 0)) * jax.nn.softplus(z))
    start_loss = jnp.sum(jnp.where(valid, bce, 0.0)) / jnp.maximum(jnp.sum(valid), 1)

    title = title_logits(params, cfg, states, batch).astype(jnp.float32)
    tlogp = jax.nn.log_softmax(title, axis=-1)
    tnll = -jnp.take_along_axis(tlogp, batch["title_targets"][..., None], axis=-1)[..., 0]
    scored = batch["title_scored"]
    title_loss = jnp.sum(tnll * scored) / jnp.maximum(jnp.sum(scored), 1)

    total = weights.type * type_loss + weights.start * start_loss + weights.title * title_loss
    return total, {"type": type_loss, "start": start_loss, "title": title_loss}


def predict(params, cfg: T.Config, batch):
    """Per-token type probabilities and start probabilities."""
    _, type_logits, start_logits = encode(params, cfg, batch)
    return jax.nn.softmax(type_logits, axis=-1), jax.nn.sigmoid(start_logits)


def to_numpy(params: dict) -> dict:
    return {k: np.asarray(v) for k, v in params.items()}


def save_params(path, params: dict) -> None:
    """bf16, stored as its raw 16 bits (npz has no bfloat16): half the size of
    float32, and the checkpoint itself is bf16."""
    np.savez(path, **{k: np.asarray(v, np.float32).astype(ml_dtypes.bfloat16).view(np.uint16)
                      for k, v in params.items()})


def load_params(path) -> dict:
    with np.load(path) as z:
        return {k: z[k].view(ml_dtypes.bfloat16).astype(np.float32) for k in z.files}
