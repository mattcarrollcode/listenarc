"""Fine-tune the pinned ModernBERT backbone on manifest-approved episodes only."""

from __future__ import annotations

import argparse
from contextlib import nullcontext
import hashlib
from importlib import metadata
import json
import math
import os
from pathlib import Path
import platform
import random
import shutil
import subprocess
import sys
import time
import uuid

import torch
from safetensors.torch import save_file

from . import BACKBONE_ID, BACKBONE_REVISION
from .data import Catalog
from .model import ModernBertAdModel, cached_backbone_path, load_tokenizer, masked_loss
from .decode import DecodeConfig, Word as EvidenceWord, hysteresis
from .predict import predict_episode
from .splits import audit, require_role
from .windows import make_windows


def _write_new_json(path: Path, value: dict | list) -> None:
    content = json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + "\n"
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        if path.read_text() != content:
            raise ValueError(f"existing immutable run receipt differs: {path}")
    else:
        path.write_text(content)


def _atomic_torch(path: Path, value: dict, *, preserve_previous: bool = False) -> None:
    temp = path.with_suffix(path.suffix + ".tmp")
    with temp.open("wb") as handle:
        torch.save(value, handle)
        handle.flush()
        os.fsync(handle.fileno())
    if path.exists() and not preserve_previous:
        previous = path.with_suffix(".previous.pt")
        backup_temp = previous.with_suffix(".pt.tmp")
        shutil.copyfile(path, backup_temp)
        with backup_temp.open("rb") as handle:
            os.fsync(handle.fileno())
        os.replace(backup_temp, previous)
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


def _save_best_model(run: Path, weights: dict, epoch: int) -> dict:
    # Content addressing also permits a replayed epoch to produce different
    # weights without overwriting a file referenced by an older checkpoint.
    temp = run / f"best-model-{uuid.uuid4().hex}.tmp"
    save_file(weights, str(temp))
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
    print(json.dumps({"event": event, **values}, sort_keys=True), flush=True)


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


def _package_receipt(catalog: Catalog, split: dict, tokenizer) -> dict:
    backbone = cached_backbone_path()
    source = Path(__file__).resolve().parent
    code_names = ("__init__.py", "model.py", "data.py", "splits.py",
                  "windows.py", "train.py", "predict.py", "decode.py")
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
            "source_sha256": {**{name: _digest(source / name) for name in code_names},
                              "corpus.py": _digest(source.parent / "corpus.py")},
            "tokenizer_class": type(tokenizer).__name__}


def _labels(window, device: str):
    label = torch.tensor([list(zip(window.ad_labels, window.ad_start_labels,
                                    window.ad_end_labels))], dtype=torch.float32, device=device)
    mask = torch.tensor([window.supervised_center], dtype=torch.bool, device=device)
    return label, mask


def _run_window(model, window, device, pos_weight):
    inputs = torch.tensor([window.input_ids], dtype=torch.long, device=device)
    attention = torch.tensor([window.attention_mask], dtype=torch.long, device=device)
    target, supervised = _labels(window, device)
    return masked_loss(model(inputs, attention), target, supervised, pos_weight=pos_weight)


