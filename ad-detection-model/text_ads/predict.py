"""Whole-episode dense ModernBERT logits with deterministic overlap fusion."""

from __future__ import annotations

import numpy as np
import torch

from . import time_features
from .windows import PackedWindows, fuse_word_logits, make_windows, pack_windows


def batch_inputs(packed: PackedWindows, rows, device, *, timing: bool,
                 vectors: np.ndarray | None = None, absent: bool = False) -> dict:
    """Model keyword arguments for the selected window rows of one episode."""
    rows = np.asarray(rows)
    inputs = {"input_ids": torch.from_numpy(packed.input_ids[rows].astype(np.int64)).to(device),
              "attention_mask": torch.from_numpy(packed.attention_mask[rows].astype(np.int64)).to(device)}
    if timing:
        if vectors is None:
            raise ValueError("timed model requires episode timing vectors")
        features = time_features.gather(vectors, packed.word_index[rows], absent=absent)
        inputs["time_features"] = torch.from_numpy(features).to(device)
    return inputs


def window_logits(model, packed: PackedWindows, *, device="cpu", microbatch: int = 1,
                  vectors: np.ndarray | None = None, absent: bool = False) -> np.ndarray:
    """``[W, T, 3]`` float32 logits for every window of one episode."""
    timing = getattr(model, "timing", False)
    outputs = []
    model.eval()
    with torch.inference_mode():
        for first in range(0, len(packed), microbatch):
            rows = range(first, min(first + microbatch, len(packed)))
            heads = model(**batch_inputs(packed, rows, device, timing=timing,
                                         vectors=vectors, absent=absent))
            outputs.append(torch.stack([head.float() for head in heads], dim=-1).cpu().numpy())
    return np.concatenate(outputs)


def dense_from_logits(episode, packed: PackedWindows, logits: np.ndarray) -> dict:
    fused = fuse_word_logits(packed, logits, len(episode.words))
    words = [{"id": word.id, "start": word.start, "end": word.end, "text": word.text,
              "adness_logit": float(score[0]), "start_logit": float(score[1]),
              "end_logit": float(score[2])} for word, score in zip(episode.words, fused)]
    return {"episode_id": episode.episode_id, "duration_seconds": episode.duration_seconds,
            "words": words, "window_count": len(packed)}


def predict_episode(model, episode, tokenizer, *, device="cpu", max_length=2048,
                    overlap=512, microbatch: int = 1, timing_absent: bool = False) -> dict:
    """Timed models read ``episode.duration_seconds`` and word starts as inputs."""
    packed = pack_windows(episode.episode_id, make_windows(
        episode, tokenizer, max_length=max_length, overlap=overlap))
    vectors = time_features.episode_vectors(episode) if getattr(model, "timing", False) else None
    logits = window_logits(model, packed, device=device, microbatch=microbatch,
                           vectors=vectors, absent=timing_absent)
    return dense_from_logits(episode, packed, logits)
