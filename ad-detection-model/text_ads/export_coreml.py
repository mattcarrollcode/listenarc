"""Export the frozen three-head ModernBERT to a static-shape Core ML ML Program."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path

import numpy as np
import torch
from torch import nn

from .model import ModernBertAdModel, load_tokenizer


class ExportWrapper(nn.Module):
    def __init__(self, model: ModernBertAdModel):
        super().__init__()
        self.model = model

    def forward(self, input_ids: torch.Tensor, attention_mask: torch.Tensor):
        # Core ML's public integer tensor interface is int32. PyTorch embedding
        # indices and the encoder attention path expect int64.
        return self.model(input_ids.long(), attention_mask.long())


def sha256(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def export(model: ModernBertAdModel, destination: Path, *, sequence_length: int = 2048,
           smoke: bool = False, precision: str = "float16") -> dict:
    import coremltools as ct

    if sequence_length <= 0 or sequence_length > 8192 or precision not in {"float16", "float32"}:
        raise ValueError("invalid fixed sequence length")
    destination = Path(destination)
    if destination.exists():
        raise FileExistsError(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    model = model.cpu().eval()
    wrapper = ExportWrapper(model).eval()
    ids = torch.ones((1, sequence_length), dtype=torch.int32)
    mask = torch.ones_like(ids)
    with torch.no_grad():
        traced = torch.jit.trace(wrapper, (ids, mask), strict=False, check_trace=False)
        reference = [v.detach().numpy() for v in wrapper(ids, mask)]
    artifact = ct.convert(
        traced, source="pytorch", convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16 if precision == "float16" else ct.precision.FLOAT32,
        inputs=[ct.TensorType(name="input_ids", shape=ids.shape, dtype=np.int32),
                ct.TensorType(name="attention_mask", shape=mask.shape, dtype=np.int32)],
        outputs=[ct.TensorType(name="adness_logits"),
                 ct.TensorType(name="start_logits"),
                 ct.TensorType(name="end_logits")],
    )
    artifact.save(str(destination))
    receipt = {"kind": "modernbert-coreml-export", "smoke_only": smoke,
               "sequence_length": sequence_length, "input_dtype": "int32",
               "outputs": ["adness_logits", "start_logits", "end_logits"],
               "format": "mlprogram", "precision": precision,
               "files": {p.relative_to(destination).as_posix(): sha256(p)
                         for p in sorted(destination.rglob("*")) if p.is_file()}}
    try:
        result = artifact.predict({"input_ids": ids.numpy(), "attention_mask": mask.numpy()})
        errors = [np.abs(result[key] - value) for key, value in zip(receipt["outputs"], reference)]
        receipt["max_absolute_error"] = max(float(error.max()) for error in errors)
        receipt["mean_absolute_error"] = sum(float(error.mean()) for error in errors) / len(errors)
    except Exception as exc:
        receipt["prediction_error"] = f"{type(exc).__name__}: {exc}"
    return receipt


def export_checkpoint(checkpoint: Path, destination: Path, *, sequence_length: int = 2048,
                      precision: str = "float16") -> dict:
    """Export a locally produced frozen checkpoint; never initialize random heads."""
    from safetensors.torch import load_file

    model = ModernBertAdModel.from_pretrained()
    model.load_state_dict(load_file(str(checkpoint), device="cpu"), strict=True)
    receipt = export(model, destination, sequence_length=sequence_length, precision=precision)
    receipt["checkpoint_sha256"] = sha256(Path(checkpoint))
    return receipt


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument("destination", type=Path)
    parser.add_argument("--checkpoint", type=Path)
    parser.add_argument("--length", type=int, default=2048)
    parser.add_argument("--precision", choices=["float16", "float32"], default="float16")
    parser.add_argument("--receipt", type=Path)
    args = parser.parse_args()
    if args.checkpoint:
        value = export_checkpoint(args.checkpoint, args.destination, sequence_length=args.length,
                                  precision=args.precision)
    else:
        value = export(ModernBertAdModel.from_pretrained(), args.destination,
                       sequence_length=args.length, smoke=True, precision=args.precision)
    content = json.dumps(value, indent=2, sort_keys=True) + "\n"
    if args.receipt is not None:
        args.receipt.parent.mkdir(parents=True, exist_ok=True)
        with args.receipt.open("x", encoding="utf-8") as handle:
            handle.write(content)
    print(content, end="")
