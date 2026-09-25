"""Fine-tune the pinned ModernBERT backbone on manifest-approved episodes only."""

from __future__ import annotations

import argparse
from contextlib import nullcontext
from datetime import datetime, timezone
from functools import lru_cache
import hashlib
from importlib import metadata
import json
import math
import os
from pathlib import Path
import platform
import random
import sys
import time
import uuid

import numpy as np
import torch
from safetensors.torch import save_file

from . import BACKBONE_ID, BACKBONE_REVISION
from . import time_features
from .data import Catalog
from .model import (ARCHITECTURES, ModernBertAdModel, cached_backbone_path, load_tokenizer,
                    require_full_fine_tuning, window_losses)
from .decode import DecodeConfig, Word as EvidenceWord, hysteresis
from .predict import batch_inputs, dense_from_logits
from .source import source_commit
from .splits import audit, require_role
from .windows import make_windows, pack_windows, PackedWindows


EDGE_SECONDS = 120.0
CONTENT_LOSS_LIMIT = 0.0005


def _write_new_json(path: Path, value: dict | list) -> None:
    content = json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + "\n"
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        if path.read_text() != content:
            raise ValueError(f"existing immutable run receipt differs: {path}")
    else:
        path.write_text(content)


def _atomic_torch(path: Path, value: dict, *, preserve_previous: bool = False) -> None:
    """Write a new generation; the prior latest becomes ``.previous.pt`` by rename.

    Renaming instead of copying avoids rewriting ~1.8 GB per save. If a crash
    lands between the two renames, only ``.previous.pt`` exists and
    ``_load_checkpoint`` falls back to it.
    """
    temp = path.with_suffix(path.suffix + ".tmp")
    with temp.open("wb") as handle:
        torch.save(value, handle)
        handle.flush()
        os.fsync(handle.fileno())
    if path.exists() and not preserve_previous:
        os.replace(path, path.with_suffix(".previous.pt"))
    os.replace(temp, path)


def _load_checkpoint(path: Path) -> tuple[dict, bool]:
    """Fall back on unreadable files only; identity mismatches still fail closed."""
    errors = []
    for candidate in (path, path.with_suffix(".previous.pt")):
        try:
            state = torch.load(candidate, map_location="cpu", weights_only=False)
            required = {"config", "inputs_sha256", "model", "optimizer", "scheduler",
                        "history", "best_loss", "best_epoch", "best_model", "next_epoch",
                        "python_rng", "torch_rng"}
            if not isinstance(state, dict) or not required.issubset(state):
                raise ValueError("incomplete training checkpoint")
        except Exception as error:
            errors.append(f"{candidate}: {type(error).__name__}: {error}")
            continue
        fallback = candidate != path
        if fallback:
            print(f"WARNING: latest checkpoint unreadable ({errors[0]}); "
                  f"resuming previous generation {candidate}", file=sys.stderr, flush=True)
        return state, fallback
    raise RuntimeError("No readable training checkpoint: " + "; ".join(errors))


