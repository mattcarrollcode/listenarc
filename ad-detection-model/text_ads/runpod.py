"""Runpod transfer, preflight, GPU benchmark and campaign export. Never opens human labels."""
from __future__ import annotations

import argparse
import hashlib
import importlib.metadata
import json
import math
import os
from pathlib import Path, PurePosixPath
import platform
import shutil
import subprocess
import tarfile
import tempfile
import time

PACKAGE = Path(__file__).resolve().parents[1]
BACKUPS = PACKAGE / "corpus-backups"
PARTS = [f"text-corpus-v1.tar.gz.part-a{x}" for x in "abcde"]
COMBINED_SHA256 = "779c7daccf9916d5a7c9838d895432c4aea1971ed3665bd5f4d22a81c7ef7338"


def digest(path):
    with Path(path).open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def write_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")
    os.replace(temp, path)


def extract_training_archive(archive, destination, *, benchmark=False):
    """Extract regular allowlisted members, rejecting traversal and links."""
    with tarfile.open(archive, "r:gz") as source:
        for member in source:
            path = PurePosixPath(member.name)
            expected = "human32" if benchmark else "text-corpus-v1"
            if path.is_absolute() or ".." in path.parts or not path.parts or path.parts[0] != expected:
                raise ValueError(f"unsafe archive member: {member.name}")
            if member.isdir():
                continue
            if not member.isfile():
                raise ValueError(f"non-regular archive member: {member.name}")
            if benchmark and not (path.as_posix() in {
                    "human32/manifest.json", "human32/SHA256SUMS.json"}
                    or len(path.parts) == 3 and path.parts[1] == "transcripts"):
                continue
            target = Path(destination).joinpath(*path.parts)
            target.parent.mkdir(parents=True, exist_ok=True)
            with source.extractfile(member) as reader, target.open("xb") as writer:
                shutil.copyfileobj(reader, writer)


def restore(root=PACKAGE / "data"):
    from .data import Catalog
    root = Path(root)
    if root.exists():
        # Never overlay or delete a previous extraction, including a partial one.
        Catalog(root)
        print("Existing data validated; no files replaced.", flush=True)
        return
    expected = {}
    for line in (BACKUPS / "SHA256SUMS").read_text().splitlines():
        checksum, name = line.split(maxsplit=1)
        expected[name.lstrip("*")] = checksum
    for name in [*PARTS, "human32-text.tar.gz"]:
        if digest(BACKUPS / name) != expected[name]:
            raise ValueError(f"backup checksum mismatch: {name}")
    root.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="runpod-restore-", dir=root.parent) as temporary:
        temporary = Path(temporary)
        combined = temporary / "corpus.tar.gz"
        with combined.open("xb") as out:
            for name in PARTS:
                with (BACKUPS / name).open("rb") as part:
                    shutil.copyfileobj(part, out)
        if digest(combined) != COMBINED_SHA256:
            raise ValueError("combined corpus checksum mismatch")
        staged = temporary / "data"
        staged.mkdir()
        extract_training_archive(combined, staged)
        extract_training_archive(BACKUPS / "human32-text.tar.gz", staged, benchmark=True)
        Catalog(staged)
        staged.rename(root)
    print("Restored verified corpus and benchmark inputs only; manual labels remain unextracted.")


def download():
    from huggingface_hub import snapshot_download
    from . import BACKBONE_ID, BACKBONE_REVISION
    path = snapshot_download(repo_id=BACKBONE_ID, revision=BACKBONE_REVISION,
        allow_patterns=["config.json", "model.safetensors", "tokenizer.json",
                        "tokenizer_config.json", "special_tokens_map.json", "LICENSE"])
    print(f"Pinned backbone cached: {path}")


# Phase 3 GPU choice and fallbacks (docs/plans/archive/AD-DETECTION-MODERNBERT-POD-3-TRAIN.md).
ALLOWED_GPUS = ("A40", "RTX 6000 Ada", "L40", "A100")
CAMPAIGN = PACKAGE / "runs/timing-v1"


