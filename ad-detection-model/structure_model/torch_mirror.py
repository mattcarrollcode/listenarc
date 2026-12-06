"""A PyTorch copy of the structure model's inference path, for Core ML export.

It reads the same flat parameter dict as the JAX model and computes the same
outputs with fixed shapes: ``encode`` for one 2K-token window and
``decode_title`` for one title (recomputed each step, so no KV cache).

Core ML runs it in float16, where Gemma's activations overflow: the
pretrained encoder's residual stream reaches about 100,000 (float16 tops out
at 65,504), and RMSNorm squares it. So RMSNorm divides by each row's largest
magnitude before squaring, and the residual stream is carried scaled down by
``RESIDUAL_SCALE``. Every block reads its input through RMSNorm and the
output is normalized too, so the scale cancels; in float32 both changes leave
the model's outputs as they were.
"""

from __future__ import annotations


import torch
from torch import nn

from structure_model.t5gemma2 import DEC, ENC, TextConfig, embed_scale

NEG = -1e4  # fits float16
RESIDUAL_SCALE = 1 / 64


def rms_norm(x, w, eps):
    x32 = x.float()
    peak = x32.abs().amax(-1, keepdim=True).clamp_min(1e-4)
    y = x32 / peak
    # eps / peak**2, divided in two steps so float16 never forms peak**2.
    y = y * torch.rsqrt(y.pow(2).mean(-1, keepdim=True) + eps / peak / peak)
    return (y * (1.0 + w.float())).to(x.dtype)


def residual_eps(cfg) -> float:
    """Epsilon for norms that read the scaled residual stream, scaled to match."""
    return cfg.rms_norm_eps * RESIDUAL_SCALE ** 2


def rope_tables(length, head_dim, theta, factor=1.0):
    inv = 1.0 / (theta ** (torch.arange(0, head_dim, 2, dtype=torch.float32) / head_dim)) / factor
    freqs = torch.arange(length, dtype=torch.float32)[:, None] * inv
    emb = torch.cat([freqs, freqs], dim=-1)
    return emb.cos(), emb.sin()


def apply_rope(x, cos, sin, head_dim):
    half = head_dim // 2
    return x * cos + torch.cat([-x[..., half:], x[..., :half]], dim=-1) * sin


