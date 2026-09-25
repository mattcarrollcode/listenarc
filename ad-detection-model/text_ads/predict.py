"""Whole-episode dense ModernBERT logits with deterministic overlap fusion."""

from __future__ import annotations

import torch

from .windows import make_windows, overlap_weights


def predict_episode(model, episode, tokenizer, *, device="cpu", max_length=2048,
                    overlap=512) -> dict:
    windows = make_windows(episode, tokenizer, max_length=max_length, overlap=overlap)
    weighted = overlap_weights(windows)
    window_logits = []
    model.eval()
    with torch.inference_mode():
        for window in windows:
            ids = torch.tensor([window.input_ids], dtype=torch.long, device=device)
            mask = torch.tensor([window.attention_mask], dtype=torch.long, device=device)
            outputs = model(ids, mask)
            window_logits.append(tuple(item[0].float().cpu() for item in outputs))
    words = []
    for word in episode.words:
        contributors = weighted.get(word.id)
        if not contributors:
            raise ValueError(f"no prediction for word {word.id}")
        score = [sum(float(window_logits[wi][head][token]) * weight
                     for wi, token, weight in contributors) for head in range(3)]
        words.append({"id": word.id, "start": word.start, "end": word.end,
                      "text": word.text, "adness_logit": score[0],
                      "start_logit": score[1], "end_logit": score[2]})
    return {"episode_id": episode.episode_id, "duration_seconds": episode.duration_seconds,
            "words": words, "window_count": len(windows)}
