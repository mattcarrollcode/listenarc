"""Assemble an AdClassifier v2 bundle only after the W7 gates pass."""

from __future__ import annotations

import argparse
import json
import sys
import shutil
from pathlib import Path
from typing import Any

from .provenance import file_sha256, git_sha, manifest_hash, write_sidecar
from .release import copy_artifact, directory_size
from .schema import read_transcript
from .v2 import project_root, read_episode_manifest, resolve_path


INTEGRATION = """# AdClassifier v2 integration

AdClassifier v2 is a fixed-shape token classifier used as a recall layer.
Read lines in order, prepend `\\n` before tokenization, pack whole lines into
the configured windows, average token probabilities per line and across
windows, decode model blocks at the selected threshold, and union them with
the lexical detector. The model must never shrink or veto a lexical block.

The bundled sample is a model-originated acceptance fixture: its expected JSON
contains at least one block whose category is `model`.
"""


def _copy_tokenizer(checkpoint: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    for source in checkpoint.glob("*"):
        if source.name.startswith("tokenizer") or source.name in {"config.json", "special_tokens_map.json", "vocab.txt"}:
            if source.is_file():
                shutil.copy2(source, destination / source.name)
    nested = checkpoint / "tokenizer"
    if nested.is_dir():
        for source in nested.glob("*"):
            if source.is_file():
                shutil.copy2(source, destination / source.name)


def _sample_from_eval(root: Path, eval_payload: dict[str, Any], release: Path) -> dict[str, Any]:
    chosen = eval_payload.get("chosen") or {}
    model_blocks = chosen.get("modelBlocks", {})
    sample_slug = next((slug for slug, blocks in model_blocks.items() if blocks), None)
    if sample_slug is None:
        raise RuntimeError("W7 release requires a model-originated block in the evaluation sample")
    rows = {str(row["slug"]): row for row in read_episode_manifest(root)}
    row = rows.get(sample_slug)
    if row is None:
        raise RuntimeError(f"evaluation sample slug {sample_slug} is absent from the episode manifest")
    transcript_path = resolve_path(root, str(row["transcript"]))
    transcript = read_transcript(transcript_path, sample_slug)
    sample_path = release / "sample" / f"{sample_slug}.segments.jsonl"
    sample_path.parent.mkdir(parents=True, exist_ok=True)
    # Preserve the source shape expected by the v1 contract while keeping the
    # benchmark checkout read-only.
    if transcript_path.suffix == ".jsonl":
        shutil.copy2(transcript_path, sample_path)
    else:
        with sample_path.open("w", encoding="utf-8") as handle:
            for line in transcript.lines:
                handle.write(json.dumps({
                    "index": line.index, "start": line.start, "end": line.end, "text": line.text,
                }, ensure_ascii=False) + "\n")
    expected = {
        "slug": sample_slug,
        "blocks": chosen.get("fusedBlocks", {}).get(sample_slug, []),
        "modelBlocks": model_blocks.get(sample_slug, []),
    }
    if not any(str(block.get("category", "")) == "model" for block in expected["modelBlocks"]):
        raise RuntimeError("W7 release sample has no model-originated block")
    (release / "sample" / "expected.json").write_text(json.dumps(expected, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return {"slug": sample_slug, "transcript": str(sample_path), "expected": expected}


def assemble(
    root: Path,
    *,
    artifact: str,
    checkpoint: str,
    evaluation: str = "reports/015-final-eval-v2.json",
    output: str = "releases/adclassifier-v2",
    benchmark: str | None = None,
    parity: str | None = None,
    experimental: bool = False,
) -> Path:
    eval_path = resolve_path(root, evaluation)
    payload = json.loads(eval_path.read_text(encoding="utf-8"))
    failed = sorted(name for name, passed in payload.get("criteria", {}).items() if not passed)
    if not payload.get("pass") and not experimental:
        raise RuntimeError("W7 release blocked: reports/015-final-eval-v2.json is not a PASS")
    if not payload.get("pass"):
        # An ungated bundle exists so the model can be exercised by hand. It is
        # stamped as such in config.json and carries the criteria it failed, so
        # nothing downstream can mistake it for a release that earned its place.
        print(
            "WARNING: assembling an EXPERIMENTAL bundle; the W7 gate did not pass. "
            f"Failed criteria: {', '.join(failed) or 'unknown'}",
            file=sys.stderr,
        )
    chosen = payload.get("chosen") or {}
    threshold = chosen.get("threshold")
    if threshold is None:
        raise RuntimeError("W7 release blocked: no selected threshold")
    artifact_path = resolve_path(root, artifact)
    checkpoint_path = resolve_path(root, checkpoint)
    if not artifact_path.exists():
        raise FileNotFoundError(artifact_path)
    if not checkpoint_path.exists():
        raise FileNotFoundError(checkpoint_path)
    release = resolve_path(root, output)
    release.mkdir(parents=True, exist_ok=True)
    artifact_info = copy_artifact(artifact_path, release / "AdClassifier.mlpackage")
    _copy_tokenizer(checkpoint_path, release / "tokenizer")
    benchmark_payload = json.loads(resolve_path(root, benchmark).read_text(encoding="utf-8")) if benchmark else {}
    parity_payload = json.loads(resolve_path(root, parity).read_text(encoding="utf-8")) if parity else {}
    metrics = {
        "novelBlockRecall": chosen.get("novelBlockRecall"),
        "falseAlarmBlocksDev": chosen.get("falseAlarmBlocks"),
        "contentPreservationRateDev": chosen.get("contentPreservationRate"),
        "gold": payload.get("safetyRegression", {}).get("fused", {}),
        "criteria": payload.get("criteria", {}),
        "coremlBenchmark": benchmark_payload,
        "coremlParity": parity_payload,
        "coremlArtifactBytes": artifact_info["artifactBytes"],
    }
    config = {
        "schemaVersion": 2,
        "modelVersion": "v2",
        "experimental": not payload.get("pass", False),
        "gatePassed": bool(payload.get("pass", False)),
        "failedCriteria": failed,
        "gitSha": git_sha(root),
        "base": "microsoft/MiniLM-L12-H384-uncased",
        "windowTokens": 512,
        "strideTokens": 256,
        "threshold": float(threshold),
        "mergeGapLines": 3,
        "minBlockSec": float(payload.get("minBlockSec", 8.0)),
        "fusion": "union-never-veto",
        "metrics": metrics,
        "trainedOnManifestSha": manifest_hash(root),
        "evaluationReport": str(eval_path),
    }
    (release / "config.json").write_text(json.dumps(config, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (release / "INTEGRATION.md").write_text(INTEGRATION, encoding="utf-8")
    sample = _sample_from_eval(root, payload, release)
    manifest = {
        "artifact": artifact_info,
        "configSha256": file_sha256(release / "config.json"),
        "release": str(release),
        "sample": sample,
    }
    if not artifact_info.get("committed", False):
        (release / "MANIFEST.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(release / "config.json", root, config, {"artifact": artifact_info})
    write_sidecar(release / "INTEGRATION.md", root, {"stage": "W7 release-v2", "configSha256": manifest["configSha256"]})
    write_sidecar(release / "sample" / "expected.json", root, {"stage": "W7 release-sample-v2", "configSha256": manifest["configSha256"]})
    write_sidecar(release / "sample" / f"{sample['slug']}.segments.jsonl", root, {"stage": "W7 release-sample-v2", "configSha256": manifest["configSha256"]})
    return release


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--artifact", required=True)
    parser.add_argument("--checkpoint", required=True)
    parser.add_argument("--evaluation", default="reports/015-final-eval-v2.json")
    parser.add_argument("--output", default="releases/adclassifier-v2")
    parser.add_argument("--benchmark")
    parser.add_argument("--parity")
    parser.add_argument(
        "--experimental",
        action="store_true",
        help="assemble even though the W7 gate failed; stamps the bundle as ungated",
    )
    args = parser.parse_args(argv)
    result = assemble(
        project_root(args.project_root),
        artifact=args.artifact,
        checkpoint=args.checkpoint,
        evaluation=args.evaluation,
        output=args.output,
        benchmark=args.benchmark,
        parity=args.parity,
        experimental=args.experimental,
    )
    print(result)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

