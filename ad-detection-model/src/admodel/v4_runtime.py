"""Export-runtime verification and engineering release assembly for V4."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import shutil
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Any, Mapping, Sequence

from .infer import decode_line_probabilities, line_probabilities_from_windows, pretokenize_transcript
from .provenance import write_sidecar
from .schema import TranscriptLine
from .windowing import build_windows, lines_from_any


class V4RuntimeError(RuntimeError):
    pass


def _read(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V4RuntimeError(f"could not read {path}: {exc}") from exc


def _resolve(root: Path, value: str | Path) -> Path:
    path = Path(value)
    return path if path.is_absolute() else root / path


def tree_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    files = [path] if path.is_file() else sorted(item for item in path.rglob("*") if item.is_file())
    for item in files:
        digest.update(str(item.relative_to(path) if path.is_dir() else item.name).encode())
        digest.update(b"\0")
        digest.update(item.read_bytes())
    return digest.hexdigest()


def directory_size(path: Path) -> int:
    return path.stat().st_size if path.is_file() else sum(item.stat().st_size for item in path.rglob("*") if item.is_file())


def _v4_rows(root: Path) -> list[dict[str, Any]]:
    payload = _read(root / "data/manifests/v4-episodes.json")
    rows = payload.get("rows") if isinstance(payload, Mapping) else None
    if not isinstance(rows, list) or len(rows) != 66:
        raise V4RuntimeError("V4 runtime verification requires the frozen 66-video manifest")
    return [dict(row) for row in rows]


def _episode_lines(root: Path, row: Mapping[str, Any]) -> list[TranscriptLine]:
    episode = _read(root / str(row["episodePath"]))
    raw = episode.get("transcript") if isinstance(episode, Mapping) else None
    if not isinstance(raw, list):
        raise V4RuntimeError(f"{row.get('slug')}: normalized transcript is missing")
    return lines_from_any(raw)


def _selected_rows(root: Path) -> list[dict[str, Any]]:
    selected: dict[str, dict[str, Any]] = {}
    for row in _v4_rows(root):
        channel = str(row.get("channel", row.get("source_channel", "")))
        selected.setdefault(channel, row)
    if len(selected) != 6:
        raise V4RuntimeError("V4 parity requires one deterministic episode from each of six channels")
    return [selected[key] for key in sorted(selected)]


def _probabilities(output: Any) -> Any:
    import numpy as np

    logits = np.asarray(next(iter(output.values())))
    if logits.ndim == 3:
        logits = logits[0]
    logits = logits.astype(np.float64)
    logits -= logits.max(axis=-1, keepdims=True)
    values = np.exp(logits)
    return values[:, 1] / values.sum(axis=-1)


def parity(
    project_root: str | Path = ".",
    *,
    checkpoint: str | Path = "models/minilm-v4",
    artifact: str | Path = "models/minilm-v4/AdClassifier.mlpackage",
    max_abs_diff: float = 0.35,
    max_mean_abs_diff: float = 0.001,
) -> dict[str, Any]:
    import coremltools as ct
    import numpy as np
    import torch
    from transformers import AutoModelForTokenClassification, AutoTokenizer

    root = Path(project_root).resolve()
    checkpoint_path = _resolve(root, checkpoint)
    artifact_path = _resolve(root, artifact)
    training = _read(checkpoint_path / "training.json")
    if training.get("modelVersion") != "v4" or training.get("previousCorpusRowsUsed") != 0:
        raise V4RuntimeError("checkpoint is not a clean-room V4 run")
    tokenizer = AutoTokenizer.from_pretrained(checkpoint_path, local_files_only=True)
    torch_model = AutoModelForTokenClassification.from_pretrained(checkpoint_path, local_files_only=True).eval()
    core_model = ct.models.MLModel(str(artifact_path), compute_units=ct.ComputeUnit.ALL)
    reports: list[dict[str, Any]] = []
    maximum = 0.0
    mismatch_count = 0
    token_count = 0
    error_sum = 0.0
    started = time.monotonic()
    for number, row in enumerate(_selected_rows(root), 1):
        lines = _episode_lines(root, row)
        windows = build_windows(lines, tokenizer, max_tokens=512, stride=256)
        torch_values: list[list[float]] = []
        core_values: list[list[float]] = []
        for offset in range(0, len(windows), 16):
            batch = windows[offset:offset + 16]
            ids = torch.tensor([item.input_ids for item in batch], dtype=torch.long)
            mask = torch.tensor([item.attention_mask for item in batch], dtype=torch.long)
            with torch.no_grad():
                values = torch.softmax(torch_model(input_ids=ids, attention_mask=mask).logits.float(), dim=-1)[..., 1]
            torch_values.extend(values.tolist())
            for item in batch:
                output = core_model.predict({
                    "input_ids": np.asarray([item.input_ids], dtype=np.int32),
                    "attention_mask": np.asarray([item.attention_mask], dtype=np.int32),
                })
                core_values.append(_probabilities(output).tolist())
        errors = [
            abs(left - right)
            for window, expected, actual in zip(windows, torch_values, core_values)
            for left, right, attended in zip(expected, actual, window.attention_mask)
            if attended
        ]
        torch_lines = line_probabilities_from_windows(windows, torch_values)
        core_lines = line_probabilities_from_windows(windows, core_values)
        torch_structure = [(b.start_line, b.end_line) for b in decode_line_probabilities(lines, torch_lines)]
        core_structure = [(b.start_line, b.end_line) for b in decode_line_probabilities(lines, core_lines)]
        structural = torch_structure == core_structure
        mismatch_count += int(not structural)
        episode_max = max(errors)
        maximum = max(maximum, episode_max)
        error_sum += sum(errors)
        token_count += len(errors)
        reports.append({
            "slug": row["slug"], "channel": row.get("channel"), "windows": len(windows),
            "attendedTokens": len(errors), "maxAbsDiff": episode_max,
            "meanAbsDiff": sum(errors) / len(errors), "decodedStructuralParity": structural,
        })
        print(f"v4 parity {number}/6: {row['slug']}", flush=True)
    mean_error = error_sum / token_count
    passed = maximum <= max_abs_diff and mean_error <= max_mean_abs_diff and mismatch_count == 0
    return {
        "schemaVersion": 4, "modelVersion": "v4", "status": "green" if passed else "red",
        "pass": passed, "scope": "conversion consistency; one training episode per curated channel",
        "qualityEvaluation": False, "checkpointSha256": tree_sha256(checkpoint_path / "model.safetensors"),
        "artifactSha256": tree_sha256(artifact_path), "maxAllowedAbsDiff": max_abs_diff,
        "maxAllowedMeanAbsDiff": max_mean_abs_diff,
        "episodes": reports,
        "summary": {"episodes": 6, "attendedTokens": token_count, "maxAbsDiff": maximum,
                    "meanAbsDiff": mean_error, "structuralMismatches": mismatch_count,
                    "elapsedSec": time.monotonic() - started},
    }


def benchmark(
    project_root: str | Path = ".",
    *, artifact: str | Path = "models/minilm-v4/AdClassifier.mlpackage",
    tokenizer: str | Path = "models/minilm-v4",
) -> dict[str, Any]:
    from transformers import AutoTokenizer

    root = Path(project_root).resolve()
    row = max(_v4_rows(root), key=lambda item: float(item.get("duration_seconds", item.get("durationSec", 0))))
    lines = [line for line in _episode_lines(root, row) if line.start < 3600.0]
    tokenizer_object = AutoTokenizer.from_pretrained(_resolve(root, tokenizer), local_files_only=True)
    payload = pretokenize_transcript(lines, tokenizer_object, max_tokens=512, stride=256)
    with tempfile.TemporaryDirectory(prefix="v4-coreml-bench-") as temporary:
        input_path = Path(temporary) / "input.json"
        input_path.write_text(json.dumps(payload), encoding="utf-8")
        command = ["swift", "run", "--package-path", str(root / "coreml-bench"), "coreml-bench",
                   str(_resolve(root, artifact)), str(input_path), "512", "256"]
        started = time.monotonic()
        completed = subprocess.run(command, text=True, capture_output=True, timeout=1800)
        elapsed = time.monotonic() - started
    output = completed.stdout + completed.stderr
    if completed.returncode:
        raise V4RuntimeError(output[-4000:])
    import re
    match = re.search(r"wallClockSec=([0-9.]+)", output)
    latency = float(match.group(1)) if match else elapsed
    return {
        "schemaVersion": 4, "modelVersion": "v4", "status": "benchmarked", "pass": latency <= 5.0,
        "slug": row["slug"], "durationSec": 3600.0, "windows": len(payload["windows"]),
        "latencySecPer60Min": latency, "limitSecPer60Min": 5.0, "rawOutput": output[-4000:],
    }


def release(
    project_root: str | Path = ".",
    *, checkpoint: str | Path = "models/minilm-v4",
    artifact: str | Path = "models/minilm-v4/AdClassifier.mlpackage",
    parity_report: str | Path = "reports/020-v4-parity.json",
    benchmark_report: str | Path = "reports/021-v4-benchmark.json",
    evaluation_report: str | Path = "reports/022-final-eval-v4.json",
    output: str | Path = "releases/adclassifier-v4",
) -> dict[str, Any]:
    root = Path(project_root).resolve()
    checkpoint_path = _resolve(root, checkpoint)
    artifact_path = _resolve(root, artifact)
    parity_value = _read(_resolve(root, parity_report))
    benchmark_value = _read(_resolve(root, benchmark_report))
    evaluation_value = _read(_resolve(root, evaluation_report))
    training = _read(checkpoint_path / "training.json")
    if not parity_value.get("pass") or not benchmark_value.get("pass"):
        raise V4RuntimeError("V4 engineering release requires green parity and latency")
    if training.get("modelVersion") != "v4" or training.get("curatedVideosUsed") != 66:
        raise V4RuntimeError("V4 release requires the complete clean-room checkpoint")
    if evaluation_value.get("status") != "measured" or not evaluation_value.get("qualityValidated"):
        raise V4RuntimeError("V4 release requires the shared frozen-benchmark measurement")
    if directory_size(artifact_path) > 60 * 1024 * 1024:
        raise V4RuntimeError("V4 Core ML artifact exceeds 60 MiB")
    destination = _resolve(root, output)
    if destination.exists():
        raise V4RuntimeError(f"release destination already exists: {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = Path(tempfile.mkdtemp(prefix="adclassifier-v4-", dir=destination.parent))
    try:
        shutil.copytree(artifact_path, temporary / "AdClassifier.mlpackage")
        tokenizer_dir = temporary / "tokenizer"
        tokenizer_dir.mkdir()
        for name in ("tokenizer.json", "tokenizer_config.json", "special_tokens_map.json", "vocab.txt"):
            if (checkpoint_path / name).is_file():
                shutil.copy2(checkpoint_path / name, tokenizer_dir / name)
        shutil.copy2(checkpoint_path / "training.json", temporary / "training.json")
        shutil.copy2(_resolve(root, parity_report), temporary / "parity.json")
        shutil.copy2(_resolve(root, benchmark_report), temporary / "benchmark.json")
        shutil.copy2(_resolve(root, evaluation_report), temporary / "evaluation.json")
        calibration = {
            "schemaVersion": 4,
            "calibration": {"method": "isotonic", "knots": [[0.0, 0.0], [1.0, 1.0]]},
            "reason": "no untouched calibration partition",
            "ece": None,
            "qualityValidated": False,
        }
        (temporary / "calibration.json").write_text(json.dumps(calibration, indent=2) + "\n")
        (temporary / "INTEGRATION.md").write_text(
            "# AdClassifier v4 integration\n\n"
            "Use the bundled tokenizer to build fixed 512-token windows with a 256-token stride. "
            "The model emits two logits per token; softmax class 1 is the ad probability. Average "
            "attended token probabilities back to exactly one probability per transcript line. "
            "Thresholding and segment decoding remain external to the model.\n\n"
            "`calibration.json` intentionally contains an identity mapping: every curated episode "
            "was used for training, so fitting a calibrator would not be untouched evidence. "
            "`engineeringReady=true` confirms artifact integrity, Core ML parity, and device latency. "
            "Held-out quality and the ship-gate result are recorded separately in `evaluation.json` "
            "and `config.json`.\n",
            encoding="utf-8",
        )
        config = {
            "schemaVersion": 4, "modelVersion": "v4", "engineeringReady": True,
            "qualityValidated": True,
            "qualityGatePassed": bool(evaluation_value.get("qualityGatePassed")),
            "qualityCaveat": "quality uses the zero-overlap frozen V2/V3 benchmark; the 66-video V4 corpus itself is all training",
            "trainingData": "only data/source-lists/v4-curated-youtube.txt YouTube captions and SponsorBlock sponsor ranges",
            "previousCorpusRowsUsed": 0, "windowTokens": 512, "strideTokens": 256,
            "artifactSha256": tree_sha256(artifact_path), "artifactBytes": directory_size(artifact_path),
            "parity": parity_value["summary"], "benchmark": benchmark_value,
            "evaluation": evaluation_value.get("comparison"),
            "lineProbabilityContract": "one probability in [0,1] per transcript line; decoder external",
        }
        (temporary / "config.json").write_text(json.dumps(config, indent=2, sort_keys=True) + "\n")
        manifest = {item.name: tree_sha256(item) for item in sorted(temporary.iterdir())}
        (temporary / "MANIFEST.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
        temporary.rename(destination)
    except Exception:
        shutil.rmtree(temporary, ignore_errors=True)
        raise
    return {"status": "released", "path": str(destination), **config, "bundleBytes": directory_size(destination)}


def validate_release(
    project_root: str | Path = ".",
    *,
    release_path: str | Path = "releases/adclassifier-v4",
) -> dict[str, Any]:
    root = Path(project_root).resolve()
    destination = _resolve(root, release_path)
    config = _read(destination / "config.json")
    manifest = _read(destination / "MANIFEST.json")
    if config.get("modelVersion") != "v4" or not config.get("engineeringReady"):
        raise V4RuntimeError("release config is not an engineering-ready V4 bundle")
    required = {
        "AdClassifier.mlpackage", "tokenizer", "training.json", "parity.json",
        "benchmark.json", "evaluation.json", "calibration.json", "INTEGRATION.md", "config.json",
    }
    if set(manifest) != required:
        raise V4RuntimeError(f"release manifest entries differ: expected {sorted(required)}")
    mismatches = {
        name: {"recorded": digest, "actual": tree_sha256(destination / name)}
        for name, digest in manifest.items()
        if not (destination / name).exists() or tree_sha256(destination / name) != digest
    }
    if mismatches:
        raise V4RuntimeError(f"release integrity mismatch: {mismatches}")
    artifact = destination / "AdClassifier.mlpackage"
    if tree_sha256(artifact) != config.get("artifactSha256"):
        raise V4RuntimeError("release artifact hash differs from config.json")
    if directory_size(artifact) != int(config.get("artifactBytes", -1)):
        raise V4RuntimeError("release artifact byte count differs from config.json")
    return {
        "status": "valid", "modelVersion": "v4", "path": str(destination),
        "bundleBytes": directory_size(destination), "filesVerified": len(manifest),
        "engineeringReady": True, "qualityValidated": bool(config.get("qualityValidated")),
        "qualityGatePassed": bool(config.get("qualityGatePassed")),
    }


def _write(root: Path, path: str | Path, payload: Mapping[str, Any]) -> None:
    destination = _resolve(root, path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n")
    write_sidecar(destination, root, {"modelVersion": "v4"})


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    for name in ("parity", "benchmark", "release", "validate-release"):
        child = subparsers.add_parser(name)
        child.add_argument("--project-root", default=".")
        child.add_argument("--checkpoint", default="models/minilm-v4")
        child.add_argument("--artifact", default="models/minilm-v4/AdClassifier.mlpackage")
        child.add_argument("--output")
    args = parser.parse_args(argv)
    root = Path(args.project_root).resolve()
    if args.command == "parity":
        result = parity(root, checkpoint=args.checkpoint, artifact=args.artifact)
        _write(root, args.output or "reports/020-v4-parity.json", result)
    elif args.command == "benchmark":
        result = benchmark(root, artifact=args.artifact, tokenizer=args.checkpoint)
        _write(root, args.output or "reports/021-v4-benchmark.json", result)
    elif args.command == "release":
        result = release(root, checkpoint=args.checkpoint, artifact=args.artifact,
                         output=args.output or "releases/adclassifier-v4")
    else:
        result = validate_release(root, release_path=args.output or "releases/adclassifier-v4")
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