def gpu_allowed(name: str, allowed=ALLOWED_GPUS) -> bool:
    return "MIG" not in name and any(token in name for token in allowed)


def preflight(allowed=ALLOWED_GPUS):
    import torch
    from .data import Catalog
    from .splits import audit
    from .model import cached_backbone_path, load_tokenizer
    from .source import source_commit
    if platform.system() != "Linux" or not torch.cuda.is_available():
        raise RuntimeError("A Linux CUDA Pod is required; refusing CPU/MPS fallback")
    name = torch.cuda.get_device_name(0)
    if (not gpu_allowed(name, allowed) or torch.cuda.device_count() != 1
            or torch.cuda.get_device_properties(0).total_memory < 19_000_000_000):
        raise RuntimeError(f"Expected exactly one of {allowed} (not MIG), found "
                           f"{torch.cuda.device_count()}: {name}")
    if not torch.cuda.is_bf16_supported():
        raise RuntimeError("BF16 unavailable")
    if platform.python_version_tuple()[:2] not in (("3", "11"), ("3", "12")):
        raise RuntimeError("Python 3.11 or 3.12 is required")
    if torch.version.cuda != "12.8":
        raise RuntimeError(f"Expected CUDA 12.8 PyTorch build; got {torch.version.cuda}")
    versions = {name: importlib.metadata.version(name) for name in
                ("torch", "transformers", "tokenizers", "safetensors", "numpy", "huggingface-hub")}
    for line in (PACKAGE / "requirements-runpod.txt").read_text().splitlines():
        if "==" in line and not line.startswith("#"):
            package, expected = line.split("==")
            if versions[package].split("+")[0] != expected:
                raise RuntimeError(f"Unexpected {package} version: {versions[package]}")
    free = shutil.disk_usage(PACKAGE).free
    if free < 40 * 1024**3:
        raise RuntimeError("Require at least 40 GiB free on the training filesystem")
    if not Path("/workspace").is_mount() or not PACKAGE.is_relative_to(Path("/workspace")):
        raise RuntimeError("Source must be under mounted /workspace (the Pod's volume disk)")
    backbone = cached_backbone_path()
    load_tokenizer()
    split = audit(Catalog(PACKAGE / "data"))
    counts = {role: len(ids) for role, ids in split["eligible_roles"].items()}
    if counts != {"train": 793, "selection": 99, "calibration": 100}:
        raise RuntimeError(f"Eligibility changed: {counts}")
    report = {"gpu": name, "vram_bytes": torch.cuda.get_device_properties(0).total_memory,
        "free_bytes": free, "python": platform.python_version(), "packages": versions,
        "cuda_runtime": torch.version.cuda, "eligible_roles": counts,
        "backbone_sha256": digest(backbone / "model.safetensors"),
        "git_commit": source_commit(),
        "nvidia_smi": subprocess.check_output(["nvidia-smi"], text=True),
        "timestamp_unix": time.time()}
    write_json(PACKAGE / "runs/runpod-preflight.json", report)
    freeze = subprocess.check_output([os.sys.executable, "-m", "pip", "freeze"], text=True)
    (PACKAGE / "runs/runpod-environment.txt").write_text(freeze)
    print(json.dumps(report, indent=2), flush=True)


def _time_training(model, cache, items, *, microbatch, pos_weight, timed):
    """Seconds per window over ``items[16:]`` after a 16-window warmup."""
    import torch
    from .model import window_losses
    from .train import _optimizer_step
    from .window_cache import _batch
    optimizer = torch.optim.AdamW(model.parameters(), lr=1e-5, weight_decay=0.01, fused=True)
    scheduler = torch.optim.lr_scheduler.LambdaLR(optimizer, lambda step: 1.0)
    model.train()
    torch.cuda.reset_peak_memory_stats()
    started = None
    for position in range(0, len(items), microbatch):
        if position == 16:
            torch.cuda.synchronize()
            started = time.monotonic()
        inputs, labels, supervised = _batch(items[position:position + microbatch], cache,
                                            device="cuda", timing=timed, absent_for=lambda eid: False)
        with torch.autocast("cuda", dtype=torch.bfloat16):
            losses = window_losses(model(**inputs), labels, supervised, pos_weight=pos_weight)
        (losses.sum() / 16).backward()
        if (position + microbatch) % 16 == 0:
            if not math.isfinite(float(losses.detach().sum())):
                raise ValueError("Non-finite pilot loss")
            _optimizer_step(model, optimizer, scheduler, accumulated=16, effective_batch=16)
    torch.cuda.synchronize()
    return (time.monotonic() - started) / (len(items) - 16), torch.cuda.max_memory_allocated(), optimizer