def _digest(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def _save_best_model(run: Path, weights: dict, epoch: int, schema: str | None = None) -> dict:
    # Content addressing also permits a replayed epoch to produce different
    # weights without overwriting a file referenced by an older checkpoint.
    temp = run / f"best-model-{uuid.uuid4().hex}.tmp"
    save_file(weights, str(temp), metadata={"schema": schema} if schema else None)
    with temp.open("rb") as handle:
        os.fsync(handle.fileno())
    digest = _digest(temp)
    name = f"best-epoch-{epoch}-{digest}.safetensors"
    target = run / name
    if target.exists():
        if _digest(target) != digest:
            raise ValueError(f"immutable best model corrupted: {target}")
        temp.unlink()
    else:
        os.replace(temp, target)
    reference = {"epoch": epoch, "file": name, "sha256": digest}
    _restore_best_model(run, reference, epoch)
    return reference


def _restore_best_model(run: Path, reference: dict | None, best_epoch: int) -> None:
    import shutil

    canonical = run / "best-model.safetensors"
    if best_epoch == 0 and reference is None:
        if canonical.exists():
            # A crash may leave a selected model newer than the saved state.
            os.replace(canonical, run / f"best-uncommitted-{uuid.uuid4().hex}.safetensors")
        return
    if not isinstance(reference, dict):
        raise ValueError("checkpoint lacks best model binding")
    digest = reference.get("sha256", "")
    if (not isinstance(digest, str) or len(digest) != 64 or
            any(char not in "0123456789abcdef" for char in digest) or
            reference.get("epoch") != best_epoch or
            reference.get("file") != f"best-epoch-{best_epoch}-{digest}.safetensors"):
        raise ValueError("invalid checkpoint best model binding")
    source = run / reference["file"]
    if source.is_symlink() or not source.is_file() or _digest(source) != digest:
        raise ValueError(f"checkpoint best model missing or corrupted: {source}")
    temp = run / "best-model.safetensors.tmp"
    shutil.copyfile(source, temp)
    with temp.open("rb") as handle:
        os.fsync(handle.fileno())
    if _digest(temp) != digest:
        raise ValueError("best model copy failed integrity check")
    os.replace(temp, canonical)


def _device(requested: str = "auto") -> str:
    if requested not in ("auto", "cuda", "mps", "cpu"):
        raise ValueError(f"unknown device: {requested}")
    if requested == "auto":
        return ("cuda" if torch.cuda.is_available() else
                "mps" if torch.backends.mps.is_available() else "cpu")
    if requested == "cuda" and not torch.cuda.is_available():
        raise ValueError("CUDA requested but unavailable")
    if requested == "mps" and not torch.backends.mps.is_available():
        raise ValueError("MPS requested but unavailable")
    return requested


def _validate_precision(device: str, precision: str) -> None:
    if precision not in ("fp32", "bf16"):
        raise ValueError(f"unknown precision: {precision}")
    if precision == "bf16" and (device != "cuda" or
                                not torch.cuda.is_bf16_supported()):
        raise ValueError("bf16 requires a CUDA device with BF16 support")


def _autocast(device: str, precision: str):
    return (torch.autocast(device_type="cuda", dtype=torch.bfloat16)
            if precision == "bf16" else nullcontext())


def _progress(event: str, **values) -> None:
    stamp = datetime.now(timezone.utc).isoformat(timespec="seconds")
    print(json.dumps({"event": event, "event_time_utc": stamp, **values}, sort_keys=True), flush=True)


def _order_seed(purpose: str, seed: int, epoch: int, key: str = "") -> int:
    """Independent stream per (purpose, seed, epoch, key).

    The historical ``seed + epoch`` / ``seed ^ epoch`` mixing made seed 20260925
    replay seed 20260924's next epoch; hashing keeps every seed's order distinct.
    """
    digest = hashlib.sha256(f"{purpose}|{seed}|{epoch}|{key}".encode()).digest()
    return int.from_bytes(digest[:8], "big")


def _rng_state(device: str) -> dict:
    return {"python_rng": random.getstate(), "torch_rng": torch.get_rng_state(),
            "mps_rng": torch.mps.get_rng_state() if device == "mps" else None,
            "cuda_rng": torch.cuda.get_rng_state_all() if device == "cuda" else None}


def _restore_rng(state: dict, device: str) -> None:
    random.setstate(state["python_rng"])
    torch.set_rng_state(state["torch_rng"])
    if device == "mps" and state.get("mps_rng") is not None:
        torch.mps.set_rng_state(state["mps_rng"])
    if device == "cuda" and state.get("cuda_rng") is not None:
        if len(state["cuda_rng"]) != torch.cuda.device_count():
            raise ValueError("CUDA RNG device count changed since checkpoint")
        torch.cuda.set_rng_state_all(state["cuda_rng"])
    elif device == "cuda" or (device == "mps" and state.get("mps_rng") is None):
        _progress("resume_rng", device=device,
                  note="No saved RNG for this backend; cross-device resume is not bitwise identical")


def _optimizer_step(model, optimizer, scheduler, *, accumulated: int, effective_batch: int):
    # Every backward used loss / effective_batch. Correct the final short batch
    # before clipping so it represents the mean of the windows actually present.
    if accumulated != effective_batch:
        for parameter in model.parameters():
            if parameter.grad is not None:
                parameter.grad.mul_(effective_batch / accumulated)
    torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0, error_if_nonfinite=True)
    optimizer.step()
    scheduler.step()
    optimizer.zero_grad(set_to_none=True)


