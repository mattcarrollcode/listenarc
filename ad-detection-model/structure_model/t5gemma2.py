"""T5Gemma 2's text encoder and decoder in JAX, matching Hugging Face's.

No JAX weights are published, so parameters are a flat dict keyed by the
PyTorch state-dict names (``encoder.text_model.layers.0.self_attn.q_proj.weight``)
and loaded straight from the safetensors. Linear weights keep PyTorch's
``[out, in]`` layout. The vision tower is not implemented: the structure
model reads text only.
"""

from __future__ import annotations

from dataclasses import dataclass, field
import math

import jax
import jax.numpy as jnp
import ml_dtypes

ENC = "encoder.text_model."
DEC = "decoder."
NEG = -1e30  # additive mask value; float32 softmax keeps it finite


@dataclass(frozen=True)
class TextConfig:
    vocab_size: int
    hidden_size: int
    intermediate_size: int
    num_hidden_layers: int
    num_attention_heads: int
    num_key_value_heads: int
    head_dim: int
    layer_types: tuple[str, ...]
    sliding_window: int
    rope_theta: dict = field(default_factory=lambda: {"full_attention": 1_000_000.0,
                                                      "sliding_attention": 10_000.0})
    query_pre_attn_scalar: float = 256.0
    rms_norm_eps: float = 1e-6
    final_logit_softcapping: float | None = None
    eoi_token_index: int = 256_000
    # Linear rope scaling per layer type (T5Gemma 2 270M: 8 on global layers).
    rope_factor: dict = field(default_factory=lambda: {"full_attention": 8.0,
                                                       "sliding_attention": 1.0})

    @classmethod
    def from_hf(cls, text_config, eoi_token_index: int, softcap=None) -> "TextConfig":
        rope = text_config.rope_parameters
        return cls(text_config.vocab_size, text_config.hidden_size, text_config.intermediate_size,
                   text_config.num_hidden_layers, text_config.num_attention_heads,
                   text_config.num_key_value_heads, text_config.head_dim,
                   tuple(text_config.layer_types), text_config.sliding_window,
                   {k: float(v["rope_theta"]) for k, v in rope.items()},
                   float(text_config.query_pre_attn_scalar), text_config.rms_norm_eps,
                   softcap, eoi_token_index,
                   {k: float(v.get("factor", 1.0)) if v.get("rope_type") == "linear" else 1.0
                    for k, v in rope.items()})


@dataclass(frozen=True)
class Config:
    encoder: TextConfig
    decoder: TextConfig

    @classmethod
    def from_hf(cls, config) -> "Config":
        eoi = config.eoi_token_index
        return cls(TextConfig.from_hf(config.encoder.text_config, eoi),
                   TextConfig.from_hf(config.decoder, eoi, config.decoder.final_logit_softcapping))


def rms_norm(x, weight, eps):
    x32 = x.astype(jnp.float32)
    normed = x32 * jax.lax.rsqrt(jnp.mean(x32 * x32, axis=-1, keepdims=True) + eps)
    return (normed * (1.0 + weight.astype(jnp.float32))).astype(x.dtype)


def linear(x, weight):
    return x @ weight.T


def rope(positions, head_dim, theta, factor=1.0):
    """cos and sin, ``[B, T, head_dim]``, in the rotate-half layout."""
    inv = 1.0 / (theta ** (jnp.arange(0, head_dim, 2, dtype=jnp.float32) / head_dim)) / factor
    freqs = positions[..., None].astype(jnp.float32) * inv
    emb = jnp.concatenate([freqs, freqs], axis=-1)
    return jnp.cos(emb), jnp.sin(emb)


def apply_rope(x, cos, sin):
    """``x`` is ``[B, H, T, D]``."""
    half = x.shape[-1] // 2
    rotated = jnp.concatenate([-x[..., half:], x[..., :half]], axis=-1)
    return x * cos[:, None] + rotated * sin[:, None]


def embed_scale(cfg: TextConfig) -> float:
    # sqrt(hidden) rounded to bfloat16, as in the bf16 checkpoint's own code
    # (25.25, not 25.298, for 640).
    return float(ml_dtypes.bfloat16(math.sqrt(cfg.hidden_size)))


def embed(params, cfg: TextConfig, ids):
    # The decoder's embeddings are tied to the encoder's.
    table = params[ENC + "embed_tokens.weight"]
    x = table[ids] * embed_scale(cfg)
    eoi = params[ENC + "embed_tokens.eoi_embedding"]
    return jnp.where((ids == cfg.eoi_token_index)[..., None], eoi.astype(x.dtype), x)


