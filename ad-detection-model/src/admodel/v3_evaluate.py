"""Compatibility CLI façade for the split frozen V3 evaluator."""
from .v3_evaluate_cli import build_parser, main, run_b0, run_final
from .v3_evaluate_metrics import DEFAULT_GATE, _hard_negative_metrics, _metadata, evaluate_curve, evaluate_operating_point, gate_verdict
from .v3_evaluate_receipts import claim_one_shot
from .v3_evaluate_validation import SCHEMA_VERSION, FrozenManifest, OneShotViolation, PredictionArtifact, PredictionEpisode, V3EvaluationError, canonical_json_sha256, load_frozen_manifest, load_gold, load_prediction_artifact, manifest_content_sha256, threshold_key

if __name__ == "__main__":
    raise SystemExit(main())