def _optimizer_to_device(optimizer, device: str) -> None:
    # AdamW uses CPU scalar steps unless capturable/fused is enabled. Moving
    # these to CUDA forces synchronization and violates the optimizer policy.
    for group in optimizer.param_groups:
        for parameter in group["params"]:
            for key, value in optimizer.state.get(parameter, {}).items():
                if torch.is_tensor(value):
                    target = ("cpu" if key == "step" and not
                              (group.get("capturable") or group.get("fused")) else device)
                    optimizer.state[parameter][key] = value.to(target)


def _package_versions() -> dict:
    versions = {}
    for name in ("torch", "transformers", "tokenizers", "safetensors", "numpy", "huggingface-hub"):
        try:
            versions[name] = metadata.version(name)
        except metadata.PackageNotFoundError:
            versions[name] = None
    return versions


CODE_NAMES = ("__init__.py", "model.py", "data.py", "splits.py", "windows.py", "train.py",
              "predict.py", "decode.py", "time_features.py", "source.py")


def _package_receipt(catalog: Catalog, split: dict, tokenizer) -> dict:
    backbone = cached_backbone_path()
    source = Path(__file__).resolve().parent
    return {"kind": "modernbert-train-v1", "backbone": BACKBONE_ID,
            "revision": BACKBONE_REVISION, "license": "Apache-2.0",
            "backbone_config_sha256": _digest(backbone / "config.json"),
            "backbone_weight_sha256": _digest(backbone / "model.safetensors"),
            "tokenizer_sha256": _digest(backbone / "tokenizer.json"),
            "corpus_manifest_sha256": catalog.manifest_sha256,
            "corpus_inventory_sha256": catalog.inventory_sha256,
            "benchmark_manifest_sha256": catalog.benchmark_manifest_sha256,
            "eligible_roles": {role: ids for role, ids in split["eligible_roles"].items()},
            "excluded": split["excluded"],
            # Local wheel tags (+cu128, +cpu) are runtime details. Public
            # versions, including prerelease markers, bind resume identity.
            "dependency_versions": {name: metadata.version(name).split("+", 1)[0]
                                    for name in ("torch", "transformers", "tokenizers",
                                                 "safetensors", "numpy", "huggingface-hub")},
            "source_sha256": {**{name: _digest(source / name) for name in CODE_NAMES},
                              "corpus.py": _digest(source.parent / "corpus.py")},
            "tokenizer_class": type(tokenizer).__name__}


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


def _count_labels(catalog, split, train_ids, window_count):
    positive = total = 0
    duration_logs = []
    for eid in split["eligible_roles"]["train"]:
        require_role(split, eid, "train")
        episode = catalog.episode(eid, role="train")
        words = episode.words
        positive += sum(word.ad for word in words)
        total += len(words)
        start_time = None
        for word in words:
            if word.ad_start:
                if start_time is not None:
                    raise ValueError(f"nested ad spans: {eid}")
                start_time = word.start
            if word.ad_end:
                if start_time is None or word.end <= start_time:
                    raise ValueError(f"invalid ad duration: {eid}")
                duration_logs.append(math.log(word.end - start_time))
                start_time = None
        if start_time is not None:
            raise ValueError(f"unterminated ad span: {eid}")
    if positive == 0 or total <= positive or not duration_logs:
        raise ValueError("training labels lack ad/content examples")
    duration_mean = sum(duration_logs) / len(duration_logs)
    duration_sd = max(0.5, math.sqrt(sum((x - duration_mean) ** 2
                                          for x in duration_logs) / len(duration_logs)))
    return {"ad_words": positive, "content_words": total - positive,
            "positive_weight": min(25.0, (total - positive) / positive),
            "training_windows": sum(window_count(eid) for eid in train_ids),
            "duration_prior": {"log_mean": duration_mean,
                               "log_sd": duration_sd, "count": len(duration_logs)}}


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