def heads(x, weight, n, head_dim):
    b, t, _ = x.shape
    return linear(x, weight).reshape(b, t, n, head_dim).transpose(0, 2, 1, 3)


def attend(q, k, v, mask, cfg: TextConfig):
    """Grouped-query attention; ``mask`` is additive, ``[B, 1|H, Tq, Tk]``."""
    groups = cfg.num_attention_heads // cfg.num_key_value_heads
    k = jnp.repeat(k, groups, axis=1)
    v = jnp.repeat(v, groups, axis=1)
    scores = jnp.einsum("bhqd,bhkd->bhqk", q, k) * cfg.query_pre_attn_scalar ** -0.5
    weights = jax.nn.softmax(scores.astype(jnp.float32) + mask, axis=-1).astype(q.dtype)
    out = jnp.einsum("bhqk,bhkd->bhqd", weights, v)
    b, h, t, d = out.shape
    return out.transpose(0, 2, 1, 3).reshape(b, t, h * d)


def mlp(params, p, x):
    gate = jax.nn.gelu(linear(x, params[p + "mlp.gate_proj.weight"]), approximate=True)
    return linear(gate * linear(x, params[p + "mlp.up_proj.weight"]), params[p + "mlp.down_proj.weight"])


def _additive(allowed):
    return jnp.where(allowed, 0.0, NEG).astype(jnp.float32)


def encoder_masks(cfg: TextConfig, attention_mask):
    """Bidirectional masks per layer type; ``attention_mask`` is ``[B, T]`` of 0/1."""
    t = attention_mask.shape[1]
    keys = attention_mask[:, None, None, :].astype(bool)
    dist = jnp.arange(t)[:, None] - jnp.arange(t)[None, :]  # query - key
    left, right = (cfg.sliding_window + 1) // 2, cfg.sliding_window // 2 + 1
    window = ((dist >= 0) & (dist < left)) | ((dist < 0) & (-dist < right))
    return {"full_attention": _additive(keys),
            "sliding_attention": _additive(keys & window[None, None])}


def encode(params, cfg: TextConfig, ids, attention_mask, extra_embeddings=None):
    """Encoder hidden states ``[B, T, hidden]``. ``extra_embeddings`` is added to
    the scaled token embeddings (the structure model's timing input)."""
    x = embed(params, cfg, ids)
    if extra_embeddings is not None:
        x = x + extra_embeddings.astype(x.dtype)
    positions = jnp.broadcast_to(jnp.arange(ids.shape[1]), ids.shape)
    masks = encoder_masks(cfg, attention_mask)
    ropes = {k: rope(positions, cfg.head_dim, theta, cfg.rope_factor.get(k, 1.0))
             for k, theta in cfg.rope_theta.items()}
    for i, kind in enumerate(cfg.layer_types):
        p = f"{ENC}layers.{i}."
        h = rms_norm(x, params[p + "pre_self_attn_layernorm.weight"], cfg.rms_norm_eps)
        q = heads(h, params[p + "self_attn.q_proj.weight"], cfg.num_attention_heads, cfg.head_dim)
        k = heads(h, params[p + "self_attn.k_proj.weight"], cfg.num_key_value_heads, cfg.head_dim)
        v = heads(h, params[p + "self_attn.v_proj.weight"], cfg.num_key_value_heads, cfg.head_dim)
        q = rms_norm(q, params[p + "self_attn.q_norm.weight"], cfg.rms_norm_eps)
        k = rms_norm(k, params[p + "self_attn.k_norm.weight"], cfg.rms_norm_eps)
        cos, sin = ropes[kind]
        q, k = apply_rope(q, cos, sin), apply_rope(k, cos, sin)
        h = linear(attend(q, k, v, masks[kind], cfg), params[p + "self_attn.o_proj.weight"])
        x = x + rms_norm(h, params[p + "post_self_attn_layernorm.weight"], cfg.rms_norm_eps)
        h = rms_norm(x, params[p + "pre_feedforward_layernorm.weight"], cfg.rms_norm_eps)
        h = mlp(params, p, h)
        x = x + rms_norm(h, params[p + "post_feedforward_layernorm.weight"], cfg.rms_norm_eps)
    return rms_norm(x, params[ENC + "norm.weight"], cfg.rms_norm_eps)