def benchmark(price=None, microbatches=(1, 2, 4, 8, 16), attentions=("sdpa", "flash_attention_2")):
    """Throughput sweep for the timed model; picks the fastest setting that fits."""
    import gc
    import torch
    from .data import Catalog
    from .model import ModernBertAdModel, cached_backbone_path, load_tokenizer
    from .splits import audit
    from .runtime import _digest as file_digest
    from .selection import _selection_evaluation
    from .train import _atomic_torch
    from .window_cache import WindowCache
    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported():
        raise RuntimeError("CUDA BF16 required")
    catalog = Catalog(PACKAGE / "data")
    split = audit(catalog)
    tokenizer = load_tokenizer()
    # Builds the shared window cache the campaign reuses.
    cache = WindowCache(CAMPAIGN / "window-cache", catalog, tokenizer,
                        tokenizer_sha256=file_digest(cached_backbone_path() / "tokenizer.json"),
                        max_length=2048, overlap=512)
    for role in ("train", "selection"):
        for eid in split["eligible_roles"][role]:
            cache.ensure(eid, role)
    epoch_windows = sum(cache.count(eid) for eid in split["eligible_roles"]["train"])
    items = []
    for eid in split["eligible_roles"]["train"]:
        packed, _ = cache.get(eid)
        items.extend((eid, window) for window in range(len(packed))
                     if packed.attention_mask[window].all())
        if len(items) >= 48:
            break
    if len(items) < 48:
        raise ValueError("Insufficient full-context training windows for pilot")
    items = items[:48]
    pos_weight = 12.51799192117634

    def release():
        gc.collect()
        torch.cuda.empty_cache()

    trials = []
    for attention in attentions:
        for microbatch in microbatches:
            torch.manual_seed(20260924)
            try:
                model = ModernBertAdModel.from_pretrained(attention=attention, timing=True).to("cuda")
                seconds, peak, _ = _time_training(model, cache, items, microbatch=microbatch,
                                                  pos_weight=pos_weight, timed=True)
                trials.append({"attention": attention, "microbatch": microbatch,
                               "seconds_per_window": seconds, "peak_allocated_bytes": peak})
                print(json.dumps(trials[-1]), flush=True)
            except Exception as error:  # OOM, missing FlashAttention wheel, unsupported GPU
                trials.append({"attention": attention, "microbatch": microbatch,
                               "error": f"{type(error).__name__}: {str(error)[:300]}"})
                print(json.dumps(trials[-1]), flush=True)
                model = None
                release()
                # OOM: larger microbatches won't fit either. Anything else: this
                # attention implementation is unavailable here.
                break
            model = None
            release()
    measured = [trial for trial in trials if "seconds_per_window" in trial]
    if not measured:
        raise RuntimeError(f"No benchmark setting succeeded: {trials}")
    best = min(measured, key=lambda trial: trial["seconds_per_window"])
    torch.manual_seed(20260924)
    model = ModernBertAdModel.from_pretrained(attention=best["attention"], timing=True).to("cuda")
    _, _, optimizer = _time_training(model, cache, items, microbatch=best["microbatch"],
                                     pos_weight=pos_weight, timed=True)
    scratch = CAMPAIGN / "benchmark-checkpoint.pt"
    started = time.monotonic()
    _atomic_torch(scratch, {"model": model.state_dict(), "optimizer": optimizer.state_dict()})
    save_seconds = time.monotonic() - started
    started = time.monotonic()
    reloaded = torch.load(scratch, map_location="cpu", weights_only=False)
    load_seconds = time.monotonic() - started
    reload_equal = all(torch.equal(value.cpu(), reloaded["model"][key])
                       for key, value in model.state_dict().items())
    size = scratch.stat().st_size
    scratch.unlink()
    started = time.monotonic()
    _selection_evaluation(model, catalog, split, cache, device="cuda", pos_weight=pos_weight,
                          precision="bf16", microbatch=best["microbatch"], log_every_windows=10**9)
    validation_seconds = time.monotonic() - started
    epoch_hours = (best["seconds_per_window"] * epoch_windows + validation_seconds
                   + math.ceil(epoch_windows / 2048) * save_seconds) / 3600
    run_hours = 5 * epoch_hours
    hours = {"epoch": epoch_hours, "run_5_epochs": run_hours,
             "stage_a_2_runs": 2 * run_hours, "stage_b_3_runs": 3 * run_hours}
    report = {"trials": trials, "selected": best, "gpu": torch.cuda.get_device_name(0),
        "epoch_windows": epoch_windows,
        "checkpoint_bytes": size, "checkpoint_save_seconds": save_seconds,
        "checkpoint_load_seconds": load_seconds, "checkpoint_reload_equal": reload_equal,
        "validation_seconds": validation_seconds, "projected_hours": hours,
        "price_per_hour": price,
        "projected_dollars": {key: value * price for key, value in hours.items()} if price else None,
        "note": "Upper bound: runs stop early at patience 2. Excludes setup and restarts.",
        "source_sha256": source_hashes(), "timestamp_unix": time.time()}
    write_json(PACKAGE / "runs/runpod-benchmark.json", report)
    print(json.dumps(report, indent=2), flush=True)


