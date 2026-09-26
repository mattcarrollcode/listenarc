"""Device, precision, progress-log and immutable-file helpers for training runs."""

from __future__ import annotations

from contextlib import nullcontext
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path

import torch


def _write_new_json(path: Path, value: dict | list) -> None:
    content = json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + "\n"
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        if path.read_text() != content:
            raise ValueError(f"existing immutable run receipt differs: {path}")
    else:
        path.write_text(content)


def _digest(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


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
