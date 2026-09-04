from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import os
import sys
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from .v3_evaluate_metrics import (
    _hard_negative_metrics, _metadata, evaluate_curve, evaluate_operating_point, gate_verdict,
)
from .v3_evaluate_receipts import (
    _canonical_receipt, _verify_frozen_gold, _verify_report_integrity,
    _write_json_once, _write_report_once, claim_one_shot,
)
from .v3_evaluate_validation import (
    SCHEMA_VERSION, FrozenManifest, PredictionArtifact, V3EvaluationError, load_frozen_manifest,
    load_gold, load_prediction_artifact, threshold_key,
)

def _report_inputs(manifest: FrozenManifest, artifact: PredictionArtifact, stage: str) -> dict[str, Any]:
    return {
        "stage": stage,
        "manifestSha256": manifest.content_sha256,
        "decoder": {
            "version": artifact.decoder_version,
            "policySha256": artifact.decoder_policy_sha256,
        },
        "modelVersion": artifact.model_version,
        "calibrationSha256": artifact.calibration_sha256,
        "predictionArtifact": str(artifact.path),
    }


def run_b0(
    *,
    manifest_path: str | os.PathLike[str],
    predictions_path: str | os.PathLike[str],
    gold_path: str | os.PathLike[str],
    policy_sha256: str,
    calibration_sha256: str | None = None,
    output_path: str | os.PathLike[str],
    receipt_path: str | os.PathLike[str],
    threshold: float | None = None,
    reliability_bins: int = 10,
    curve_thresholds: Sequence[float] | None = None,
    latency_seconds: float | None = None,
    bundle_bytes: int | None = None,
) -> dict[str, Any]:
    """Measure B0 using v2 emissions decoded by the frozen engine policy."""

    manifest = load_frozen_manifest(manifest_path)
    _verify_frozen_gold(manifest, gold_path)
    metadata, durations = _metadata(manifest, "test")
    artifact = load_prediction_artifact(
        predictions_path,
        manifest_sha256=manifest.content_sha256,
        policy_sha256=policy_sha256,
        calibration_sha256=calibration_sha256,
        required_slugs=metadata,
        durations=durations,
        require_decoded=True,
        expected_model_version="v2",
    )
    gold = load_gold(gold_path, slugs=metadata)
    receipt = _canonical_receipt(manifest, "b0")
    claim_one_shot(receipt, manifest_sha256=manifest.content_sha256, stage="b0")
    operating = evaluate_operating_point(
        manifest,
        artifact,
        partition="test",
        gold_by_slug=gold,
        threshold=threshold,
        reliability_bins=reliability_bins,
    )
    curve = evaluate_curve(
        manifest,
        artifact,
        partition="test",
        gold_by_slug=gold,
        thresholds=curve_thresholds,
    )
    hard_negative = _hard_negative_metrics(manifest, artifact, threshold)
    payload = {
        "schemaVersion": SCHEMA_VERSION,
        "status": "measured",
        "inputs": _report_inputs(manifest, artifact, "B0"),
        "test": operating,
        "curve": curve,
        "hardNegative": hard_negative,
        "latencySeconds60Min": latency_seconds,
        "bundleBytes": bundle_bytes,
        "protocol": {
            "decoderPolicyIndependent": True,
            "decoderOutputRequired": True,
            "testReceipt": str(receipt.resolve()),
        },
    }
    _write_report_once(Path(output_path).resolve(), payload)
    return payload


