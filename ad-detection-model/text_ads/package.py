"""Stage a content-addressed, unqualified ModernBERT candidate for Swift parity."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil

from . import BACKBONE_REVISION


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def swift_resource_sha256(path: Path) -> str:
    """Match AdModelReleaseLayout.contentSHA256 for directory resources."""
    if path.is_file():
        return sha256(path)
    digest = hashlib.sha256()
    for file in sorted(p for p in path.rglob("*") if p.is_file()):
        relative = "/" + file.relative_to(path).as_posix()
        digest.update(relative.encode("utf-8"))
        digest.update(b"\0")
        with file.open("rb") as source:
            for block in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(block)
        digest.update(b"\0")
    return digest.hexdigest()


def artifact_digest(manifest: dict) -> str:
    fields = [manifest["schemaVersion"], manifest["artifactID"], manifest["runtime"],
              manifest["model"]["path"], manifest["model"]["sha256"],
              manifest["tokenizer"]["path"], manifest["tokenizer"]["sha256"],
              manifest["configuration"]["path"], manifest["configuration"]["sha256"],
              manifest["maxSequenceLength"]]
    return hashlib.sha256(b"\0".join(str(value).encode() for value in fields) + b"\0").hexdigest()


# FP16 cannot match PyTorch logits to FP32's tolerance (the timing-v1 export
# measured a 0.020 mean error), so it is held to decoded-span agreement with
# the FP32 export on development roles instead.
FP16_LOGIT_TOLERANCE = {"max": 0.1, "mean": 0.05}


def check_fp16_comparison(comparison: dict) -> None:
    """Development-role FP16 vs FP32 decoded spans: no more skipped content,
    no less ad time found, beyond rounding."""
    fp32, fp16 = comparison.get("fp32") or {}, comparison.get("fp16") or {}
    if comparison.get("episodes", 0) < 50:
        raise ValueError("FP16 comparison covers too few development episodes")
    if (fp16["content_loss_fraction"] > fp32["content_loss_fraction"] * 1.05 + 1e-4
            or fp16["ad_time_recall"] < fp32["ad_time_recall"] - 0.005):
        raise ValueError("FP16 decoded spans are worse than FP32 on development roles")


def package(*, checkpoint: Path, model_package: Path, export_receipt: Path,
            calibration: Path, training_config: Path, destination: Path,
            policy: Path, fp16_comparison: Path | None = None) -> dict:
    checkpoint, model_package, export_receipt, calibration, training_config, destination, policy = (
        Path(path) for path in (checkpoint, model_package, export_receipt,
                                calibration, training_config, destination, policy))
    if destination.exists():
        raise FileExistsError(destination)
    if not all(path.exists() for path in (checkpoint, model_package, export_receipt,
                                          calibration, training_config, policy)):
        raise FileNotFoundError("candidate input missing")
    training = json.loads(training_config.read_text())
    calibrated = json.loads(calibration.read_text())
    exported = json.loads(export_receipt.read_text())
    precision = exported.get("precision", "float32")
    tolerance = FP16_LOGIT_TOLERANCE if precision == "float16" else {"max": 0.02, "mean": 0.005}
    if (exported.get("kind") != "modernbert-coreml-export" or exported.get("smoke_only") or
            exported.get("checkpoint_sha256") != sha256(checkpoint) or
            exported.get("sequence_length") != training["max_length"] or
            exported.get("max_absolute_error", float("inf")) > tolerance["max"] or
            exported.get("mean_absolute_error", float("inf")) > tolerance["mean"]):
        raise ValueError("export does not satisfy frozen-checkpoint parity")
    if precision == "float16":
        if fp16_comparison is None:
            raise ValueError("FP16 export needs a development span comparison")
        check_fp16_comparison(json.loads(Path(fp16_comparison).read_text()))
    for relative, checksum in exported["files"].items():
        path = model_package / relative
        if not path.is_file() or sha256(path) != checksum:
            raise ValueError(f"export resource changed: {relative}")
    if calibrated.get("stage") != "calibration":
        raise ValueError("development calibration missing")
    if calibrated.get("checkpoint_sha256") != sha256(checkpoint):
        raise ValueError("calibration/checkpoint mismatch")
    decoder = dict(calibrated["selected"]["config"])
    prior = calibrated.get("duration_prior")
    if not isinstance(prior, dict) or prior.get("count", 0) <= 0:
        raise ValueError("training-only duration prior missing")
    if training["max_length"] < 3 or training["overlap"] >= training["max_length"] - 2:
        raise ValueError("invalid frozen training window")
    from .model import TIMED_SCHEMA, checkpoint_schema
    schema = checkpoint_schema(checkpoint)
    if exported.get("schema", "modernbert-text-v1") != schema:
        raise ValueError("export architecture differs from checkpoint")
    if schema == TIMED_SCHEMA:
        from . import time_features
        if exported.get("time_features") != {"schema": time_features.SCHEMA,
                                              "digest": time_features.DIGEST,
                                              "count": time_features.COUNT}:
            raise ValueError("export timing schema differs from this source")
    from .model import cached_backbone_path
    source = cached_backbone_path()
    destination.mkdir(parents=True, exist_ok=False)
    shutil.copytree(model_package, destination / "model.mlpackage")
    shutil.copy2(source / "tokenizer.json", destination / "tokenizer.json")
    shutil.copy2(policy, destination / "engine-policy.json")
    decoder["mode"] = "semi_markov"
    runtime = {"schemaVersion": 1, "pretrainedRevision": BACKBONE_REVISION,
               "maxSequenceLength": training["max_length"],
               "overlapTokens": training["overlap"],
               "calibrationTemperature": decoder["temperature"],
               "calibrated": True, "decoder": decoder, "durationPrior": prior}
    if schema == TIMED_SCHEMA:
        # Schema 2 = the Core ML model takes a third time_features [1,T,5] input.
        runtime["schemaVersion"] = 2
        runtime["timeFeatures"] = exported["time_features"]
    (destination / "config.json").write_text(json.dumps(runtime, indent=2, sort_keys=True) + "\n")
    identity = sha256(checkpoint)[:20] + ("-fp16" if precision == "float16" else "")
    manifest = {"schemaVersion": 1, "artifactID": "modernbert-" + identity,
                "runtime": "modernbert", "maxSequenceLength": training["max_length"],
                "model": {"path": "model.mlpackage",
                          "sha256": swift_resource_sha256(destination / "model.mlpackage")},
                "tokenizer": {"path": "tokenizer.json",
                              "sha256": sha256(destination / "tokenizer.json")},
                "configuration": {"path": "config.json",
                                  "sha256": sha256(destination / "config.json")}}
    manifest["qualification"] = {"qualified": False,
                                 "evaluationID": "candidate-" + identity,
                                 "artifactDigest": artifact_digest(manifest)}
    (destination / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    return {"destination": str(destination), "artifact_digest": manifest["qualification"]["artifactDigest"],
            "checkpoint_sha256": sha256(checkpoint), "model_resource_sha256": manifest["model"]["sha256"],
            "qualification": "candidate_only", "runtime_config_sha256": manifest["configuration"]["sha256"]}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--checkpoint", type=Path, required=True)
    parser.add_argument("--model-package", type=Path, required=True)
    parser.add_argument("--export-receipt", type=Path, required=True)
    parser.add_argument("--calibration", type=Path, required=True)
    parser.add_argument("--training-config", type=Path, required=True)
    parser.add_argument("--destination", type=Path, required=True)
    # The app no longer ships engine-policy.json; the ModernBERT-era file is
    # under the archive/modernbert-and-fm-chapters tag.
    parser.add_argument("--policy", type=Path, required=True)
    parser.add_argument("--fp16-comparison", type=Path,
                        help="development FP16 vs FP32 decoded-span comparison (FP16 exports)")
    args = parser.parse_args()
    print(json.dumps(package(checkpoint=args.checkpoint, model_package=args.model_package,
                             fp16_comparison=args.fp16_comparison,
                             export_receipt=args.export_receipt,
                             calibration=args.calibration,
                             training_config=args.training_config,
                             destination=args.destination, policy=args.policy),
                     indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
