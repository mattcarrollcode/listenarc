"""ModernBERT encoder with independent dense ad, start and end logits."""

from __future__ import annotations

from pathlib import Path

import torch
from torch import nn
from transformers import ModernBertModel, AutoTokenizer

from . import BACKBONE_ID, BACKBONE_REVISION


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
    def __init__(self, backbone: ModernBertModel):
        super().__init__()
        self.backbone = backbone
        self.ad_head = nn.Linear(backbone.config.hidden_size, 1)
        self.start_head = nn.Linear(backbone.config.hidden_size, 1)
        self.end_head = nn.Linear(backbone.config.hidden_size, 1)
        for head in (self.ad_head, self.start_head, self.end_head):
            nn.init.normal_(head.weight, std=0.02)
            nn.init.zeros_(head.bias)

    @classmethod
    def from_pretrained(cls, path: Path | None = None,
                        *, attention: str = "eager") -> "ModernBertAdModel":
        backbone = ModernBertModel.from_pretrained(
            str(path or cached_backbone_path()),
            attn_implementation=attention, local_files_only=True,
            dtype=torch.float32,
        )
        return cls(backbone)

    def forward(self, input_ids: torch.Tensor, attention_mask: torch.Tensor):
        hidden = self.backbone(
            input_ids=input_ids, attention_mask=attention_mask,
            return_dict=False,
        )[0]
        return (self.ad_head(hidden).squeeze(-1),
                self.start_head(hidden).squeeze(-1),
                self.end_head(hidden).squeeze(-1))


def masked_loss(logits, labels, supervised, *, pos_weight: float) -> torch.Tensor:
    """Labels are [B,T,3], with first-subword supervision mask [B,T]."""
    import torch.nn.functional as functional

    if labels.shape[-1] != 3 or supervised.shape != labels.shape[:2]:
        raise ValueError("incompatible label/mask shape")
    mask = supervised.bool()
    if not mask.any():
        raise ValueError("empty supervised batch")
    losses = []
    for index, values in enumerate(logits):
        target = labels[..., index].float()
        positive_weight = torch.as_tensor(
            min(max(pos_weight, 1.0), 25.0) if index == 0 else min(max(pos_weight, 1.0), 100.0),
            device=values.device,
        )
        part = functional.binary_cross_entropy_with_logits(
            values[mask], target[mask], pos_weight=positive_weight)
        losses.append(part)
    return losses[0] + 0.25 * (losses[1] + losses[2])