def source_hashes():
    paths = sorted((PACKAGE / "text_ads").glob("*.py")) + [PACKAGE / "corpus.py"]
    return {str(path.relative_to(PACKAGE)): digest(path) for path in paths}


SMOKES = {"timed": PACKAGE / "runs/runpod-smoke-timed", "text": PACKAGE / "runs/runpod-smoke-text"}


def ready():
    benchmark_report = json.loads((PACKAGE / "runs/runpod-benchmark.json").read_text())
    if benchmark_report["source_sha256"] != source_hashes():
        raise ValueError("Code changed since pilot; rerun benchmark and smoke in a new directory")
    for architecture, smoke in SMOKES.items():
        result = json.loads((smoke / "training-result.json").read_text())
        config = json.loads((smoke / "config.json").read_text())
        smoke_inputs = json.loads((smoke / "inputs.json").read_text())
        for name, expected in smoke_inputs["source_sha256"].items():
            path = PACKAGE / "corpus.py" if name == "corpus.py" else PACKAGE / "text_ads" / name
            if digest(path) != expected:
                raise ValueError(f"{architecture} smoke source differs from current implementation")
        runtimes = [json.loads(path.read_text()) for path in (smoke / "runtime").glob("*.json")]
        if (not runtimes or any(row.get("device") != "cuda" for row in runtimes)
                or config.get("precision") != "bf16" or config.get("architecture") != architecture
                or config.get("max_length") != 2048 or not result["history"]
                or digest(smoke / "best-model.safetensors") != result["checkpoint_sha256"]):
            raise ValueError(f"A completed CUDA BF16 full-context {architecture} smoke run is required")
    print(f"Pilot and both smokes passed. Selected setting: {benchmark_report['selected']}")