def run_final(
    *,
    manifest_path: str | os.PathLike[str],
    predictions_path: str | os.PathLike[str],
    gold_path: str | os.PathLike[str],
    b0_path: str | os.PathLike[str],
    policy_sha256: str,
    calibration_sha256: str | None = None,
    output_path: str | os.PathLike[str],
    receipt_path: str | os.PathLike[str],
    threshold: float | None = None,
    reliability_bins: int = 10,
    curve_thresholds: Sequence[float] | None = None,
    latency_seconds: float | None = None,
    bundle_bytes: int | None = None,
    gate: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    """Score V3 once and compare it with a previously measured B0."""

    manifest = load_frozen_manifest(manifest_path)
    _verify_frozen_gold(manifest, gold_path)
    _verify_report_integrity(Path(b0_path).resolve())
    try:
        b0 = json.loads(Path(b0_path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3EvaluationError(f"could not read B0 report {b0_path}") from exc
    if not isinstance(b0, Mapping) or b0.get("status") != "measured":
        raise V3EvaluationError("B0 report is absent or not measured")
    b0_inputs = b0.get("inputs")
    if (
        not isinstance(b0_inputs, Mapping)
        or str(b0_inputs.get("manifestSha256", "")).casefold() != manifest.content_sha256
    ):
        raise V3EvaluationError("B0 was measured against a different frozen manifest")
    b0_decoder = b0_inputs.get("decoder")
    if (
        not isinstance(b0_decoder, Mapping)
        or str(b0_decoder.get("policySha256", "")).casefold() != str(policy_sha256).casefold()
    ):
        raise V3EvaluationError("B0 was measured with a different decoder policy")
    metadata, durations = _metadata(manifest, "test")
    artifact = load_prediction_artifact(
        predictions_path,
        manifest_sha256=manifest.content_sha256,
        policy_sha256=policy_sha256,
        calibration_sha256=calibration_sha256,
        required_slugs=metadata,
        durations=durations,
        require_decoded=True,
        expected_model_version="v3",
    )
    if str(b0_decoder.get("version", "")) != artifact.decoder_version:
        raise V3EvaluationError("B0 and final use different frozen decoder versions")
    gold = load_gold(gold_path, slugs=metadata)
    receipt = _canonical_receipt(manifest, "final")
    claim_one_shot(receipt, manifest_sha256=manifest.content_sha256, stage="final")
    operating = evaluate_operating_point(
        manifest,
        artifact,
        partition="test",
        gold_by_slug=gold,
        threshold=threshold,
        reliability_bins=reliability_bins,
    )
    curve = evaluate_curve(
        manifest,
        artifact,
        partition="test",
        gold_by_slug=gold,
        thresholds=curve_thresholds,
    )
    hard_negative = _hard_negative_metrics(manifest, artifact, threshold)
    candidate_score = operating["score"]
    baseline_score = ((b0.get("test") or {}).get("score") if isinstance(b0.get("test"), Mapping) else None)
    if not isinstance(baseline_score, Mapping):
        raise V3EvaluationError("B0 report has no test score")
    gate_result = gate_verdict(
        baseline_score,
        {**candidate_score, "lineCalibration": operating.get("lineCalibration"), "sub60": operating.get("sub60")},
        gate=gate,
        hard_negative=hard_negative,
        latency_seconds=latency_seconds,
        bundle_bytes=bundle_bytes,
    )
    payload = {
        "schemaVersion": SCHEMA_VERSION,
        "status": "measured",
        "inputs": _report_inputs(manifest, artifact, "final"),
        "test": operating,
        "curve": curve,
        "hardNegative": hard_negative,
        "b0": {
            "report": str(Path(b0_path).resolve()),
            "adRecall": baseline_score.get("adRecall"),
        },
        "latencySeconds60Min": latency_seconds,
        "bundleBytes": bundle_bytes,
        "gate": gate_result,
        "protocol": {
            "decoderPolicyIndependent": True,
            "decoderOutputRequired": True,
            "testReceipt": str(receipt.resolve()),
        },
    }
    _write_report_once(Path(output_path).resolve(), payload)
    return payload


def _parse_thresholds(value: str | None) -> list[float] | None:
    if not value:
        return None
    try:
        result = [float(piece.strip()) for piece in value.split(",") if piece.strip()]
    except ValueError as exc:
        raise V3EvaluationError("thresholds must be comma-separated numbers") from exc
    if not result:
        raise V3EvaluationError("threshold list cannot be empty")
    for item in result:
        threshold_key(item)
    return result


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    verify = sub.add_parser("verify-manifest", help="verify a frozen manifest and print its hash")
    verify.add_argument("--manifest", required=True)

    def add_common(command: argparse.ArgumentParser) -> None:
        command.add_argument("--manifest", required=True)
        command.add_argument("--predictions", required=True)
        command.add_argument("--gold", required=True)
        command.add_argument("--policy-sha256", required=True)
        command.add_argument("--calibration-sha256")
        command.add_argument("--output", required=True)
        command.add_argument("--receipt", required=True)
        command.add_argument("--threshold", type=float)
        command.add_argument("--curve-thresholds", help="pre-registered comma-separated decoder curve thresholds")
        command.add_argument("--reliability-bins", type=int, default=10)
        command.add_argument("--latency-seconds", type=float)
        command.add_argument("--bundle-bytes", type=int)

    b0 = sub.add_parser("b0", help="measure v2 emissions through the frozen decoder")
    add_common(b0)
    final = sub.add_parser("final", help="one-shot V3 test evaluation and nine-criterion gate")
    add_common(final)
    final.add_argument("--b0", required=True)

    score = sub.add_parser("score", help="development score; consumes external decoder outputs only")
    score.add_argument("--manifest", required=True)
    score.add_argument("--predictions", required=True)
    score.add_argument("--gold", required=True)
    score.add_argument("--policy-sha256", required=True)
    score.add_argument("--calibration-sha256")
    score.add_argument("--partition", default="dev")
    score.add_argument("--threshold", type=float)
    score.add_argument("--curve-thresholds")
    score.add_argument("--reliability-bins", type=int, default=10)
    score.add_argument("--output")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        if args.command == "verify-manifest":
            manifest = load_frozen_manifest(args.manifest)
            print(json.dumps({"manifest": str(manifest.path), "contentSha256": manifest.content_sha256}, sort_keys=True))
            return 0
        manifest = load_frozen_manifest(args.manifest)
        metadata, durations = _metadata(manifest, args.partition if args.command == "score" else "test")
        artifact = load_prediction_artifact(
            args.predictions,
            manifest_sha256=manifest.content_sha256,
            policy_sha256=args.policy_sha256,
            calibration_sha256=args.calibration_sha256,
            required_slugs=metadata,
            durations=durations,
            require_decoded=True,
        )
        thresholds = _parse_thresholds(getattr(args, "curve_thresholds", None))
        if args.command == "score":
            gold = load_gold(args.gold, slugs=metadata)
            operating = evaluate_operating_point(
                manifest, artifact, partition=args.partition, gold_by_slug=gold,
                threshold=args.threshold, reliability_bins=args.reliability_bins,
            )
            curve = evaluate_curve(
                manifest, artifact, partition=args.partition, gold_by_slug=gold,
                thresholds=thresholds,
            )
            payload = {"schemaVersion": SCHEMA_VERSION, "status": "development", "test": operating, "curve": curve}
            if args.output:
                _write_json_once(Path(args.output).resolve(), payload)
            else:
                print(json.dumps(payload, indent=2, sort_keys=True))
            return 0
        if args.command == "b0":
            payload = run_b0(
                manifest_path=args.manifest, predictions_path=args.predictions, gold_path=args.gold,
                policy_sha256=args.policy_sha256, calibration_sha256=args.calibration_sha256,
                output_path=args.output, receipt_path=args.receipt,
                threshold=args.threshold, reliability_bins=args.reliability_bins, curve_thresholds=thresholds,
                latency_seconds=args.latency_seconds, bundle_bytes=args.bundle_bytes,
            )
            print(json.dumps({"status": payload["status"], "output": str(Path(args.output).resolve())}, sort_keys=True))
            return 0
        if args.command == "final":
            payload = run_final(
                manifest_path=args.manifest, predictions_path=args.predictions, gold_path=args.gold,
                b0_path=args.b0, policy_sha256=args.policy_sha256,
                calibration_sha256=args.calibration_sha256,
                output_path=args.output, receipt_path=args.receipt,
                threshold=args.threshold, reliability_bins=args.reliability_bins, curve_thresholds=thresholds,
                latency_seconds=args.latency_seconds, bundle_bytes=args.bundle_bytes,
            )
            print(json.dumps({"status": payload["gate"]["status"], "output": str(Path(args.output).resolve())}, sort_keys=True))
            return 0 if payload["gate"]["status"] == "pass" else 1
        raise V3EvaluationError(f"unknown command {args.command}")
    except (V3EvaluationError, MetricError) as exc:
        print(f"v3 evaluation error: {exc}", file=sys.stderr)
        return 2
