"""Vocabulary pruning: keep only the token ids the corpus (and any extra
English sample) uses, plus the specials.

The tokenizer still emits the original ids; ``lookup`` maps them to the
pruned ids, and an id outside the kept set becomes ``<unk>``. Pruning a
checkpoint gathers the kept rows of its (tied) embedding table.
"""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np

from structure_model.t5gemma2 import ENC

PAD_TO = 128  # embedding rows padded to a multiple, for TPU-friendly shapes


def build(counts: dict[int, int], specials: list[int], vocab_size: int,
          min_count: int = 1) -> dict:
    kept = sorted(set(specials) | {i for i, c in counts.items() if c >= min_count})
    size = -(-len(kept) // PAD_TO) * PAD_TO
    return {"kept": kept, "size": size, "original_size": vocab_size, "specials": specials}


def lookup(vocab: dict, unk_id: int) -> np.ndarray:
    table = np.full(vocab["original_size"], vocab["kept"].index(unk_id), np.int32)
    table[np.asarray(vocab["kept"])] = np.arange(len(vocab["kept"]), dtype=np.int32)
    return table


def prune_params(params: dict, vocab: dict) -> dict:
    out = dict(params)
    for name in (ENC + "embed_tokens.weight",):
        table = np.asarray(params[name])
        pruned = np.zeros((vocab["size"], table.shape[1]), table.dtype)
        pruned[:len(vocab["kept"])] = table[np.asarray(vocab["kept"])]
        out[name] = pruned
    return out


def save(vocab: dict, path: Path) -> None:
    path.write_text(json.dumps(vocab))


def load(path: Path) -> dict:
    return json.loads(path.read_text())