def export(campaign):
    campaign = Path(campaign).resolve()
    result = json.loads((campaign / "campaign-result.json").read_text())
    children = []
    for row in result["runs"]:
        child = campaign / Path(row["path"]).name
        if child.is_symlink() or child.parent != campaign:
            raise ValueError("Unsafe campaign child")
        receipt = json.loads((child / "training-result.json").read_text())
        if digest(child / "best-model.safetensors") != receipt["checkpoint_sha256"]:
            raise ValueError(f"Checkpoint checksum mismatch: {child}")
        children.append(child)
    if result.get("kind") != "modernbert-timing-campaign-v1":
        raise ValueError("Only timing campaigns are exported")
    # Stage A alone returns 2 runs; a completed Stage B returns 5.
    expected = {"A": 2, "B": 5}[result["stage"]]
    if len(children) != expected or len(set(children)) != expected:
        raise ValueError(f"Expected {expected} completed campaign runs, found {len(children)}")
    if Path(result["selected_run"]).name not in {child.name for child in children}:
        raise ValueError("Selected run not in completed campaign")
    selected = campaign / Path(result["selected_run"]).name
    if json.loads((selected / "config.json").read_text()).get("architecture") != "timed":
        raise ValueError("Selected run must be the timed baseline, not the text ablation")
    archive = campaign.parent / f"{campaign.name}-return.tar.gz"
    if archive.exists():
        raise FileExistsError(f"Preserve existing export: {archive}")
    for name in ("runpod-preflight.json", "runpod-benchmark.json", "runpod-environment.txt",
                 "campaign-console.log"):
        source = campaign.parent / name
        target = campaign / name
        if source.is_file():
            if target.exists() and digest(target) != digest(source):
                raise ValueError(f"Existing return environment differs: {target}")
            if not target.exists():
                shutil.copyfile(source, target)
    files = []
    for path in sorted(campaign.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Refusing symlink: {path}")
        if path == campaign / "return-SHA256SUMS.json":
            continue
        if path.suffix == ".safetensors" and path.name != "best-model.safetensors":
            # Historical best generations are needed for resume, not grading.
            continue
        if path.is_file() and path.suffix in {".json", ".jsonl", ".log", ".txt", ".safetensors"}:
            files.append(path)
    transfer = {str(path.relative_to(campaign)): digest(path) for path in files}
    receipt_path = campaign / "return-SHA256SUMS.json"
    if receipt_path.exists():
        if json.loads(receipt_path.read_text()) != transfer:
            raise ValueError("Return files changed since previous export attempt")
    else:
        write_json(receipt_path, transfer)
    with tarfile.open(archive, "x:gz") as bundle:
        for path in [*files, receipt_path]:
            bundle.add(path, arcname=str(path.relative_to(campaign.parent)), recursive=False)
    checksum = digest(archive)
    archive.with_suffix(archive.suffix + ".sha256").write_text(f"{checksum}  {archive.name}\n")
    print(f"Return archive: {archive}\nSHA256: {checksum}")
    print("Optimizer states stay on the Pod (deleted at termination); this archive is for export/grading, not resume.")


def verify_return(campaign):
    campaign = Path(campaign).resolve()
    inventory = json.loads((campaign / "return-SHA256SUMS.json").read_text())
    for name, checksum in inventory.items():
        relative = PurePosixPath(name)
        path = campaign.joinpath(*relative.parts)
        if relative.is_absolute() or ".." in relative.parts or path.is_symlink() or not path.resolve().is_relative_to(campaign):
            raise ValueError(f"Unsafe return member: {name}")
        if digest(path) != checksum:
            raise ValueError(f"Return checksum mismatch: {name}")
    print(f"Verified {len(inventory)} returned files. Original receipts unchanged.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("restore", "download", "preflight", "benchmark", "ready", "export", "verify-return"))
    parser.add_argument("--root", type=Path, default=PACKAGE / "data")
    parser.add_argument("--campaign", type=Path, default=CAMPAIGN)
    parser.add_argument("--price", type=float, help="GPU $/hour for benchmark projections")
    parser.add_argument("--gpus", default=",".join(ALLOWED_GPUS),
                        help="comma-separated GPU name tokens preflight accepts")
    args = parser.parse_args()
    if args.command == "restore":
        restore(args.root)
    elif args.command == "preflight":
        preflight(tuple(token.strip() for token in args.gpus.split(",") if token.strip()))
    elif args.command == "benchmark":
        benchmark(args.price)
    elif args.command == "export":
        export(args.campaign)
    elif args.command == "verify-return":
        verify_return(args.campaign)
    else:
        globals()[args.command]()


if __name__ == "__main__":
    main()