def decode(params, cfg: TextConfig, ids, encoder_states, cross_mask):
    """Decoder logits ``[B, T, vocab]`` for a full (teacher-forced) target.

    ``cross_mask`` is ``[B, Te]`` (or ``[B, T, Te]`` to give each target
    position its own allowed encoder span) of 0/1.
    """
    x = embed(params, cfg, ids)
    b, t = ids.shape
    positions = jnp.broadcast_to(jnp.arange(t), ids.shape)
    dist = jnp.arange(t)[:, None] - jnp.arange(t)[None, :]
    causal = dist >= 0
    sliding = causal & (dist < cfg.sliding_window)
    cross = cross_mask[:, None, None, :] if cross_mask.ndim == 2 else cross_mask[:, None]
    cross = jnp.broadcast_to(cross.astype(bool), (b, 1, t, encoder_states.shape[1]))
    masks = {kind: _additive(jnp.concatenate(
        [jnp.broadcast_to(self_mask[None, None], (b, 1, t, t)), cross], axis=-1))
        for kind, self_mask in (("full_attention", causal), ("sliding_attention", sliding))}
    ropes = {k: rope(positions, cfg.head_dim, theta, cfg.rope_factor.get(k, 1.0))
             for k, theta in cfg.rope_theta.items()}
    for i, kind in enumerate(cfg.layer_types):
        p = f"{DEC}layers.{i}."
        h = rms_norm(x, params[p + "pre_self_attn_layernorm.weight"], cfg.rms_norm_eps)
        q = heads(h, params[p + "self_attn.q_proj.weight"], cfg.num_attention_heads, cfg.head_dim)
        k = heads(h, params[p + "self_attn.k_proj.weight"], cfg.num_key_value_heads, cfg.head_dim)
        v = heads(h, params[p + "self_attn.v_proj.weight"], cfg.num_key_value_heads, cfg.head_dim)
        q = rms_norm(q, params[p + "self_attn.q_norm.weight"], cfg.rms_norm_eps)
        k = rms_norm(k, params[p + "self_attn.k_norm.weight"], cfg.rms_norm_eps)
        cos, sin = ropes[kind]
        q, k = apply_rope(q, cos, sin), apply_rope(k, cos, sin)
        # Merged attention: the same key/value projections over the encoder
        # states, with no rotary position on the cross keys.
        ck = heads(encoder_states, params[p + "self_attn.k_proj.weight"],
                   cfg.num_key_value_heads, cfg.head_dim)
        cv = heads(encoder_states, params[p + "self_attn.v_proj.weight"],
                   cfg.num_key_value_heads, cfg.head_dim)
        ck = rms_norm(ck, params[p + "self_attn.k_norm.weight"], cfg.rms_norm_eps)
        h = attend(q, jnp.concatenate([k, ck], axis=2), jnp.concatenate([v, cv], axis=2),
                   masks[kind], cfg)
        h = linear(h, params[p + "self_attn.o_proj.weight"])
        x = x + rms_norm(h, params[p + "post_self_attn_layernorm.weight"], cfg.rms_norm_eps)
        h = rms_norm(x, params[p + "pre_feedforward_layernorm.weight"], cfg.rms_norm_eps)
        h = mlp(params, p, h)
        x = x + rms_norm(h, params[p + "post_feedforward_layernorm.weight"], cfg.rms_norm_eps)
    x = rms_norm(x, params[DEC + "norm.weight"], cfg.rms_norm_eps)
    # The output projection is tied to the encoder's token embeddings.
    logits = linear(x, params[ENC + "embed_tokens.weight"])
    if cfg.final_logit_softcapping:
        cap = cfg.final_logit_softcapping
        logits = jnp.tanh(logits / cap) * cap
    return logits


def text_params(state_dict, dtype=jnp.float32) -> dict:
    """The text encoder and decoder weights from a T5Gemma 2 state dict.

    The decoder's embeddings are tied to the encoder's, so only the encoder
    copy is kept.
    """
    keep = {}
    for name, tensor in state_dict.items():
        name = name.removeprefix("model.")
        # The safetensors file stores the text encoder as ``encoder.*``;
        # transformers renames it to ``encoder.text_model.*`` on load.
        if name.startswith("encoder.") and not name.startswith(
                ("encoder.text_model.", "encoder.vision_tower.", "encoder.multi_modal_projector.")):
            name = ENC + name.removeprefix("encoder.")
        if name.startswith(ENC) or (name.startswith(DEC) and "embed_tokens" not in name):
            array = tensor.float().numpy() if hasattr(tensor, "numpy") else tensor
            keep[name] = jnp.asarray(array, dtype=dtype)
    return keep
