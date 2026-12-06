"""Training windows for the structure model from ``structure-corpus-v1``.

Windows come from ``text_ads.windows.make_windows`` (2K tokens, each word
supervised once on its first subword), so the encoder sees the same text and
timing as the shipped ad model. Each supervised word carries:

- ``type``: one of the seven chapter types, or ``UNKNOWN`` for the non-ad
  words of ad-only episodes (they train only ad versus the rest);
- ``start``: the chapter-start target, the vote fraction at a voted start and
  0 elsewhere, masked where the type is unknown.

Titles: every chapter that starts in a window's supervised words and has a
title becomes a decoder example. The decoder reads ``"<type>:"`` then writes
the title, attending only to that chapter's tokens in the window.
"""

from __future__ import annotations

from dataclasses import dataclass
import json
from pathlib import Path

import numpy as np

from structure_labels import CHAPTER_TYPES
from text_ads import time_features
from text_ads.data import Catalog
from text_ads.windows import IGNORE, make_windows

TYPES = CHAPTER_TYPES  # teaser, intro, content, promo, housekeeping, outro, ad
AD = TYPES.index("ad")
UNKNOWN = -1
MAX_TITLES = 12  # per window
TITLE_TOKENS = 24  # decoder length, prefix and end token included


@dataclass
class EpisodeLabels:
    episode_id: str
    role: str
    status: str
    held_out: list[str]
    type: np.ndarray  # per word, int8
    start: np.ndarray  # per word, float32; -1 where masked
    chapter: np.ndarray  # per word, chapter number
    titles: dict[int, tuple[str, str]]  # chapter number -> (type, title)


def load_labels(doc: dict, word_ids: list[str]) -> EpisodeLabels:
    position = {w: i for i, w in enumerate(word_ids)}
    n = len(word_ids)
    kind = np.full(n, UNKNOWN, np.int8)
    start = np.full(n, -1.0, np.float32)
    chapter = np.full(n, -1, np.int32)
    titles = {}
    for span in doc["chapters"]:
        first, last = position[span["first_word_id"]], position[span["last_word_id"]]
        chapter[first:last + 1] = span["chapter"]
        if span["type"] == "unknown":
            continue
        kind[first:last + 1] = TYPES.index(span["type"])
        start[first:last + 1] = 0.0
        if span.get("chapter_start"):
            start[first] = float(span.get("votes", 1.0))
            if span["title"].strip():
                titles[span["chapter"]] = (span["type"], span["title"].strip())
    if doc["status"] == "ads_only":
        # Ad boundaries are known exactly even here; other starts are not.
        start[kind != AD] = -1.0
    return EpisodeLabels(doc["episode_id"], doc["role"], doc["status"], doc["held_out"],
                         kind, start, chapter, titles)


def title_example(tokenizer, kind: str, title: str) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Decoder input, target and loss mask; the ``"<type>:"`` prefix is not scored."""
    prefix = tokenizer(f"{kind}:", add_special_tokens=False)["input_ids"]
    body = tokenizer(" " + title, add_special_tokens=False)["input_ids"]
    body = body[:TITLE_TOKENS - len(prefix) - 1]
    ids = [tokenizer.bos_token_id] + prefix + body + [tokenizer.eos_token_id]
    inputs, targets = ids[:-1], ids[1:]
    scored = [0] * len(prefix) + [1] * (len(body) + 1)
    pad = TITLE_TOKENS - len(inputs)
    fill = tokenizer.pad_token_id
    return (np.array(inputs + [fill] * pad, np.int32), np.array(targets + [fill] * pad, np.int32),
            np.array(scored + [0] * pad, np.float32))


class WindowTokenizer:
    """``make_windows`` needs ``build_inputs_with_special_tokens``, which
    transformers 5 dropped. The encoder input carries no special tokens."""

    def __init__(self, tokenizer):
        self._tokenizer = tokenizer

    def __getattr__(self, name):
        return getattr(self._tokenizer, name)

    def __call__(self, *args, **kwargs):
        return self._tokenizer(*args, **kwargs)

    def num_special_tokens_to_add(self, pair=False):
        return 0

    def build_inputs_with_special_tokens(self, ids):
        return list(ids)


def episode_windows(catalog: Catalog, doc: dict, tokenizer, *, max_length: int = 2048,
                    overlap: int = 512) -> list[dict]:
    episode = catalog.episode(doc["episode_id"], role=doc["role"])
    labels = load_labels(doc, [w.id for w in episode.words])
    vectors = time_features.episode_vectors(episode)
    out = []
    for window in make_windows(episode, WindowTokenizer(tokenizer), max_length=max_length, overlap=overlap):
        index = np.array(window.word_indices, np.int32)
        supervised = np.array(window.supervised_center, bool)
        has_word = index >= 0
        safe = np.where(has_word, index, 0)
        kind = np.where(supervised, labels.type[safe], IGNORE).astype(np.int32)
        start = np.where(supervised, labels.start[safe], -1.0).astype(np.float32)
        chapter = np.where(has_word, labels.chapter[safe], -1)
        title_inputs = np.full((MAX_TITLES, TITLE_TOKENS), tokenizer.pad_token_id, np.int32)
        title_targets = title_inputs.copy()
        title_scored = np.zeros((MAX_TITLES, TITLE_TOKENS), np.float32)
        title_span = np.zeros((MAX_TITLES, max_length), np.int8)
        slot = 0
        for pos in np.flatnonzero(supervised & (start > 0)):
            number = int(chapter[pos])
            if number not in labels.titles or slot == MAX_TITLES:
                continue
            title_inputs[slot], title_targets[slot], title_scored[slot] = \
                title_example(tokenizer, *labels.titles[number])
            title_span[slot] = chapter == number
            slot += 1
        out.append({
            "episode_id": doc["episode_id"], "window": window.index,
            "input_ids": np.array(window.input_ids, np.int32),
            "attention_mask": np.array(window.attention_mask, np.int32),
            "time": time_features.gather(vectors, index),
            "type": kind, "start": start,
            "title_inputs": title_inputs, "title_targets": title_targets,
            "title_scored": title_scored, "title_span": title_span,
        })
    return out


def corpus_docs(corpus: Path) -> list[dict]:
    return [json.loads(p.read_text()) for p in sorted((corpus / "episodes").glob("*.json"))]


def split(docs: list[dict]) -> dict[str, list[dict]]:
    """Fitting sets by role; held-out episodes never train or select."""
    sets = {"train": [], "selection": [], "calibration": [], "held_out": []}
    for d in docs:
        sets["held_out" if d["held_out"] else d["role"]].append(d)
    return sets


def stack(windows: list[dict]) -> dict[str, np.ndarray]:
    keys = [k for k in windows[0] if isinstance(windows[0][k], np.ndarray)]
    return {k: np.stack([w[k] for w in windows]) for k in keys}
