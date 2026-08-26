"""Assemble the versioned Core ML release bundle without touching the app."""

from __future__ import annotations

import argparse
import hashlib
import json
import shutil
from pathlib import Path
from typing import Any

from .provenance import file_sha256, git_sha, manifest_hash, write_sidecar
from .schema import read_gold_ads, write_json


INTEGRATION = """# AdClassifier v1 integration

The shipped classifier is a fixed-shape token classifier. The app must:

1. Read transcript lines in order as `{start, end, text}`.
2. Prepend `\\n` to each line before tokenization.
3. Pack whole lines into `windowTokens` tokens, reserve two special-token
   positions, and start the next window at `strideTokens` snapped to a line.
4. Run Core ML once per window and compute `softmax(logits)[ad]` per token.
5. Average token probabilities per line and then across windows. Mark lines at
   or above `threshold`; merge runs separated by at most `mergeGapLines`.
6. Drop model blocks shorter than `minBlockSec`.
7. Union the model blocks with the lexical detector's blocks. Merge overlap or
   gaps up to one second. Never subtract from a lexical block.

The bundled sample is the acceptance test: its expected JSON contains the
final fused block boundaries in seconds and line indices.
"""


def directory_size(path: Path) -> int:
    if path.is_file():
        return path.stat().st_size
    return sum(item.stat().st_size for item in path.rglob("*") if item.is_file())


def copy_artifact(source: Path, destination: Path) -> dict[str, Any]:
    size = directory_size(source)
    sha = file_sha256(source) if source.is_file() else hashlib.sha256(
        "".join(f"{item.relative_to(source)}:{file_sha256(item)}\n" for item in sorted(source.rglob("*")) if item.is_file()).encode()
    ).hexdigest()
    if size > 50 * 1024 * 1024:
        return {"artifactSha256": sha, "artifactBytes": size, "artifactLocalPath": str(source), "committed": False}
    if source.is_dir():
        shutil.copytree(source, destination, dirs_exist_ok=True)
    else:
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)
    return {"artifactSha256": sha, "artifactBytes": size, "artifactPath": str(destination), "committed": True}