def _count_labels(catalog, split, tokenizer, *, max_length, overlap, window_ids):
    positive = total = window_count = 0
    duration_logs = []
    capacity = max_length - tokenizer.num_special_tokens_to_add(pair=False)
    if capacity <= overlap:
        raise ValueError("invalid training token overlap")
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
        if eid in window_ids:
            length = len(tokenizer(episode.text, add_special_tokens=False,
                                   return_attention_mask=False)["input_ids"])
            if length < 1:
                raise ValueError(f"empty tokenized training episode: {eid}")
            window_count += 1 if length <= capacity else 1 + math.ceil(
                (length - capacity) / (capacity - overlap))
    if positive == 0 or total <= positive or not duration_logs:
        raise ValueError("training labels lack ad/content examples")
    duration_mean = sum(duration_logs) / len(duration_logs)
    duration_sd = max(0.5, math.sqrt(sum((x - duration_mean) ** 2
                                          for x in duration_logs) / len(duration_logs)))
    return {"ad_words": positive, "content_words": total - positive,
            "positive_weight": min(25.0, (total - positive) / positive),
            "training_windows": window_count,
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


def _selection_metrics(model, catalog, split, tokenizer, *, device, max_length,
                       overlap, limit=None, precision="fp32"):
    """Fixed hysteresis operating point for checkpoint ranking, never human32."""
    ids = split["eligible_roles"]["selection"]
    if limit is not None:
        ids = ids[:limit]
    ad_seconds = hit = false = content = complete = count = 0.0
    for eid in ids:
        require_role(split, eid, "selection")
        episode = catalog.episode(eid, role="selection")
        _progress("selection_metrics_episode", episode=eid)
        with _autocast(device, precision):
            dense = predict_episode(model, episode, tokenizer, device=device,
                                    max_length=max_length, overlap=overlap)
        evidence = [EvidenceWord(row["id"], row["start"], row["end"],
                                 row["adness_logit"], row["start_logit"],
                                 row["end_logit"]) for row in dense["words"]]
        predicted = _union([(span.start, span.end)
                            for span in hysteresis(evidence, DecodeConfig())])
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
    if not ad_seconds or content <= 0 or not count:
        raise ValueError("selection role lacks measurable ads/content")
    return {"ad_time_recall": hit / ad_seconds,
            "content_loss_fraction": false / content,
            "complete_ad_rate": complete / count,
            "ad_seconds": ad_seconds, "content_seconds": content}


def _selection_rank(metrics, loss):
    safe = metrics["content_loss_fraction"] <= 0.0005
    return (safe, metrics["ad_time_recall"], metrics["complete_ad_rate"],
            -metrics["content_loss_fraction"], -loss)


def _selection_loss(model, catalog, split, tokenizer, *, device, max_length, overlap,
                    pos_weight, limit=None, precision="fp32", log_every_windows=16):
    model.eval()
    total = count = 0
    ids = split["eligible_roles"]["selection"]
    if limit is not None:
        ids = ids[:limit]
    with torch.inference_mode():
        for eid in ids:
            _progress("selection_loss_episode", episode=eid)
            require_role(split, eid, "selection")
            episode = catalog.episode(eid, role="selection")
            for window in make_windows(episode, tokenizer, max_length=max_length, overlap=overlap):
                with _autocast(device, precision):
                    loss = _run_window(model, window, device, pos_weight)
                if not torch.isfinite(loss):
                    raise FloatingPointError(f"non-finite selection loss, episode={eid}")
                total += float(loss.item())
                count += 1
                if count % log_every_windows == 0:
                    _progress("selection_loss", windows=count, loss=total / count)
    if not count:
        raise ValueError("selection role has no windows")
    return total / count


def train(*, root: Path, run: Path, seed: int = 20260924,
          epochs: int = 5, learning_rate: float = 1e-5, max_length: int = 2048,
          overlap: int = 512, effective_batch: int = 16, selection_limit: int | None = None,
          train_limit: int | None = None, resume: bool = False,
          checkpoint_every_windows: int = 512, device: str = "auto",
          precision: str = "fp32", log_every_windows: int = 16) -> dict:
    if (epochs < 1 or effective_batch < 1 or max_length < 8 or overlap >= max_length - 2
            or checkpoint_every_windows < effective_batch
            or checkpoint_every_windows % effective_batch or log_every_windows < 1):
        raise ValueError("invalid training configuration")
    requested_device = device
    device = _device(device)
    _validate_precision(device, precision)
    _progress("initializing", device=device, precision=precision, resume=resume)
    random.seed(seed)
    torch.manual_seed(seed)
    catalog = Catalog(root)
    split = audit(catalog)
    if not split["eligible_roles"]["train"] or not split["eligible_roles"]["selection"]:
        raise ValueError("eligible development roles missing")
    run = Path(run)
    if not resume and (run / "config.json").exists():
        raise ValueError("run already exists; use --resume or a fresh run directory")
    run.mkdir(parents=True, exist_ok=True)
    _write_new_json(run / "split-audit.json", split)
    tokenizer = load_tokenizer()
    train_ids = split["eligible_roles"]["train"]
    if train_limit is not None:
        train_ids = train_ids[:train_limit]
    label_counts = _count_labels(catalog, split, tokenizer,
        max_length=max_length, overlap=overlap, window_ids=set(train_ids))
    _write_new_json(run / "label-counts.json", label_counts)
    config = {"seed": seed, "epochs": epochs, "learning_rate": learning_rate,
              "max_length": max_length, "overlap": overlap, "effective_batch": effective_batch,
              "selection_limit": selection_limit, "train_limit": train_limit,
              "precision": precision, "weight_decay": 0.01, "warmup_fraction": 0.05,
              "attention": "sdpa",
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
        "git_commit": subprocess.run(["git", "rev-parse", "HEAD"], text=True,
            capture_output=True, check=True).stdout.strip()})
    _progress("loading_model", device=device)
    model = ModernBertAdModel.from_pretrained(attention="sdpa").to(device)
    optimizer = torch.optim.AdamW(model.parameters(), lr=learning_rate, weight_decay=0.01)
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
        nonlocal preserve_previous
        _atomic_torch(checkpoint, {"config": config,
            "inputs_sha256": _digest(run / "inputs.json"),
            "model": model.state_dict(), "optimizer": optimizer.state_dict(),
            "scheduler": scheduler.state_dict(),
            "history": history, "best_loss": best_loss, "best_epoch": best_epoch,
            "best_rank": best_rank, "best_model": best_model,
            "next_epoch": next_epoch, "progress": progress_value,
            **_rng_state(device)}, preserve_previous=preserve_previous)
        preserve_previous = False
        _progress("checkpoint_saved", next_epoch=next_epoch, progress=progress_value)

    for epoch in range(epoch_start, epochs):
        started = time.monotonic()
        order = list(train_ids)
        random.Random(seed + epoch).shuffle(order)
        optimizer.zero_grad(set_to_none=True)
        model.train()
        current = progress if progress is not None else {"epoch": epoch,
            "episode_index": 0, "window_index": 0, "steps": 0,
            "sum_loss": 0.0, "elapsed_seconds": 0.0}
        sum_loss, steps = current["sum_loss"], current["steps"]
        _progress("epoch_started", epoch=epoch + 1, windows=steps,
                  total_windows=label_counts["training_windows"])
        for episode_index in range(current["episode_index"], len(order)):
            eid = order[episode_index]
            require_role(split, eid, "train")
            episode = catalog.episode(eid, role="train")
            windows = make_windows(episode, tokenizer, max_length=max_length, overlap=overlap)
            episode_seed = int.from_bytes(hashlib.sha256(eid.encode()).digest()[:8], "big")
            random.Random(seed ^ epoch ^ episode_seed).shuffle(windows)
            first_window = current["window_index"] if episode_index == current["episode_index"] else 0
            for window_index in range(first_window, len(windows)):
                window = windows[window_index]
                with _autocast(device, precision):
                    loss = _run_window(model, window, device, label_counts["positive_weight"])
                if not torch.isfinite(loss):
                    raise FloatingPointError(f"non-finite loss, episode={eid}")
                (loss / effective_batch).backward()
                sum_loss += float(loss.detach().item())
                steps += 1
                if steps % log_every_windows == 0:
                    _progress("training", epoch=epoch + 1, episode=eid, windows=steps,
                              total_windows=label_counts["training_windows"],
                              loss=sum_loss / steps, learning_rate=optimizer.param_groups[0]["lr"],
                              elapsed_seconds=current["elapsed_seconds"] + time.monotonic() - started)
                if steps % effective_batch == 0:
                    _optimizer_step(model, optimizer, scheduler,
                                    accumulated=effective_batch, effective_batch=effective_batch)
                    if steps % config["checkpoint_every_windows"] == 0:
                        next_episode = episode_index if window_index + 1 < len(windows) else episode_index + 1
                        next_window = window_index + 1 if next_episode == episode_index else 0
                        checkpoint_state(epoch, {"epoch": epoch,
                            "episode_index": next_episode, "window_index": next_window,
                            "steps": steps, "sum_loss": sum_loss,
                            "elapsed_seconds": current["elapsed_seconds"] +
                                               time.monotonic() - started})
        if steps % effective_batch:
            _optimizer_step(model, optimizer, scheduler,
                            accumulated=steps % effective_batch, effective_batch=effective_batch)
        score = _selection_loss(model, catalog, split, tokenizer, device=device,
            max_length=max_length, overlap=overlap,
            pos_weight=label_counts["positive_weight"], limit=selection_limit,
            precision=precision, log_every_windows=log_every_windows)
        metrics = _selection_metrics(model, catalog, split, tokenizer, device=device,
            max_length=max_length, overlap=overlap, limit=selection_limit, precision=precision)
        rank = _selection_rank(metrics, score)
        duration = current["elapsed_seconds"] + time.monotonic() - started
        row = {"epoch": epoch + 1, "training_loss": sum_loss / steps,
               "selection_loss": score, "selection_metrics": metrics,
               "selection_safety_met": bool(rank[0]),
               "windows": steps, "elapsed_seconds": duration}
        history.append(row)
        print(json.dumps(row, sort_keys=True), flush=True)
        if best_rank is None or rank > best_rank:
            best_rank, best_loss, best_epoch = rank, score, epoch + 1
            weights = {key: value.detach().cpu().contiguous()
                       for key, value in model.state_dict().items()}
            best_model = _save_best_model(run, weights, best_epoch)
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
    parser.add_argument("--checkpoint-every-windows", type=int, default=512)
    args = parser.parse_args()
    result = train(root=args.root, run=args.run, seed=args.seed,
        epochs=args.epochs, learning_rate=args.lr, max_length=args.max_length,
        overlap=args.overlap, effective_batch=args.batch,
        selection_limit=args.selection_limit, train_limit=args.train_limit,
        resume=args.resume, checkpoint_every_windows=args.checkpoint_every_windows,
        device=args.device, precision=args.precision, log_every_windows=args.log_every_windows)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
