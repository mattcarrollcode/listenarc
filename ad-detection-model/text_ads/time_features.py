"""Per-word episode timing inputs; Swift mirrors this in ModernBERTTimeFeatures.

Each ASR word gets five float32 values computed from its start ``t`` and the
duration ``D`` of the exact transcribed audio asset. A word whose timing cannot
be trusted gets the absent state (five zeros), which is also what timing
dropout produces during training.
"""

from __future__ import annotations

import hashlib
import math

import numpy as np


SCHEMA = "listenarc-time-v1"
COUNT = 5
CAP_SECONDS = 86400.0
OVERSHOOT_SECONDS = 1.0
# Any change to the definition below must change SCHEMA; the digest binds both.
SPEC = (f"{SCHEMA}|elapsed,runtime,relative,remaining,available|"
        f"log1p(clamp(x,0,{CAP_SECONDS:g}))/log1p({CAP_SECONDS:g})|"
        f"absent=zeros|overshoot={OVERSHOOT_SECONDS:g}")
DIGEST = hashlib.sha256(SPEC.encode("utf-8")).hexdigest()
_LOG_CAP = math.log1p(CAP_SECONDS)


def _scaled(seconds: float) -> float:
    return math.log1p(min(max(seconds, 0.0), CAP_SECONDS)) / _LOG_CAP


def word_vector(start: float | None, duration: float | None) -> tuple[float, ...]:
    """Float32-rounded features for one word, or five zeros when absent."""
    if (start is None or duration is None or isinstance(start, bool) or isinstance(duration, bool)
            or not math.isfinite(start) or not math.isfinite(duration)
            or duration <= 0 or start < 0 or start > duration + OVERSHOOT_SECONDS):
        return (0.0,) * COUNT
    t = min(start, duration)
    values = (_scaled(t), _scaled(duration), min(max(t / duration, 0.0), 1.0),
              _scaled(duration - t), 1.0)
    return tuple(float(np.float32(value)) for value in values)


def episode_vectors(episode) -> np.ndarray:
    """``[N, 5]`` float32 for ``episode.words`` using ``episode.duration_seconds``."""
    return np.asarray([word_vector(word.start, episode.duration_seconds) for word in episode.words],
                      dtype=np.float32).reshape(len(episode.words), COUNT)


def gather(vectors: np.ndarray, word_index: np.ndarray, *, absent: bool = False) -> np.ndarray:
    """Map token word indices (``-1`` = no word) to ``[..., 5]`` features."""
    if vectors.ndim != 2 or vectors.shape[1] != COUNT:
        raise ValueError("invalid timing vector table")
    if absent:
        return np.zeros((*word_index.shape, COUNT), dtype=np.float32)
    padded = np.concatenate([vectors.astype(np.float32, copy=False),
                             np.zeros((1, COUNT), dtype=np.float32)])
    if word_index.size and (word_index.min() < -1 or word_index.max() >= len(vectors)):
        raise ValueError("token word index outside episode")
    return padded[np.where(word_index < 0, len(vectors), word_index)]


def dropout_episode(seed: int, epoch: int, episode_id: str, *, rate: float) -> bool:
    """Deterministic per-episode timing dropout decision, stable across resumes."""
    if not 0 <= rate <= 1:
        raise ValueError("invalid timing dropout rate")
    digest = hashlib.sha256(f"timing-dropout|{seed}|{epoch}|{episode_id}".encode()).digest()
    return int.from_bytes(digest[:8], "big") / 2 ** 64 < rate