def assemble(
    project_root: str | Path,
    *,
    artifact: str | Path,
    checkpoint: str | Path | None = None,
    threshold: float | None = None,
    output: str | Path | None = None,
) -> Path:
    root = Path(project_root).resolve()
    release = Path(output or root / "releases" / "adclassifier-v1")
    release.mkdir(parents=True, exist_ok=True)
    artifact_path = Path(artifact).resolve()
    if not artifact_path.exists():
        raise FileNotFoundError(artifact_path)
    artifact_info = copy_artifact(artifact_path, release / "AdClassifier.mlpackage")

    tokenizer_source = (Path(checkpoint) / "tokenizer.json") if checkpoint else None
    tokenizer_dest = release / "tokenizer"
    if checkpoint and Path(checkpoint).exists():
        tokenizer_dest.mkdir(parents=True, exist_ok=True)
        for source in Path(checkpoint).glob("*"):
            if source.name.startswith("tokenizer") or source.name in {"config.json", "special_tokens_map.json", "vocab.txt"}:
                if source.is_file():
                    shutil.copy2(source, tokenizer_dest / source.name)
    else:
        tokenizer_dest.mkdir(parents=True, exist_ok=True)

    metrics: dict[str, Any] = {}
    final_report = root / "reports" / "004-final-eval.json"
    if final_report.exists():
        try:
            metrics = json.loads(final_report.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            metrics = {}

    # W8 measurements are kept beside the final evaluation and copied into
    # the release config so the app team has one authoritative contract for
    # quality, artifact size, parity, and device latency.
    benchmark: dict[str, Any] = {}
    benchmark_report = root / "reports" / "005-coreml-benchmark.json"
    if benchmark_report.exists():
        try:
            benchmark = json.loads(benchmark_report.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            benchmark = {}
    parity: dict[str, Any] = {}
    parity_report = root / "reports" / "005-coreml-parity.json"
    if parity_report.exists():
        try:
            parity = json.loads(parity_report.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            parity = {}
    metrics = dict(metrics)
    metrics.update(
        {
            "coremlArtifactBytes": artifact_info["artifactBytes"],
            "coremlArtifactSizeMB": round(artifact_info["artifactBytes"] / (1024 * 1024), 3),
            "coremlLatencySecPer60Min": benchmark.get("latencySecPer60Min"),
            "coremlComputeUnits": benchmark.get("computeUnits"),
            "coremlParity": parity.get("status", "not-recorded"),
        }
    )
    selected_threshold = root / "models" / "selected-threshold.json"
    threshold_config: dict[str, Any] = {}
    if selected_threshold.exists():
        try:
            threshold_config = json.loads(selected_threshold.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            threshold_config = {}
    threshold_value = float(threshold if threshold is not None else threshold_config.get("threshold", 0.5))
    min_block_sec = float(threshold_config.get("minBlockSec", 8.0))

    base = "unknown"
    window_tokens = 1024
    stride_tokens = 512
    if checkpoint and (Path(checkpoint) / "config.json").exists():
        checkpoint_config = json.loads((Path(checkpoint) / "config.json").read_text(encoding="utf-8"))
        training_metadata = Path(checkpoint) / "training.json"
        if training_metadata.exists():
            try:
                base = str(json.loads(training_metadata.read_text(encoding="utf-8")).get("config", {}).get("base", base))
            except json.JSONDecodeError:
                base = str(checkpoint_config.get("_name_or_path", base))
        else:
            base = str(checkpoint_config.get("_name_or_path", base))
        if "minilm" in base.casefold() or "minilm" in str(checkpoint).casefold():
            window_tokens, stride_tokens = 512, 256
    config = {
        "schemaVersion": 1,
        "modelVersion": "v1",
        "gitSha": git_sha(root),
        "base": base,
        "windowTokens": window_tokens,
        "strideTokens": stride_tokens,
        "threshold": threshold_value,
        "mergeGapLines": 3,
        "minBlockSec": min_block_sec,
        "fusion": "union-never-veto",
        "metrics": metrics,
        "trainedOnManifestSha": manifest_hash(root),
        "promptSha": _prompt_sha(root),
    }
    (release / "config.json").write_text(json.dumps(config, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (release / "INTEGRATION.md").write_text(INTEGRATION, encoding="utf-8")
    sample = release / "sample"
    sample.mkdir(parents=True, exist_ok=True)
    source_transcript = root / "data" / "transcripts" / "indicator.segments.jsonl"
    sample_transcript = sample / "indicator.segments.jsonl"
    # The release sample is intentionally the one small self-contained data
    # fixture. The larger benchmark corpus remains outside the release and is
    # never copied from the read-only benchmarks checkout.
    if source_transcript.exists():
        if sample_transcript.is_symlink():
            sample_transcript.unlink()
        if not sample_transcript.exists():
            shutil.copy2(source_transcript, sample_transcript)
    expected = sample / "expected.json"
    if not expected.exists():
        predicted = (
            metrics.get("predictionBlocks", {}).get("fused", {}).get("indicator")
            if isinstance(metrics, dict)
            else None
        )
        if predicted is None:
            gold = read_gold_ads(root / "data" / "ground_truth" / "ads.json")["indicator"]
            predicted = [block.as_dict() for block in gold.blocks]
        expected.write_text(json.dumps({"blocks": predicted}, indent=2) + "\n", encoding="utf-8")
    manifest = {"artifact": artifact_info, "configSha256": file_sha256(release / "config.json"), "release": str(release)}
    if not artifact_info["committed"]:
        write_json(release / "MANIFEST.json", manifest)
    write_sidecar(release / "config.json", root, config, {"artifact": artifact_info})
    write_sidecar(release / "INTEGRATION.md", root, {"stage": "release", "configSha256": manifest["configSha256"]})
    if sample_transcript.exists():
        write_sidecar(sample_transcript, root, {"stage": "release-sample", "configSha256": manifest["configSha256"]})
    write_sidecar(expected, root, {"stage": "release-sample", "configSha256": manifest["configSha256"]})
    return release


def _prompt_sha(root: Path) -> str:
    path = root / "configs" / "label-prompt.txt"
    return file_sha256(path) if path.exists() else "missing"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--artifact", required=True)
    parser.add_argument("--checkpoint")
    parser.add_argument("--threshold", type=float)
    parser.add_argument("--output")
    args = parser.parse_args()
    print(assemble(args.project_root, artifact=args.artifact, checkpoint=args.checkpoint, threshold=args.threshold, output=args.output))


if __name__ == "__main__":
    main()
