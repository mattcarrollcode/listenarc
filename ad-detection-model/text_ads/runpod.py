"""Runpod transfer, preflight and measured A100 pilot. Never opens human labels."""
from __future__ import annotations

import argparse
import hashlib
import importlib.metadata
import json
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


def preflight():
    import torch
    from .data import Catalog
    from .splits import audit
    from .model import cached_backbone_path, load_tokenizer
    if platform.system() != "Linux" or not torch.cuda.is_available():
        raise RuntimeError("A Linux CUDA Pod is required; refusing CPU/MPS fallback")
    name = torch.cuda.get_device_name(0)
    if ("A100" not in name or "MIG" in name or torch.cuda.device_count() != 1
            or torch.cuda.get_device_properties(0).total_memory < 39_000_000_000):
        raise RuntimeError(f"Expected exactly one A100, found {torch.cuda.device_count()}: {name}")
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
    if free < 50 * 1024**3:
        raise RuntimeError("Require at least 50 GiB free on the training filesystem")
    if not Path("/workspace").is_mount() or not PACKAGE.is_relative_to(Path("/workspace")):
        raise RuntimeError("Clone must be under mounted /workspace; confirm it is a NETWORK volume in console")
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
        "git_commit": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=PACKAGE, text=True).strip(),
        "nvidia_smi": subprocess.check_output(["nvidia-smi"], text=True),
        "timestamp_unix": time.time()}
    write_json(PACKAGE / "runs/runpod-preflight.json", report)
    freeze = subprocess.check_output([os.sys.executable, "-m", "pip", "freeze"], text=True)
    (PACKAGE / "runs/runpod-environment.txt").write_text(freeze)
    print(json.dumps(report, indent=2), flush=True)


def benchmark():
    import torch
    from .data import Catalog
    from .model import ModernBertAdModel, load_tokenizer
    from .splits import audit
    from .train import _run_window
    from .windows import make_windows
    if not torch.cuda.is_available() or not torch.cuda.is_bf16_supported():
        raise RuntimeError("CUDA BF16 required")
    catalog = Catalog(PACKAGE / "data")
    split = audit(catalog)
    tokenizer = load_tokenizer()
    windows = []
    for eid in split["eligible_roles"]["train"]:
        windows.extend(w for w in make_windows(catalog.episode(eid, role="train"), tokenizer,
                       max_length=2048, overlap=512) if len(w.input_ids) == 2048)
        if len(windows) >= 48:
            break
    if len(windows) < 48:
        raise ValueError("Insufficient full-context training windows for pilot")
    torch.manual_seed(20260924)
    model = ModernBertAdModel.from_pretrained(attention="sdpa").to("cuda").train()
    optimizer = torch.optim.AdamW(model.parameters(), lr=1e-5, weight_decay=0.01)
    torch.cuda.reset_peak_memory_stats()
    elapsed = None
    for index, window in enumerate(windows[:48]):
        if index == 16:
            torch.cuda.synchronize()
            started = time.monotonic()
        with torch.autocast("cuda", dtype=torch.bfloat16):
            loss = _run_window(model, window, "cuda", 12.51799192117634)
        if not torch.isfinite(loss):
            raise ValueError("Non-finite pilot loss")
        (loss / 16).backward()
        if (index + 1) % 16 == 0:
            norm = torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0, error_if_nonfinite=True)
            optimizer.step()
            optimizer.zero_grad(set_to_none=True)
        if (index + 1) % 8 == 0:
            print(json.dumps({"pilot_window": index + 1, "loss": loss.item()}), flush=True)
    torch.cuda.synchronize()
    elapsed = time.monotonic() - started
    per_window = elapsed / 32
    report = {"measured_windows": 32, "warmup_windows": 16,
        "seconds_per_window": per_window, "peak_allocated_bytes": torch.cuda.max_memory_allocated(),
        "training_only_hours_per_epoch": per_window * 12903 / 3600,
        "training_only_hours_20_epochs": per_window * 12903 * 20 / 3600,
        "excludes": ["validation", "checkpoint IO", "tokenization", "export", "grading"],
        "note": "Pilot only; actual epoch timing is authoritative. No weights retained.",
        "source_sha256": source_hashes(), "timestamp_unix": time.time()}
    write_json(PACKAGE / "runs/runpod-benchmark.json", report)
    print(json.dumps(report, indent=2), flush=True)


def source_hashes():
    paths = sorted((PACKAGE / "text_ads").glob("*.py")) + [PACKAGE / "corpus.py"]
    return {str(path.relative_to(PACKAGE)): digest(path) for path in paths}


def ready():
    benchmark_report = json.loads((PACKAGE / "runs/runpod-benchmark.json").read_text())
    if benchmark_report["source_sha256"] != source_hashes():
        raise ValueError("Code changed since pilot; rerun benchmark and smoke in a new directory")
    smoke = PACKAGE / "runs/runpod-smoke"
    result = json.loads((smoke / "training-result.json").read_text())
    config = json.loads((smoke / "config.json").read_text())
    smoke_inputs = json.loads((smoke / "inputs.json").read_text())
    for name, expected in smoke_inputs["source_sha256"].items():
        path = PACKAGE / "corpus.py" if name == "corpus.py" else PACKAGE / "text_ads" / name
        if digest(path) != expected:
            raise ValueError("Smoke source differs from current implementation")
    runtimes = [json.loads(path.read_text()) for path in (smoke / "runtime").glob("*.json")]
    if (not runtimes or any(row.get("device") != "cuda" for row in runtimes)
            or config.get("precision") != "bf16"
            or config.get("max_length") != 2048 or not result["history"]
            or digest(smoke / "best-model.safetensors") != result["checkpoint_sha256"]):
        raise ValueError("A completed CUDA BF16 full-context smoke run is required")
    print("Pilot and smoke passed. Starting/resuming the declared full campaign.")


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
    if len(children) != 4 or len(set(children)) != 4:
        raise ValueError("Expected four completed campaign runs")
    if Path(result["selected_run"]).name not in {child.name for child in children}:
        raise ValueError("Selected run not in completed campaign")
    archive = campaign.parent / f"{campaign.name}-return.tar.gz"
    if archive.exists():
        raise FileExistsError(f"Preserve existing export: {archive}")
    for name in ("runpod-preflight.json", "runpod-benchmark.json", "runpod-environment.txt"):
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
    print("Optimizer states remain on the network volume; this archive is for export/grading, not resume.")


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
    parser.add_argument("--campaign", type=Path, default=PACKAGE / "runs/runpod-a100-v1")
    args = parser.parse_args()
    if args.command == "restore":
        restore(args.root)
    elif args.command == "export":
        export(args.campaign)
    elif args.command == "verify-return":
        verify_return(args.campaign)
    else:
        globals()[args.command]()


if __name__ == "__main__":
    main()
