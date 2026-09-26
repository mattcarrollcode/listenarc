"""Checkpoint selection: loss and fixed-hysteresis metrics on the selection role.

This ranks epochs during training only. Graded evaluation lives in
``evaluate.py`` and ``grade.py``.
"""

from __future__ import annotations

import math

import numpy as np
import torch

from .decode import DecodeConfig, Word as EvidenceWord, hysteresis
from .model import window_losses
from .predict import batch_inputs, dense_from_logits
from .runtime import _autocast, _progress
from .splits import require_role


EDGE_SECONDS = 120.0


CONTENT_LOSS_LIMIT = 0.0005


def _truth_intervals(episode):
    result = []
    first = None
    for word in episode.words:
        if word.ad_start:
            first = word.start
        if word.ad_end:
            if first is None:
                raise ValueError("ad end without start")
            result.append((first, word.end))
            first = None
    if first is not None:
        raise ValueError("unterminated ad")
    return result


def _union(intervals):
    result = []
    for first, last in sorted(intervals):
        if result and first <= result[-1][1]:
            result[-1] = (result[-1][0], max(last, result[-1][1]))
        else:
            result.append((first, last))
    return result


def _overlap(a, b):
    i = j = 0
    seconds = 0.0
    while i < len(a) and j < len(b):
        seconds += max(0.0, min(a[i][1], b[j][1]) - max(a[i][0], b[j][0]))
        if a[i][1] <= b[j][1]:
            i += 1
        else:
            j += 1
    return seconds


def _edge_region(duration: float) -> list[tuple[float, float]]:
    """First and last EDGE_SECONDS of an episode, merged when they meet."""
    return _union([(0.0, min(EDGE_SECONDS, duration)), (max(0.0, duration - EDGE_SECONDS), duration)])


def _selection_evaluation(model, catalog, split, cache, *, device, pos_weight, limit=None,
                          precision="fp32", microbatch=1, timing_absent=False,
                          log_every_windows=16, details: list | None = None):
    """One pass over the selection role: mean window loss and hysteresis metrics.

    The fixed hysteresis operating point is for checkpoint ranking only, never
    human32. Ad-free episodes also report wrongly skipped seconds within the
    first/last two minutes, where the timing prior is strongest.
    """
    ids = split["eligible_roles"]["selection"]
    if limit is not None:
        ids = ids[:limit]
    timing = getattr(model, "timing", False)
    total_loss = 0.0
    windows = 0
    ad_seconds = hit = false = content = complete = count = 0.0
    edge_false = edge_seconds = 0.0
    ad_free = 0
    model.eval()
    for eid in ids:
        require_role(split, eid, "selection")
        _progress("selection_episode", episode=eid)
        packed, vectors = cache.get(eid)
        outputs = []
        with torch.inference_mode():
            for first in range(0, len(packed), microbatch):
                rows = list(range(first, min(first + microbatch, len(packed))))
                inputs = batch_inputs(packed, rows, device, timing=timing, vectors=vectors,
                                      absent=timing_absent)
                labels = torch.from_numpy(packed.labels[rows].astype(np.float32)).to(device)
                supervised = torch.from_numpy(packed.supervised[rows]).to(device)
                with _autocast(device, precision):
                    heads = model(**inputs)
                    losses = window_losses(heads, labels, supervised, pos_weight=pos_weight)
                value = float(losses.sum())
                if not math.isfinite(value):
                    raise FloatingPointError(f"non-finite selection loss, episode={eid}")
                total_loss += value
                windows += len(rows)
                outputs.append(torch.stack([head.float() for head in heads], dim=-1).cpu().numpy())
                if windows % log_every_windows == 0:
                    _progress("selection_loss", windows=windows, loss=total_loss / windows)
        episode = catalog.episode(eid, role="selection")
        dense = dense_from_logits(episode, packed, np.concatenate(outputs))
        evidence = [EvidenceWord(row["id"], row["start"], row["end"], row["adness_logit"],
                                 row["start_logit"], row["end_logit"]) for row in dense["words"]]
        predicted = _union([(span.start, span.end) for span in hysteresis(evidence, DecodeConfig())])
        truth_ads = _truth_intervals(episode)
        truth = _union(truth_ads)
        covered = _overlap(truth, predicted)
        ad_length = sum(end - start for start, end in truth)
        ad_seconds += ad_length
        hit += covered
        false += sum(end - start for start, end in predicted) - covered
        content += episode.duration_seconds - ad_length
        for interval in truth_ads:
            count += 1
            if _overlap([interval], predicted) >= interval[1] - interval[0] - 1e-6:
                complete += 1
        if details is not None:
            details.append({"episode_id": eid, "duration_seconds": episode.duration_seconds,
                            "truth": truth, "predicted": predicted})
        if not truth_ads:
            region = _edge_region(episode.duration_seconds)
            ad_free += 1
            edge_seconds += sum(end - start for start, end in region)
            edge_false += _overlap(region, predicted)
    if not windows:
        raise ValueError("selection role has no windows")
    if not ad_seconds or content <= 0 or not count:
        raise ValueError("selection role lacks measurable ads/content")
    metrics = {"ad_time_recall": hit / ad_seconds,
               "content_loss_fraction": false / content,
               "complete_ad_rate": complete / count,
               "ad_seconds": ad_seconds, "content_seconds": content,
               "ad_free_episodes": ad_free,
               "ad_free_edge_seconds": edge_seconds,
               "ad_free_edge_false_seconds": edge_false,
               "ad_free_edge_false_fraction": edge_false / edge_seconds if edge_seconds else None}
    return total_loss / windows, metrics


def _selection_rank(metrics, loss):
    safe = metrics["content_loss_fraction"] <= CONTENT_LOSS_LIMIT
    return (safe, metrics["ad_time_recall"], metrics["complete_ad_rate"],
            -metrics["content_loss_fraction"], -loss)