def _epoch_sequence(train_ids, cache, seed, epoch):
    """(episode, window) pairs: shuffled episodes, each with shuffled windows."""
    order = list(train_ids)
    random.Random(_order_seed("episode-order", seed, epoch)).shuffle(order)
    sequence = []
    for eid in order:
        windows = list(range(cache.count(eid)))
        random.Random(_order_seed("window-order", seed, epoch, eid)).shuffle(windows)
        sequence.extend((eid, window) for window in windows)
    return sequence


def train(*, root: Path, run: Path, seed: int = 20260924,
          epochs: int = 5, learning_rate: float = 1e-5, max_length: int = 2048,
          overlap: int = 512, effective_batch: int = 16, selection_limit: int | None = None,
          train_limit: int | None = None, resume: bool = False,
          checkpoint_every_windows: int = 2048, device: str = "auto",
          precision: str = "fp32", log_every_windows: int = 16,
          architecture: str = "timed", microbatch: int = 1, attention: str = "sdpa",
          timing_dropout: float = 0.1, cache_dir: Path | None = None) -> dict:
    if (epochs < 1 or effective_batch < 1 or max_length < 8 or overlap >= max_length - 2
            or checkpoint_every_windows < effective_batch
            or checkpoint_every_windows % effective_batch or log_every_windows < 1
            or microbatch < 1 or effective_batch % microbatch
            or architecture not in ARCHITECTURES
            or attention not in ("sdpa", "eager", "flash_attention_2")
            or not 0 <= timing_dropout < 1):
        raise ValueError("invalid training configuration")
    timed = architecture == "timed"
    requested_device = device
    device = _device(device)
    _validate_precision(device, precision)
    _progress("initializing", device=device, precision=precision, resume=resume)
    random.seed(seed)
    torch.manual_seed(seed)
    catalog = Catalog(root)
    run = Path(run)
    if not resume and (run / "config.json").exists():
        raise ValueError("run already exists; use --resume or a fresh run directory")
    run.mkdir(parents=True, exist_ok=True)
    # Resume reuses the immutable audit; it only depends on the verified corpus.
    split_path = run / "split-audit.json"
    split = json.loads(split_path.read_text()) if resume and split_path.exists() else audit(catalog)
    if split.get("corpus_manifest_sha256") != catalog.manifest_sha256:
        raise ValueError("split audit does not match the corpus manifest")
    if not split["eligible_roles"]["train"] or not split["eligible_roles"]["selection"]:
        raise ValueError("eligible development roles missing")
    _write_new_json(split_path, split)
    tokenizer = load_tokenizer()
    train_ids = split["eligible_roles"]["train"]
    if train_limit is not None:
        train_ids = train_ids[:train_limit]
    selection_ids = split["eligible_roles"]["selection"]
    if selection_limit is not None:
        selection_ids = selection_ids[:selection_limit]
    cache = WindowCache(Path(cache_dir) if cache_dir else run.parent / "window-cache", catalog,
                        tokenizer, tokenizer_sha256=_digest(cached_backbone_path() / "tokenizer.json"),
                        max_length=max_length, overlap=overlap)
    _progress("window_cache", directory=str(cache.root))
    for role, ids in (("train", train_ids), ("selection", selection_ids)):
        for eid in ids:
            require_role(split, eid, role)
            cache.ensure(eid, role)
    counts_path = run / "label-counts.json"
    label_counts = (json.loads(counts_path.read_text()) if resume and counts_path.exists()
                    else _count_labels(catalog, split, train_ids, cache.count))
    _write_new_json(counts_path, label_counts)
    config = {"seed": seed, "epochs": epochs, "learning_rate": learning_rate,
              "max_length": max_length, "overlap": overlap, "effective_batch": effective_batch,
              "selection_limit": selection_limit, "train_limit": train_limit,
              "precision": precision, "weight_decay": 0.01, "warmup_fraction": 0.05,
              "attention": attention, "architecture": architecture,
              "schema": ARCHITECTURES[architecture], "microbatch": microbatch,
              "time_features": ({"schema": time_features.SCHEMA, "digest": time_features.DIGEST,
                                 "count": time_features.COUNT} if timed else None),
              "timing_dropout": timing_dropout if timed else 0.0,
              "auxiliary_loss_weight": 0.25, "gradient_clip": 1.0,
              "positive_weight": label_counts["positive_weight"],
              "checkpoint_every_windows": checkpoint_every_windows}
    _write_new_json(run / "config.json", config)
    _write_new_json(run / "inputs.json", _package_receipt(catalog, split, tokenizer))
    # Host/backend details are per invocation, not part of portable run identity.
    _write_new_json(run / "runtime" / f"{uuid.uuid4().hex}.json", {
        "requested_device": requested_device, "device": device, "precision": precision,
        "resume": resume, "python": sys.version, "platform": platform.platform(),
        "torch": torch.__version__, "cuda_version": torch.version.cuda,
        "packages": _package_versions(),
        "cuda_device": torch.cuda.get_device_name() if device == "cuda" else None,
        "cuda_device_count": torch.cuda.device_count() if device == "cuda" else 0,
        "git_commit": source_commit(), "started_utc": datetime.now(timezone.utc).isoformat()})
    _progress("loading_model", device=device, architecture=architecture)
    model = ModernBertAdModel.from_pretrained(attention=attention, timing=timed).to(device)
    _write_new_json(run / "parameters.json", require_full_fine_tuning(model))
    optimizer = torch.optim.AdamW(model.parameters(), lr=learning_rate, weight_decay=0.01,
                                  fused=device == "cuda")
    estimated_steps = max(1, math.ceil(label_counts["training_windows"] /
                                      effective_batch) * epochs)
    warmup_steps = max(1, math.ceil(0.05 * estimated_steps))
    def learning_multiplier(step):
        if step < warmup_steps:
            return max(1e-6, (step + 1) / warmup_steps)
        return max(0.05, (estimated_steps - step) /
                   max(1, estimated_steps - warmup_steps))
    scheduler = torch.optim.lr_scheduler.LambdaLR(optimizer, learning_multiplier)
    checkpoint = run / "training-state.pt"
    history = []
    epoch_start = 0
    best_loss = math.inf
    best_epoch = 0
    best_rank = None
    best_model = None
    progress = None
    preserve_previous = False
    recovered = False
    last_checkpoint = time.monotonic()
    if resume:
        state, preserve_previous = _load_checkpoint(checkpoint)
        recovered = preserve_previous
        if state["config"] != config or state["inputs_sha256"] != _digest(run / "inputs.json"):
            raise ValueError("resume identity mismatch")
        model.load_state_dict(state["model"])
        optimizer.load_state_dict(state["optimizer"])
        scheduler.load_state_dict(state["scheduler"])
        _optimizer_to_device(optimizer, device)
        _restore_rng(state, device)
        history = state["history"]
        best_loss, best_epoch = state["best_loss"], state["best_epoch"]
        best_rank = tuple(state["best_rank"]) if state.get("best_rank") is not None else None
        epoch_start = state["next_epoch"]
        progress = state.get("progress")
        if progress is not None and progress["epoch"] != epoch_start:
            raise ValueError("invalid resume data position")
        best_model = state["best_model"]
        _restore_best_model(run, best_model, best_epoch)
    if not train_ids:
        raise ValueError("training role has no examples")
    def checkpoint_state(next_epoch, progress_value):
        nonlocal preserve_previous, last_checkpoint
        _atomic_torch(checkpoint, {"config": config,
            "inputs_sha256": _digest(run / "inputs.json"),
            "model": model.state_dict(), "optimizer": optimizer.state_dict(),
            "scheduler": scheduler.state_dict(),
            "history": history, "best_loss": best_loss, "best_epoch": best_epoch,
            "best_rank": best_rank, "best_model": best_model,
            "next_epoch": next_epoch, "progress": progress_value,
            **_rng_state(device)}, preserve_previous=preserve_previous)
        preserve_previous = False
        last_checkpoint = time.monotonic()
        _progress("checkpoint_saved", run=run.name, next_epoch=next_epoch, progress=progress_value)

    pos_weight = label_counts["positive_weight"]
    for epoch in range(epoch_start, epochs):
        started = time.monotonic()
        sequence = _epoch_sequence(train_ids, cache, seed, epoch)
        dropped = {eid for eid in train_ids if timed and time_features.dropout_episode(
            seed, epoch, eid, rate=timing_dropout)}
        optimizer.zero_grad(set_to_none=True)
        model.train()
        current = progress if progress is not None else {"epoch": epoch, "position": 0,
            "sum_loss": 0.0, "elapsed_seconds": 0.0}
        sum_loss, position = current["sum_loss"], current["position"]
        if position % effective_batch:
            raise ValueError("resume position is not at an optimizer boundary")
        pending = torch.zeros((), device=device)
        _progress("epoch_started", run=run.name, epoch=epoch + 1, windows=position,
                  total_windows=len(sequence), timing_dropped_episodes=len(dropped))
        while position < len(sequence):
            group_start = position - position % effective_batch
            group_end = min(len(sequence), group_start + effective_batch)
            chunk = sequence[position:min(group_end, position + microbatch)]
            inputs, labels, supervised = _batch(chunk, cache, device=device, timing=timed,
                                                absent_for=dropped.__contains__)
            with _autocast(device, precision):
                losses = window_losses(model(**inputs), labels, supervised, pos_weight=pos_weight)
            (losses.sum() / effective_batch).backward()
            pending = pending + losses.detach().sum()
            previous, position = position, position + len(chunk)
            if position < group_end:
                continue
            # One device sync per optimizer step, not per window.
            value = float(pending)
            pending = torch.zeros((), device=device)
            if not math.isfinite(value):
                raise FloatingPointError(f"non-finite loss, epoch={epoch + 1}, window={position}")
            sum_loss += value
            _optimizer_step(model, optimizer, scheduler,
                            accumulated=group_end - group_start, effective_batch=effective_batch)
            elapsed = current["elapsed_seconds"] + time.monotonic() - started
            if position // log_every_windows > group_start // log_every_windows:
                _progress("training", run=run.name, epoch=epoch + 1, windows=position,
                          total_windows=len(sequence), loss=sum_loss / position,
                          learning_rate=optimizer.param_groups[0]["lr"],
                          windows_per_second=(position - current["position"]) /
                                             max(1e-9, time.monotonic() - started),
                          gpu_memory_bytes=torch.cuda.memory_allocated() if device == "cuda" else None,
                          checkpoint_age_seconds=round(time.monotonic() - last_checkpoint),
                          elapsed_seconds=elapsed)
            if position % checkpoint_every_windows == 0 and position < len(sequence):
                checkpoint_state(epoch, {"epoch": epoch, "position": position,
                    "sum_loss": sum_loss, "elapsed_seconds": elapsed})
        training_seconds = current["elapsed_seconds"] + time.monotonic() - started
        validation_started = time.monotonic()
        score, metrics = _selection_evaluation(model, catalog, split, cache, device=device,
            pos_weight=pos_weight, limit=selection_limit, precision=precision,
            microbatch=microbatch, log_every_windows=log_every_windows)
        validation_seconds = time.monotonic() - validation_started
        rank = _selection_rank(metrics, score)
        row = {"epoch": epoch + 1, "training_loss": sum_loss / len(sequence),
               "selection_loss": score, "selection_metrics": metrics,
               "selection_safety_met": bool(rank[0]),
               "windows": len(sequence), "training_seconds": training_seconds,
               "validation_seconds": validation_seconds,
               "elapsed_seconds": training_seconds + validation_seconds}
        history.append(row)
        print(json.dumps(row, sort_keys=True), flush=True)
        if best_rank is None or rank > best_rank:
            best_rank, best_loss, best_epoch = rank, score, epoch + 1
            weights = {key: value.detach().cpu().contiguous()
                       for key, value in model.state_dict().items()}
            best_model = _save_best_model(run, weights, best_epoch, model.schema)
        checkpoint_state(epoch + 1, None)
        progress = None
        epoch_receipt = run / f"epoch-{epoch + 1}.json"
        if recovered and epoch_receipt.exists():
            # A previous-generation replay can revisit an already recorded epoch.
            # Preserve that immutable receipt; the checkpoint/history is authoritative.
            epoch_receipt = run / f"epoch-{epoch + 1}-recovered-{uuid.uuid4().hex}.json"
        _write_new_json(epoch_receipt, row)
        if epoch + 1 - best_epoch >= 2:
            break
    _restore_best_model(run, best_model, best_epoch)
    final = {"run": str(run), "best_epoch": best_epoch, "selection_loss": best_loss,
             "selection_safety_met": bool(best_rank[0]) if best_rank is not None else False,
             "architecture": architecture, "schema": ARCHITECTURES[architecture],
             "history": history, "checkpoint_sha256": _digest(run / "best-model.safetensors")}
    _write_new_json(run / "training-result.json", final)
    return final


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1] / "data")
    parser.add_argument("--run", type=Path, required=True)
    parser.add_argument("--seed", type=int, default=20260924)
    parser.add_argument("--epochs", type=int, default=5)
    parser.add_argument("--lr", type=float, default=1e-5)
    parser.add_argument("--max-length", type=int, default=2048)
    parser.add_argument("--overlap", type=int, default=512)
    parser.add_argument("--batch", type=int, default=16)
    parser.add_argument("--selection-limit", type=int)
    parser.add_argument("--train-limit", type=int)
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--device", choices=("auto", "cuda", "mps", "cpu"), default="auto")
    parser.add_argument("--precision", choices=("fp32", "bf16"), default="fp32")
    parser.add_argument("--log-every-windows", type=int, default=16)
    parser.add_argument("--checkpoint-every-windows", type=int, default=2048)
    parser.add_argument("--architecture", choices=tuple(ARCHITECTURES), default="timed")
    parser.add_argument("--microbatch", type=int, default=1)
    parser.add_argument("--attention", choices=("sdpa", "eager", "flash_attention_2"), default="sdpa")
    parser.add_argument("--timing-dropout", type=float, default=0.1)
    parser.add_argument("--cache-dir", type=Path)
    args = parser.parse_args()
    result = train(root=args.root, run=args.run, seed=args.seed,
        epochs=args.epochs, learning_rate=args.lr, max_length=args.max_length,
        overlap=args.overlap, effective_batch=args.batch,
        selection_limit=args.selection_limit, train_limit=args.train_limit,
        resume=args.resume, checkpoint_every_windows=args.checkpoint_every_windows,
        device=args.device, precision=args.precision, log_every_windows=args.log_every_windows,
        architecture=args.architecture, microbatch=args.microbatch, attention=args.attention,
        timing_dropout=args.timing_dropout, cache_dir=args.cache_dir)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
