"""ModernBERT encoder with independent dense ad, start and end logits.

The timed architecture adds episode timing (``time_features.py``) to the token
embeddings through a small MLP whose output layer starts at zero, so a fresh
timed model computes exactly what the text-only model computes.
"""

from __future__ import annotations

from pathlib import Path

import torch
from torch import nn
from transformers import ModernBertModel, AutoTokenizer

from . import BACKBONE_ID, BACKBONE_REVISION
from . import time_features as timing_spec


TEXT_SCHEMA = "modernbert-text-v1"
TIMED_SCHEMA = "modernbert-time-v1"
ARCHITECTURES = {"text": TEXT_SCHEMA, "timed": TIMED_SCHEMA}


def cached_backbone_path() -> Path:
    """Require the immutable upstream revision; no floating model downloads."""
    from huggingface_hub import snapshot_download

    return Path(snapshot_download(
        repo_id=BACKBONE_ID, revision=BACKBONE_REVISION,
        local_files_only=True,
        allow_patterns=["config.json", "model.safetensors", "tokenizer.json",
                        "tokenizer_config.json", "special_tokens_map.json"],
    ))


def load_tokenizer(path: Path | None = None):
    return AutoTokenizer.from_pretrained(
        str(path or cached_backbone_path()), use_fast=True, local_files_only=True)


class ModernBertAdModel(nn.Module):
    def __init__(self, backbone: ModernBertModel, *, timing: bool = False):
        super().__init__()
        self.backbone = backbone
        self.timing = timing
        hidden = backbone.config.hidden_size
        self.ad_head = nn.Linear(hidden, 1)
        self.start_head = nn.Linear(hidden, 1)
        self.end_head = nn.Linear(hidden, 1)
        for head in (self.ad_head, self.start_head, self.end_head):
            nn.init.normal_(head.weight, std=0.02)
            nn.init.zeros_(head.bias)
        if timing:
            self.time_mlp = nn.Sequential(nn.Linear(timing_spec.COUNT, 64), nn.GELU(),
                                          nn.Linear(64, hidden))
            nn.init.zeros_(self.time_mlp[2].weight)
            nn.init.zeros_(self.time_mlp[2].bias)

    @property
    def schema(self) -> str:
        return TIMED_SCHEMA if self.timing else TEXT_SCHEMA

    @classmethod
    def from_pretrained(cls, path: Path | None = None, *, attention: str = "eager",
                        timing: bool = False) -> "ModernBertAdModel":
        backbone = ModernBertModel.from_pretrained(
            str(path or cached_backbone_path()),
            attn_implementation=attention, local_files_only=True,
            dtype=torch.float32,
        )
        return cls(backbone, timing=timing)

    def forward(self, input_ids: torch.Tensor, attention_mask: torch.Tensor,
                time_features: torch.Tensor | None = None):
        if self.timing:
            if time_features is None or tuple(time_features.shape) != (*input_ids.shape, timing_spec.COUNT):
                raise ValueError("timed model requires time_features [B,T,5]")
            embeddings = self.backbone.embeddings.tok_embeddings(input_ids)
            embeddings = embeddings + self.time_mlp(time_features.to(embeddings.dtype))
            hidden = self.backbone(inputs_embeds=embeddings, attention_mask=attention_mask,
                                   return_dict=False)[0]
        else:
            if time_features is not None:
                raise ValueError("text-only model does not accept time_features")
            hidden = self.backbone(input_ids=input_ids, attention_mask=attention_mask,
                                   return_dict=False)[0]
        return (self.ad_head(hidden).squeeze(-1),
                self.start_head(hidden).squeeze(-1),
                self.end_head(hidden).squeeze(-1))


def require_full_fine_tuning(model: nn.Module) -> dict:
    """Every parameter trains; returns counts and a name digest for receipts."""
    import hashlib

    names = [name for name, _ in model.named_parameters()]
    frozen = [name for name, parameter in model.named_parameters() if not parameter.requires_grad]
    if frozen:
        raise ValueError(f"frozen parameters are not allowed: {frozen[:5]}")
    total = sum(parameter.numel() for parameter in model.parameters())
    return {"total_parameters": total, "trainable_parameters": total,
            "parameter_names_sha256": hashlib.sha256("\n".join(names).encode()).hexdigest()}


def checkpoint_schema(path: Path) -> str:
    """Architecture recorded in a best-model file; legacy files are text-only."""
    from safetensors import safe_open

    with safe_open(str(path), framework="pt") as handle:
        metadata = handle.metadata() or {}
    schema = metadata.get("schema", TEXT_SCHEMA)
    if schema not in ARCHITECTURES.values():
        raise ValueError(f"unknown checkpoint schema: {schema}")
    return schema


def load_checkpoint(path: Path, backbone: Path | None = None) -> ModernBertAdModel:
    """Strictly load a best-model file into the architecture its metadata names."""
    from safetensors.torch import load_file

    model = ModernBertAdModel.from_pretrained(backbone, timing=checkpoint_schema(path) == TIMED_SCHEMA)
    model.load_state_dict(load_file(str(path), device="cpu"), strict=True)
    return model


def window_losses(logits, labels, supervised, *, pos_weight: float) -> torch.Tensor:
    """Per-window loss ``[B]``: each window's mean over its own supervised tokens.

    Labels are [B,T,3], with first-subword supervision mask [B,T]. Summing these
    and dividing by the effective batch equals the historical one-window loop.
    """
    import torch.nn.functional as functional

    if labels.shape[-1] != 3 or supervised.shape != labels.shape[:2]:
        raise ValueError("incompatible label/mask shape")
    mask = supervised.bool()
    counts = mask.sum(dim=1)
    if (counts == 0).any():
        raise ValueError("empty supervised batch")
    total = None
    for index, values in enumerate(logits):
        target = labels[..., index].float()
        positive_weight = torch.as_tensor(
            min(max(pos_weight, 1.0), 25.0) if index == 0 else min(max(pos_weight, 1.0), 100.0),
            device=values.device,
        )
        per_token = functional.binary_cross_entropy_with_logits(
            values.float(), target.clamp(min=0), pos_weight=positive_weight, reduction="none")
        part = (per_token * mask).sum(dim=1) / counts
        total = part if total is None else total + 0.25 * part
    return total


def masked_loss(logits, labels, supervised, *, pos_weight: float) -> torch.Tensor:
    """Mean of per-window losses (identical to the historical scalar for B=1)."""
    return window_losses(logits, labels, supervised, pos_weight=pos_weight).mean()
