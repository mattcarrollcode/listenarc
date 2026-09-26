"""Tokenized, windowed episodes cached once per campaign, and training batches."""

from __future__ import annotations

from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import uuid

import numpy as np
import torch

from . import time_features
from .data import Catalog
from .predict import batch_inputs
from .runtime import _digest, _write_new_json
from .windows import make_windows, pack_windows, PackedWindows


class WindowCache:
    """Tokenized, windowed episodes stored once and shared by every run.

    The directory name is a digest of everything that determines the arrays
    (tokenizer, window policy, timing schema, windowing source, corpus manifest).
    Each file also records its transcript hash, checked against the manifest.
    """

    def __init__(self, directory: Path, catalog: Catalog, tokenizer, *, tokenizer_sha256: str,
                 max_length: int, overlap: int):
        source = Path(__file__).resolve().parent
        key = {"kind": "window-cache-v1", "tokenizer_sha256": tokenizer_sha256,
               "max_length": max_length, "overlap": overlap,
               "time_features": time_features.DIGEST,
               "corpus_manifest_sha256": catalog.manifest_sha256,
               "source_sha256": {name: _digest(source / name)
                                 for name in ("windows.py", "time_features.py", "data.py")}}
        digest = hashlib.sha256(json.dumps(key, sort_keys=True).encode()).hexdigest()
        self.root = Path(directory) / digest[:20]
        _write_new_json(self.root / "key.json", key)
        self.catalog, self.tokenizer = catalog, tokenizer
        self.max_length, self.overlap = max_length, overlap
        self._load = lru_cache(maxsize=8)(self._read)

    def _path(self, episode_id: str) -> Path:
        return self.root / f"{hashlib.sha256(episode_id.encode()).hexdigest()}.npz"

    def _transcript_sha256(self, episode_id: str) -> str:
        return self.catalog.rows[episode_id]["files"]["transcript"]["sha256"]

    def ensure(self, episode_id: str, role: str) -> None:
        path = self._path(episode_id)
        if path.exists():
            return
        episode = self.catalog.episode(episode_id, role=role)
        packed = pack_windows(episode_id, make_windows(
            episode, self.tokenizer, max_length=self.max_length, overlap=self.overlap))
        temp = path.with_name(path.name + f".{uuid.uuid4().hex}.tmp.npz")
        np.savez(temp, **packed.arrays(), vectors=time_features.episode_vectors(episode),
                 episode_id=np.array(episode_id), transcript_sha256=np.array(
                     self._transcript_sha256(episode_id)))
        os.replace(temp, path)

    def _read(self, episode_id: str) -> tuple[PackedWindows, np.ndarray]:
        with np.load(self._path(episode_id), allow_pickle=False) as data:
            if (str(data["episode_id"]) != episode_id or
                    str(data["transcript_sha256"]) != self._transcript_sha256(episode_id)):
                raise ValueError(f"window cache identity mismatch: {episode_id}")
            packed = PackedWindows(episode_id, *(data[name] for name in (
                "input_ids", "attention_mask", "word_index", "first_subword", "supervised", "labels")))
            return packed, data["vectors"]

    def get(self, episode_id: str) -> tuple[PackedWindows, np.ndarray]:
        return self._load(episode_id)

    def count(self, episode_id: str) -> int:
        return len(self.get(episode_id)[0])

    def derived(self, name: str, inputs: dict, compute):
        """JSON computed from this cache's corpus once per campaign, not per run.

        The cache directory already binds the corpus manifest; ``inputs`` must
        name everything else the value depends on (code, benchmark, IDs).
        """
        key = hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()[:20]
        path = self.root / f"{name}-{key}.json"
        if path.exists():
            return json.loads(path.read_text())
        value = compute()
        temp = path.with_name(f"{path.name}.{uuid.uuid4().hex}.tmp")
        temp.write_text(json.dumps(value, sort_keys=True))
        os.replace(temp, path)
        return value


def _batch(items, cache: WindowCache, *, device, timing, absent_for):
    """Stack (episode_id, window) items into model inputs, labels and loss mask."""
    parts = []
    for eid, window in items:
        packed, vectors = cache.get(eid)
        parts.append(batch_inputs(packed, [window], "cpu", timing=timing, vectors=vectors,
                                  absent=absent_for(eid)) | {
            "labels": torch.from_numpy(packed.labels[[window]].astype(np.float32)),
            "supervised": torch.from_numpy(packed.supervised[[window]])})
    stacked = {key: torch.cat([part[key] for part in parts]).to(device) for key in parts[0]}
    return ({key: stacked[key] for key in ("input_ids", "attention_mask", "time_features")
             if key in stacked}, stacked["labels"], stacked["supervised"])
