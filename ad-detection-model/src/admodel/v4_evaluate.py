"""Score V4 on the exact frozen V2/V3 benchmark for an apples-to-apples result.

This benchmark is untouched by V4 training: the evaluator first proves that
none of the 66 curated V4 videos appears in any frozen V3 partition. The V4
recipe is fixed before this score is read, so the result is comparative final
evidence, not a source for model selection or calibration.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Mapping, Sequence

from .provenance import file_sha256, write_sidecar
from .v3_evaluate import (
    _hard_negative_metrics,
    _metadata,
    evaluate_curve,
    evaluate_operating_point,
    gate_verdict,
    load_frozen_manifest,
    load_gold,
    load_prediction_artifact,
)


class V4EvaluationError(RuntimeError):
    pass


def _read(path: Path) -> dict[str, Any]:
    payload = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(payload, Mapping):
        raise V4EvaluationError(f"{path} must contain a JSON object")
    return dict(payload)


def verify_no_benchmark_leakage(root: Path, manifest: Any) -> dict[str, int]:
    v4 = _read(root / "data/manifests/v4-episodes.json")
    v4_ids = {str(row["slug"]) for row in v4.get("rows", [])}
    overlaps: dict[str, int] = {}
    for partition in ("train", "dev", "calibration", "test", "hard_negative"):
        collision = v4_ids & set(manifest.slugs(partition))
        overlaps[partition] = len(collision)
        if collision:
            raise V4EvaluationError(
                f"V4 training overlaps frozen benchmark partition {partition}: {sorted(collision)}"
            )
    if len(v4_ids) != 66:
        raise V4EvaluationError("V4 evaluation requires all 66 curated training videos")
    return overlaps


def evaluate(
    project_root: str | Path = ".",
    *,
    predictions: str | Path = "data/generated/v3/v4-prediction-artifact.json",
    manifest_path: str | Path = "data/manifests/splits-v3.json",
    gold_path: str | Path = "data/manifests/v3-gold.json",
    b0_path: str | Path = "reports/017-b0-v3.json",
    v3_path: str | Path = "reports/018-final-eval-v3.json",
    policy_path: str | Path = "../app/ListenArc/Resources/AdModel/engine-policy.json",
    thresholds: Sequence[float] = (0.50, 0.60, 0.70, 0.80, 0.88, 0.92, 0.96, 0.98, 0.99),
    latency_seconds: float | None = None,
    bundle_bytes: int | None = None,
) -> dict[str, Any]:
    root = Path(project_root).resolve()
    manifest = load_frozen_manifest(root / manifest_path)
    overlaps = verify_no_benchmark_leakage(root, manifest)
    metadata, durations = _metadata(manifest, "test")
    artifact = load_prediction_artifact(
        root / predictions,
        manifest_sha256=manifest.content_sha256,
        policy_sha256=file_sha256(root / policy_path),
        calibration_sha256=None,
        required_slugs=metadata,
        durations=durations,
        require_decoded=True,
        expected_model_version="v4",
    )
    gold = load_gold(root / gold_path, slugs=metadata)
    operating = evaluate_operating_point(
        manifest, artifact, partition="test", gold_by_slug=gold, reliability_bins=10,
    )
    curve = evaluate_curve(
        manifest, artifact, partition="test", gold_by_slug=gold, thresholds=thresholds,
    )
    hard_negative = _hard_negative_metrics(manifest, artifact, None)
    b0 = _read(root / b0_path)
    v3 = _read(root / v3_path)
    b0_score = b0["test"]["score"]
    v3_score = v3["test"]["score"]
    candidate = operating["score"]
    gate = gate_verdict(
        b0_score,
        {**candidate, "lineCalibration": operating.get("lineCalibration"), "sub60": operating.get("sub60")},
        hard_negative=hard_negative,
        latency_seconds=latency_seconds,
        bundle_bytes=bundle_bytes,
    )

    def summary(score: Mapping[str, Any], negatives: Mapping[str, Any] | None) -> dict[str, Any]:
        return {
            "adRecall": score.get("adRecall"),
            "contentLoss": score.get("contentLoss"),
            "earlyContentSeconds": score.get("earlyContentSeconds"),
            "earlyStartRate": score.get("earlyStartRate"),
            "hardNegativeEpisodeFpr": negatives.get("episodeFpr") if negatives else None,
            "hardNegativeTimeFpr": negatives.get("timeFpr") if negatives else None,
        }

    v4_summary = summary(candidate, hard_negative)
    v3_summary = summary(v3_score, v3.get("hardNegative"))
    b0_summary = summary(b0_score, b0.get("hardNegative"))
    return {
        "schemaVersion": 4,
        "status": "measured",
        "modelVersion": "v4",
        "qualityValidated": True,
        "qualityGatePassed": bool(gate.get("pass")),
        "trainingBenchmarkOverlap": overlaps,
        "comparisonProtocol": "same frozen manifest, gold, production Swift decoder, policy, and metrics as V2 B0 and V3",
        "calibration": "identity; no previous data used for fitting",
        "test": operating,
        "curve": curve,
        "hardNegative": hard_negative,
        "gateAgainstV2": gate,
        "comparison": {
            "v2": b0_summary,
            "v3": v3_summary,
            "v4": v4_summary,
            "v4MinusV2": {
                key: (v4_summary[key] - b0_summary[key])
                for key in v4_summary if v4_summary[key] is not None and b0_summary[key] is not None
            },
            "v4MinusV3": {
                key: (v4_summary[key] - v3_summary[key])
                for key in v4_summary if v4_summary[key] is not None and v3_summary[key] is not None
            },
        },
        "inputs": {
            "manifestSha256": manifest.content_sha256,
            "predictionArtifact": str((root / predictions).resolve()),
            "policySha256": file_sha256(root / policy_path),
            "b0": str((root / b0_path).resolve()),
            "v3": str((root / v3_path).resolve()),
        },
    }


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--predictions", default="data/generated/v3/v4-prediction-artifact.json")
    parser.add_argument("--latency-seconds", type=float)
    parser.add_argument("--bundle-bytes", type=int)
    parser.add_argument("--output", default="reports/022-final-eval-v4.json")
    args = parser.parse_args(argv)
    root = Path(args.project_root).resolve()
    result = evaluate(
        root, predictions=args.predictions, latency_seconds=args.latency_seconds,
        bundle_bytes=args.bundle_bytes,
    )
    output = root / args.output
    output.parent.mkdir(parents=True, exist_ok=True)
    if output.exists():
        raise V4EvaluationError(f"refusing to overwrite V4 final evaluation: {output}")
    output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(output, root, {"modelVersion": "v4", "protocol": result["comparisonProtocol"]})
    print(json.dumps({"status": result["status"], "qualityGatePassed": result["qualityGatePassed"]}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

