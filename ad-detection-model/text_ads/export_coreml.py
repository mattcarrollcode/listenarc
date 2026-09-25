"""Export the frozen three-head ModernBERT to a static-shape Core ML ML Program."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path

import numpy as np
import torch
from torch import nn

from . import time_features
from .model import ModernBertAdModel, load_checkpoint


class ExportWrapper(nn.Module):
    def __init__(self, model: ModernBertAdModel):
        super().__init__()
        self.model = model

    def forward(self, input_ids: torch.Tensor, attention_mask: torch.Tensor,
                time_features: torch.Tensor | None = None):
        # Core ML's public integer tensor interface is int32. PyTorch embedding
        # indices and the encoder attention path expect int64.
        return self.model(input_ids.long(), attention_mask.long(), time_features)


def _reference_time_features(sequence_length: int) -> torch.Tensor:
    """Real feature values for a synthetic 10-minute episode, one word per token."""
    vectors = [time_features.word_vector(index * 0.3, 600.0) for index in range(sequence_length)]
    values = torch.tensor([vectors], dtype=torch.float32)
    values[0, 0] = 0  # CLS
    return values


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
    example = (ids, mask)
    inputs = [ct.TensorType(name="input_ids", shape=ids.shape, dtype=np.int32),
              ct.TensorType(name="attention_mask", shape=mask.shape, dtype=np.int32)]
    if model.timing:
        features = _reference_time_features(sequence_length)
        example += (features,)
        inputs.append(ct.TensorType(name="time_features", shape=features.shape, dtype=np.float32))
    with torch.no_grad():
        traced = torch.jit.trace(wrapper, example, strict=False, check_trace=False)
        reference = [v.detach().numpy() for v in wrapper(*example)]
    artifact = ct.convert(
        traced, source="pytorch", convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16 if precision == "float16" else ct.precision.FLOAT32,
        inputs=inputs,
        outputs=[ct.TensorType(name="adness_logits"),
                 ct.TensorType(name="start_logits"),
                 ct.TensorType(name="end_logits")],
    )
    artifact.save(str(destination))
    receipt = {"kind": "modernbert-coreml-export", "smoke_only": smoke,
               "sequence_length": sequence_length, "input_dtype": "int32",
               "schema": model.schema,
               "inputs": [spec.name for spec in inputs],
               "time_features": ({"schema": time_features.SCHEMA, "digest": time_features.DIGEST,
                                  "count": time_features.COUNT} if model.timing else None),
               "outputs": ["adness_logits", "start_logits", "end_logits"],
               "format": "mlprogram", "precision": precision,
               "files": {p.relative_to(destination).as_posix(): sha256(p)
                         for p in sorted(destination.rglob("*")) if p.is_file()}}
    try:
        feed = {"input_ids": ids.numpy(), "attention_mask": mask.numpy()}
        if model.timing:
            feed["time_features"] = example[2].numpy()
        result = artifact.predict(feed)
        errors = [np.abs(result[key] - value) for key, value in zip(receipt["outputs"], reference)]
        receipt["max_absolute_error"] = max(float(error.max()) for error in errors)
        receipt["mean_absolute_error"] = sum(float(error.mean()) for error in errors) / len(errors)
    except Exception as exc:
        receipt["prediction_error"] = f"{type(exc).__name__}: {exc}"
    return receipt


def export_checkpoint(checkpoint: Path, destination: Path, *, sequence_length: int = 2048,
                      precision: str = "float16") -> dict:
    """Export a locally produced frozen checkpoint; never initialize random heads."""
    model = load_checkpoint(Path(checkpoint))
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
    parser.add_argument("--diagnostic-timed", action="store_true",
                        help="smoke export of an UNTRAINED timed model with a randomized "
                             "time_mlp output layer, to exercise the timing path")
    args = parser.parse_args()
    if args.checkpoint:
        value = export_checkpoint(args.checkpoint, args.destination, sequence_length=args.length,
                                  precision=args.precision)
    else:
        model = ModernBertAdModel.from_pretrained(timing=args.diagnostic_timed)
        if args.diagnostic_timed:
            torch.manual_seed(20260925)
            torch.nn.init.normal_(model.time_mlp[2].weight, std=0.02)
        value = export(model, args.destination,
                       sequence_length=args.length, smoke=True, precision=args.precision)
    content = json.dumps(value, indent=2, sort_keys=True) + "\n"
    if args.receipt is not None:
        args.receipt.parent.mkdir(parents=True, exist_ok=True)
        with args.receipt.open("x", encoding="utf-8") as handle:
            handle.write(content)
    print(content, end="")
