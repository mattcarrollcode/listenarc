"""Fine-tune the pinned ModernBERT backbone on manifest-approved episodes only."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import random
import subprocess
import sys
import time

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


def _atomic_torch(path: Path, value: dict) -> None:
    temp = path.with_suffix(path.suffix + ".tmp")
    torch.save(value, temp)
    os.replace(temp, path)


def _digest(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def _device() -> str:
    if torch.backends.mps.is_available():
        return "mps"
    return "cpu"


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
            "python": sys.version, "platform": platform.platform(),
            "torch": torch.__version__,
            "git_commit": subprocess.run(["git", "rev-parse", "HEAD"], text=True,
                capture_output=True, check=True).stdout.strip(),
            "source_sha256": {name: _digest(source / name) for name in code_names},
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
                       overlap, limit=None):
    """Fixed hysteresis operating point for checkpoint ranking, never human32."""
    ids = split["eligible_roles"]["selection"]
    if limit is not None:
        ids = ids[:limit]
    ad_seconds = hit = false = content = complete = count = 0.0
    for eid in ids:
        require_role(split, eid, "selection")
        episode = catalog.episode(eid, role="selection")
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
                    pos_weight, limit=None):
    model.eval()
    total = count = 0
    ids = split["eligible_roles"]["selection"]
    if limit is not None:
        ids = ids[:limit]
    with torch.inference_mode():
        for eid in ids:
            require_role(split, eid, "selection")
            episode = catalog.episode(eid, role="selection")
            for window in make_windows(episode, tokenizer, max_length=max_length, overlap=overlap):
                loss = _run_window(model, window, device, pos_weight)
                total += float(loss.item())
                count += 1
    if not count:
        raise ValueError("selection role has no windows")
    return total / count


def train(*, root: Path, run: Path, seed: int = 20260924,
          epochs: int = 5, learning_rate: float = 1e-5, max_length: int = 2048,
          overlap: int = 512, effective_batch: int = 16, selection_limit: int | None = None,
          train_limit: int | None = None, resume: bool = False,
          checkpoint_every_windows: int = 512) -> dict:
    if (epochs < 1 or effective_batch < 1 or max_length < 8 or overlap >= max_length - 2
            or checkpoint_every_windows < effective_batch
            or checkpoint_every_windows % effective_batch):
        raise ValueError("invalid training configuration")
    random.seed(seed)
    torch.manual_seed(seed)
    catalog = Catalog(root)
    split = audit(catalog)
    if not split["eligible_roles"]["train"] or not split["eligible_roles"]["selection"]:
        raise ValueError("eligible development roles missing")
    run = Path(run)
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
              "device": _device(), "weight_decay": 0.01, "warmup_fraction": 0.05,
              "attention": "sdpa",
              "auxiliary_loss_weight": 0.25, "gradient_clip": 1.0,
              "positive_weight": label_counts["positive_weight"],
              "checkpoint_every_windows": checkpoint_every_windows}
    _write_new_json(run / "config.json", config)
    _write_new_json(run / "inputs.json", _package_receipt(catalog, split, tokenizer))
    device = config["device"]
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
    progress = None
    if resume:
        if not checkpoint.exists():
            raise FileNotFoundError(checkpoint)
        state = torch.load(checkpoint, map_location="cpu", weights_only=False)
        if state["config"] != config or state["inputs_sha256"] != _digest(run / "inputs.json"):
            raise ValueError("resume identity mismatch")
        model.load_state_dict(state["model"])
        optimizer.load_state_dict(state["optimizer"])
        scheduler.load_state_dict(state["scheduler"])
        for group in optimizer.state.values():
            for key, value in group.items():
                if torch.is_tensor(value):
                    group[key] = value.to(device)
        random.setstate(state["python_rng"])
        torch.set_rng_state(state["torch_rng"])
        if device == "mps" and state.get("mps_rng") is not None:
            torch.mps.set_rng_state(state["mps_rng"])
        history = state["history"]
        best_loss, best_epoch = state["best_loss"], state["best_epoch"]
        best_rank = tuple(state["best_rank"]) if state.get("best_rank") is not None else None
        epoch_start = state["next_epoch"]
        progress = state.get("progress")
        if progress is not None and progress["epoch"] != epoch_start:
            raise ValueError("invalid resume data position")
    if not train_ids:
        raise ValueError("training role has no examples")
    def checkpoint_state(next_epoch, progress_value):
        _atomic_torch(checkpoint, {"config": config,
            "inputs_sha256": _digest(run / "inputs.json"),
            "model": model.state_dict(), "optimizer": optimizer.state_dict(),
            "scheduler": scheduler.state_dict(),
            "history": history, "best_loss": best_loss, "best_epoch": best_epoch,
            "best_rank": best_rank,
            "next_epoch": next_epoch, "progress": progress_value,
            "python_rng": random.getstate(), "torch_rng": torch.get_rng_state(),
            "mps_rng": torch.mps.get_rng_state() if device == "mps" else None})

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
                loss = _run_window(model, window, device, label_counts["positive_weight"])
                if not torch.isfinite(loss):
                    raise FloatingPointError(f"non-finite loss, episode={eid}")
                (loss / effective_batch).backward()
                sum_loss += float(loss.detach().item())
                steps += 1
                if steps % effective_batch == 0:
                    torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
                    optimizer.step()
                    scheduler.step()
                    optimizer.zero_grad(set_to_none=True)
                    if steps % config["checkpoint_every_windows"] == 0:
                        next_episode = episode_index if window_index + 1 < len(windows) else episode_index + 1
                        next_window = window_index + 1 if next_episode == episode_index else 0
                        checkpoint_state(epoch, {"epoch": epoch,
                            "episode_index": next_episode, "window_index": next_window,
                            "steps": steps, "sum_loss": sum_loss,
                            "elapsed_seconds": current["elapsed_seconds"] +
                                               time.monotonic() - started})
        if steps % effective_batch:
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
            optimizer.step()
            scheduler.step()
            optimizer.zero_grad(set_to_none=True)
        score = _selection_loss(model, catalog, split, tokenizer, device=device,
            max_length=max_length, overlap=overlap,
            pos_weight=label_counts["positive_weight"], limit=selection_limit)
        metrics = _selection_metrics(model, catalog, split, tokenizer, device=device,
            max_length=max_length, overlap=overlap, limit=selection_limit)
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
            temp = run / "best-model.safetensors.tmp"
            save_file(weights, str(temp))
            os.replace(temp, run / "best-model.safetensors")
        checkpoint_state(epoch + 1, None)
        progress = None
        _write_new_json(run / f"epoch-{epoch + 1}.json", row)
        if epoch + 1 - best_epoch >= 2:
            break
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
    parser.add_argument("--checkpoint-every-windows", type=int, default=512)
    args = parser.parse_args()
    result = train(root=args.root, run=args.run, seed=args.seed,
        epochs=args.epochs, learning_rate=args.lr, max_length=args.max_length,
        overlap=args.overlap, effective_batch=args.batch,
        selection_limit=args.selection_limit, train_limit=args.train_limit,
        resume=args.resume, checkpoint_every_windows=args.checkpoint_every_windows)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