class Mirror(nn.Module):
    def __init__(self, params: dict, enc: TextConfig, dec: TextConfig, length: int, title_len: int):
        super().__init__()
        self.enc, self.dec = enc, dec
        self.length, self.title_len = length, title_len
        self.p = nn.ParameterDict({k.replace(".", "__"): nn.Parameter(torch.as_tensor(v), requires_grad=False)
                                   for k, v in params.items()})
        for name, cfg, n in (("enc", enc, length), ("dec", dec, title_len)):
            for kind, theta in cfg.rope_theta.items():
                cos, sin = rope_tables(n, cfg.head_dim, theta, cfg.rope_factor.get(kind, 1.0))
                self.register_buffer(f"{name}_{kind}_cos", cos, persistent=False)
                self.register_buffer(f"{name}_{kind}_sin", sin, persistent=False)
        dist = torch.arange(length)[:, None] - torch.arange(length)[None, :]
        left, right = (enc.sliding_window + 1) // 2, enc.sliding_window // 2 + 1
        window = ((dist >= 0) & (dist < left)) | ((dist < 0) & (-dist < right))
        self.register_buffer("enc_window", torch.where(window, 0.0, NEG), persistent=False)
        tdist = torch.arange(title_len)[:, None] - torch.arange(title_len)[None, :]
        self.register_buffer("dec_causal", torch.where(tdist >= 0, 0.0, NEG), persistent=False)
        self.register_buffer("dec_sliding", torch.where((tdist >= 0) & (tdist < dec.sliding_window), 0.0, NEG),
                             persistent=False)

    def w(self, name):
        return self.p[name.replace(".", "__")]

    def attention(self, cfg, p, x, kv, mask, cos, sin, cross=None):
        # Fixed shapes: traced shape arithmetic does not convert to Core ML.
        b, t = 1, (self.length if cfg is self.enc else self.title_len)
        q = (x @ self.w(p + "self_attn.q_proj.weight").T).view(b, t, cfg.num_attention_heads, cfg.head_dim).transpose(1, 2)
        k = (x @ self.w(p + "self_attn.k_proj.weight").T).view(b, t, cfg.num_key_value_heads, cfg.head_dim).transpose(1, 2)
        v = (x @ self.w(p + "self_attn.v_proj.weight").T).view(b, t, cfg.num_key_value_heads, cfg.head_dim).transpose(1, 2)
        q = rms_norm(q, self.w(p + "self_attn.q_norm.weight"), cfg.rms_norm_eps)
        k = rms_norm(k, self.w(p + "self_attn.k_norm.weight"), cfg.rms_norm_eps)
        q, k = apply_rope(q, cos, sin, cfg.head_dim), apply_rope(k, cos, sin, cfg.head_dim)
        if cross is not None:
            s = self.length
            ck = (cross @ self.w(p + "self_attn.k_proj.weight").T).view(b, s, cfg.num_key_value_heads, cfg.head_dim).transpose(1, 2)
            cv = (cross @ self.w(p + "self_attn.v_proj.weight").T).view(b, s, cfg.num_key_value_heads, cfg.head_dim).transpose(1, 2)
            ck = rms_norm(ck, self.w(p + "self_attn.k_norm.weight"), cfg.rms_norm_eps)
            k, v = torch.cat([k, ck], dim=2), torch.cat([v, cv], dim=2)
        groups = cfg.num_attention_heads // cfg.num_key_value_heads
        if groups > 1:
            k = k.repeat_interleave(groups, dim=1)
            v = v.repeat_interleave(groups, dim=1)
        scores = (q @ k.transpose(2, 3)) * cfg.query_pre_attn_scalar ** -0.5 + mask
        out = torch.softmax(scores.float(), dim=-1).to(q.dtype) @ v
        out = out.transpose(1, 2).reshape(b, t, -1)
        return out @ self.w(p + "self_attn.o_proj.weight").T

    def block(self, cfg, p, x, mask, cos, sin, cross=None):
        h = rms_norm(x, self.w(p + "pre_self_attn_layernorm.weight"), residual_eps(cfg))
        h = self.attention(cfg, p, h, None, mask, cos, sin, cross)
        x = x + RESIDUAL_SCALE * rms_norm(h, self.w(p + "post_self_attn_layernorm.weight"), cfg.rms_norm_eps)
        h = rms_norm(x, self.w(p + "pre_feedforward_layernorm.weight"), residual_eps(cfg))
        gate = torch.nn.functional.gelu(h @ self.w(p + "mlp.gate_proj.weight").T, approximate="tanh")
        h = (gate * (h @ self.w(p + "mlp.up_proj.weight").T)) @ self.w(p + "mlp.down_proj.weight").T
        return x + RESIDUAL_SCALE * rms_norm(h, self.w(p + "post_feedforward_layernorm.weight"), cfg.rms_norm_eps)

    def embed(self, ids, cfg):
        table = self.w(ENC + "embed_tokens.weight")
        return torch.nn.functional.embedding(ids, table) * (embed_scale(cfg) * RESIDUAL_SCALE)

    def encode(self, input_ids, attention_mask, time):
        """``[1, L]`` ids and mask, ``[1, L, 5]`` timing -> states, type logits, start logits."""
        cfg = self.enc
        x = self.embed(input_ids, cfg) + RESIDUAL_SCALE * (time @ self.w("time_proj.weight").T)
        keys = torch.where(attention_mask[:, None, None, :] > 0, 0.0, NEG)
        for i, kind in enumerate(cfg.layer_types):
            mask = keys + (self.enc_window if kind == "sliding_attention" else 0.0)
            cos, sin = getattr(self, f"enc_{kind}_cos"), getattr(self, f"enc_{kind}_sin")
            x = self.block(cfg, f"{ENC}layers.{i}.", x, mask, cos, sin)
        states = rms_norm(x, self.w(ENC + "norm.weight"), residual_eps(cfg))
        type_logits = states @ self.w("type_head.weight").T + self.w("type_head.bias")
        start_logits = (states @ self.w("start_head.weight").T + self.w("start_head.bias"))[..., 0]
        return states, type_logits, start_logits

    def decode_title(self, title_ids, states, span):
        """``[1, T]`` ids, ``[1, L, H]`` encoder states, ``[1, L]`` chapter span -> ``[1, T, V]``."""
        cfg = self.dec
        x = self.embed(title_ids, cfg)
        cross = torch.where(span[:, None, None, :] > 0, 0.0, NEG).expand(1, 1, self.title_len, self.length)
        for i, kind in enumerate(cfg.layer_types):
            self_mask = (self.dec_sliding if kind == "sliding_attention" else self.dec_causal)[None, None]
            mask = torch.cat([self_mask, cross], dim=-1)
            cos, sin = getattr(self, f"dec_{kind}_cos"), getattr(self, f"dec_{kind}_sin")
            x = self.block(cfg, f"{DEC}layers.{i}.", x, mask, cos, sin, cross=states)
        x = rms_norm(x, self.w(DEC + "norm.weight"), residual_eps(cfg))
        logits = x @ self.w(ENC + "embed_tokens.weight").T
        if cfg.final_logit_softcapping:
            logits = torch.tanh(logits / cfg.final_logit_softcapping) * cfg.final_logit_softcapping
        return logits


class Encode(nn.Module):
    def __init__(self, mirror):
        super().__init__()
        self.m = mirror

    def forward(self, input_ids, attention_mask, time):
        return self.m.encode(input_ids, attention_mask, time)


class DecodeTitle(nn.Module):
    def __init__(self, mirror):
        super().__init__()
        self.m = mirror

    def forward(self, title_ids, states, span):
        return self.m.decode_title(title_ids, states, span)
