#!/usr/bin/env python3
"""Measure Torch/Core ML parity for the V3 line-probability contract.

The normal V3 evaluation deliberately runs the production Swift decoder.  This
check is a runtime/export check only: it feeds the same fixed token windows to
the trained Torch checkpoint and the converted Core ML package, compares the
per-token ad probabilities, and verifies that both runtimes produce the same
structural line blocks.  By default it uses only dev, calibration, and hard
negative rows, keeping the frozen test set available for the one-shot final
evaluation.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import time
from pathlib import Path
from typing import Any, Mapping, Sequence


class V3ParityError(RuntimeError):
    """Raised when a parity input or result cannot satisfy the contract."""


DEFAULT_PARTITIONS = ("dev", "calibration", "hard_negative")
DEFAULT_THRESHOLD = 0.5
DEFAULT_MAX_ABS_DIFF = 0.02


def _read(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise V3ParityError(f"missing JSON input: {path}") from exc
    except json.JSONDecodeError as exc:
        raise V3ParityError(f"invalid JSON input: {path}: {exc}") from exc


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    if path.is_file():
        with path.open("rb") as handle:
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(chunk)
        return digest.hexdigest()
    if not path.is_dir():
        raise V3ParityError(f"cannot hash missing artifact: {path}")
    for child in sorted(
        (item for item in path.rglob("*") if item.is_file()),
        key=lambda item: str(item.relative_to(path)),
    ):
        digest.update(str(child.relative_to(path)).encode("utf-8"))
        digest.update(b"\0")
        with child.open("rb") as handle:
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(chunk)
        digest.update(b"\n")
    return digest.hexdigest()


def _manifest_content_sha256(payload: Mapping[str, Any]) -> str:
    copied = dict(payload)
    copied.pop("contentSha256", None)
    encoded = json.dumps(copied, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()


def _resolve_transcript(root: Path, slug: str, originals: Mapping[str, Any]) -> Path:
    if slug in originals:
        raw_value = str(originals[slug].get("transcript", "")).strip()
        if not raw_value:
            raise V3ParityError(f"{slug}: original episode has no transcript")
        value = Path(raw_value)
        return value if value.is_absolute() else root / value
    return root / "data" / "normalized" / "v3" / "transcripts" / f"{slug}.json"


def _rows(root: Path, manifest_path: Path, partitions: Sequence[str]) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    manifest = _read(manifest_path)
    if not isinstance(manifest, Mapping):
        raise V3ParityError("frozen V3 manifest must be an object")
    if str(manifest.get("status", "")) != "frozen":
        raise V3ParityError("parity requires a frozen V3 manifest")
    expected_hash = str(manifest.get("contentSha256", ""))
    if expected_hash != _manifest_content_sha256(manifest):
        raise V3ParityError("frozen V3 manifest content hash is invalid")
    selected = tuple(dict.fromkeys(str(value).strip() for value in partitions if str(value).strip()))
    if not selected:
        raise V3ParityError("at least one parity partition is required")
    if "test" in selected:
        raise V3ParityError(
            "parity intentionally excludes the frozen test set; use final evaluation for test evidence"
        )
    originals_payload = _read(root / "data" / "manifests" / "episodes.json")
    if not isinstance(originals_payload, list):
        raise V3ParityError("data/manifests/episodes.json must be a list")
    originals = {str(row.get("slug")): row for row in originals_payload if isinstance(row, Mapping)}
    rows: list[dict[str, Any]] = []
    for partition in selected:
        values = manifest.get(partition)
        if not isinstance(values, list):
            raise V3ParityError(f"manifest partition is not a list: {partition}")
        for row in values:
            if not isinstance(row, Mapping) or not str(row.get("slug", "")).strip():
                raise V3ParityError(f"{partition}: malformed episode row")
            copied = dict(row)
            copied["partition"] = partition
            copied["slug"] = str(row["slug"])
            copied["transcriptPath"] = str(_resolve_transcript(root, copied["slug"], originals))
            rows.append(copied)
    if not rows:
        raise V3ParityError("selected parity partitions contain no episodes")
    return dict(manifest), rows


def _structure(blocks: Sequence[Any]) -> list[tuple[int, int, float, float]]:
    result = []
    for block in blocks:
        result.append(
            (
                int(block.start_line),
                int(block.end_line),
                round(float(block.start), 2),
                round(float(block.end), 2),
            )
        )
    return result


def _coreml_window_probabilities(core_model: Any, windows: Sequence[Any]) -> list[list[float]]:
    import numpy as np

    values: list[list[float]] = []
    for window in windows:
        output = core_model.predict(
            {
                "input_ids": np.asarray([window.input_ids], dtype=np.int32),
                "attention_mask": np.asarray([window.attention_mask], dtype=np.int32),
            }
        )
        if not output:
            raise V3ParityError("Core ML returned no output")
        logits = np.asarray(next(iter(output.values())))
        if logits.ndim == 3:
            logits = logits[0]
        if logits.ndim != 2 or logits.shape[-1] != 2:
            raise V3ParityError(f"Core ML logits have unexpected shape: {logits.shape}")
        logits = logits.astype(np.float64, copy=False)
        logits -= logits.max(axis=-1, keepdims=True)
        probabilities = np.exp(logits)
        probabilities /= probabilities.sum(axis=-1, keepdims=True)
        values.append(probabilities[:, 1].tolist())
    return values


def _torch_window_probabilities(model: Any, windows: Sequence[Any], *, device: str, batch_size: int) -> list[list[float]]:
    import torch

    values: list[list[float]] = []
    torch_device = torch.device(device)
    with torch.no_grad():
        for offset in range(0, len(windows), batch_size):
            batch = windows[offset : offset + batch_size]
            input_ids = torch.tensor(
                [window.input_ids for window in batch], dtype=torch.long, device=torch_device
            )
            attention = torch.tensor(
                [window.attention_mask for window in batch], dtype=torch.long, device=torch_device
            )
            output = model(input_ids=input_ids, attention_mask=attention)
            probabilities = torch.softmax(output.logits.float(), dim=-1)[..., 1]
            values.extend(probabilities.detach().cpu().tolist())
    return values


def compare(
    project_root: str | Path = ".",
    *,
    checkpoint: str | Path = "models/minilm-v3",
    artifact: str | Path = "models/minilm-v3/AdClassifier.mlpackage",
    manifest: str | Path = "data/manifests/splits-v3.json",
    partitions: Sequence[str] = DEFAULT_PARTITIONS,
    device: str = "cpu",
    batch_size: int = 8,
    threshold: float = DEFAULT_THRESHOLD,
    max_abs_diff: float = DEFAULT_MAX_ABS_DIFF,
) -> dict[str, Any]:
    """Compare a V3 checkpoint and Core ML artifact on non-test partitions."""

    if not 0.0 < float(threshold) < 1.0:
        raise V3ParityError("threshold must be strictly between zero and one")
    if batch_size < 1:
        raise V3ParityError("batch_size must be positive")
    if max_abs_diff < 0.0 or not math.isfinite(float(max_abs_diff)):
        raise V3ParityError("max_abs_diff must be finite and non-negative")
    root = Path(project_root).resolve()
    checkpoint_path = Path(checkpoint)
    if not checkpoint_path.is_absolute():
        checkpoint_path = root / checkpoint_path
    artifact_path = Path(artifact)
    if not artifact_path.is_absolute():
        artifact_path = root / artifact_path
    manifest_path = Path(manifest)
    if not manifest_path.is_absolute():
        manifest_path = root / manifest_path
    training_path = checkpoint_path / "training.json"
    training = _read(training_path)
    if not isinstance(training, Mapping) or str(training.get("modelVersion", "")).casefold() != "v3":
        raise V3ParityError("checkpoint training metadata is not a V3 run")
    frozen, rows = _rows(root, manifest_path, partitions)
    if str(training.get("frozenManifestSha256", "")) != str(frozen.get("contentSha256", "")):
        raise V3ParityError("checkpoint and frozen manifest hashes do not match")
    if not artifact_path.exists():
        raise V3ParityError(f"missing Core ML artifact: {artifact_path}")

    # Imports are intentionally delayed so metadata validation fails quickly
    # on machines that do not have the Core ML/PyTorch runtime installed.
    import coremltools as ct
    from transformers import AutoTokenizer

    from admodel.infer import decode_line_probabilities, line_probabilities_from_windows, load_tokenizer_and_model
    from admodel.schema import read_transcript
    from admodel.windowing import build_windows

    tokenizer = AutoTokenizer.from_pretrained(str(checkpoint_path))
    torch_tokenizer, torch_model = load_tokenizer_and_model(checkpoint_path, device=device)
    # Keep one tokenizer object for both runtime paths and assert the loader did
    # not silently select a different vocabulary.
    if getattr(tokenizer, "vocab_size", None) != getattr(torch_tokenizer, "vocab_size", None):
        raise V3ParityError("Torch and pretokenization tokenizers disagree")
    torch_model.eval()
    core_model = ct.models.MLModel(str(artifact_path), compute_units=ct.ComputeUnit.ALL)

    started = time.monotonic()
    episodes: list[dict[str, Any]] = []
    total_windows = 0
    total_tokens = 0
    total_abs_error = 0.0
    max_error = 0.0
    structural_mismatches = 0
    for number, row in enumerate(rows, 1):
        slug = str(row["slug"])
        transcript_path = Path(str(row["transcriptPath"]))
        transcript = read_transcript(transcript_path, slug)
        windows = build_windows(transcript.lines, tokenizer, max_tokens=512, stride=256)
        if not windows:
            raise V3ParityError(f"{slug}: transcript produced no token windows")
        torch_values = _torch_window_probabilities(
            torch_model, windows, device=device, batch_size=batch_size
        )
        core_values = _coreml_window_probabilities(core_model, windows)
        if len(torch_values) != len(core_values):
            raise V3ParityError(f"{slug}: runtime window counts differ")
        errors: list[float] = []
        for window, expected, actual in zip(windows, torch_values, core_values):
            if len(expected) != len(actual):
                raise V3ParityError(f"{slug}/window-{window.index}: runtime token counts differ")
            for token, left, right in zip(range(len(expected)), expected, actual):
                if token >= len(window.attention_mask) or not window.attention_mask[token]:
                    continue
                error = abs(float(left) - float(right))
                errors.append(error)
        if not errors:
            raise V3ParityError(f"{slug}: no attended tokens were compared")
        torch_lines = line_probabilities_from_windows(windows, torch_values)
        core_lines = line_probabilities_from_windows(windows, core_values)
        torch_blocks = decode_line_probabilities(transcript.lines, torch_lines, threshold=threshold)
        core_blocks = decode_line_probabilities(transcript.lines, core_lines, threshold=threshold)
        torch_structure = _structure(torch_blocks)
        core_structure = _structure(core_blocks)
        structural_equal = torch_structure == core_structure
        if not structural_equal:
            structural_mismatches += 1
        episode_max = max(errors)
        episode_sum = sum(errors)
        total_windows += len(windows)
        total_tokens += len(errors)
        total_abs_error += episode_sum
        max_error = max(max_error, episode_max)
        episodes.append(
            {
                "slug": slug,
                "partition": str(row["partition"]),
                "windows": len(windows),
                "attendedTokens": len(errors),
                "maxAbsDiff": episode_max,
                "meanAbsDiff": episode_sum / len(errors),
                "decodedStructuralParity": structural_equal,
                "torchBlocks": torch_structure,
                "coremlBlocks": core_structure,
            }
        )
        print(f"v3 Core ML parity {number}/{len(rows)}: {slug}", flush=True)

    mean_error = total_abs_error / total_tokens if total_tokens else float("inf")
    passed = structural_mismatches == 0 and max_error <= max_abs_diff
    return {
        "schemaVersion": 1,
        "status": "green" if passed else "red",
        "pass": passed,
        "modelVersion": "v3",
        "checkpoint": str(checkpoint_path),
        "checkpointSha256": _sha256(checkpoint_path / "model.safetensors"),
        "artifact": str(artifact_path),
        "artifactSha256": _sha256(artifact_path),
        "frozenManifest": str(manifest_path),
        "frozenManifestSha256": str(frozen.get("contentSha256")),
        "partitions": list(dict.fromkeys(str(value) for value in partitions)),
        "testExcluded": True,
        "threshold": float(threshold),
        "maxAllowedAbsDiff": float(max_abs_diff),
        "episodes": episodes,
        "summary": {
            "episodes": len(episodes),
            "windows": total_windows,
            "attendedTokens": total_tokens,
            "maxAbsDiff": max_error,
            "meanAbsDiff": mean_error,
            "structuralMismatches": structural_mismatches,
            "elapsedSec": time.monotonic() - started,
        },
        "method": "same fixed 512-token/256-stride windows; Torch and Core ML softmax(ad) per attended token; line-run structural comparison",
    }


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--checkpoint", default="models/minilm-v3")
    parser.add_argument("--artifact", default="models/minilm-v3/AdClassifier.mlpackage")
    parser.add_argument("--manifest", default="data/manifests/splits-v3.json")
    parser.add_argument("--partitions", default=",".join(DEFAULT_PARTITIONS))
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default="cpu")
    parser.add_argument("--batch-size", type=int, default=8)
    parser.add_argument("--threshold", type=float, default=DEFAULT_THRESHOLD)
    parser.add_argument("--max-abs-diff", type=float, default=DEFAULT_MAX_ABS_DIFF)
    parser.add_argument("--output", default="reports/v3-parity.json")
    args = parser.parse_args(argv)
    result = compare(
        args.project_root,
        checkpoint=args.checkpoint,
        artifact=args.artifact,
        manifest=args.manifest,
        partitions=tuple(value.strip() for value in args.partitions.split(",") if value.strip()),
        device=args.device,
        batch_size=args.batch_size,
        threshold=args.threshold,
        max_abs_diff=args.max_abs_diff,
    )
    output = Path(args.output)
    if not output.is_absolute():
        output = Path(args.project_root).resolve() / output
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if result["pass"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
