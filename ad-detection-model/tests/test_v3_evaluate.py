from __future__ import annotations

import copy
import json
from pathlib import Path

import pytest

from admodel.v3_evaluate import (
    OneShotViolation,
    V3EvaluationError,
    canonical_json_sha256,
    claim_one_shot,
    gate_verdict,
    load_frozen_manifest,
    load_prediction_artifact,
    manifest_content_sha256,
    run_b0,
    run_final,
)


POLICY_SHA = "a" * 64


def _write_json(path: Path, payload: object) -> None:
    path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def _manifest() -> dict:
    payload = {
        "schemaVersion": 3,
        "status": "frozen",
        "name": "offline-fixture",
        "goldManifest": "gold.json",
        "goldSha256": canonical_json_sha256(_gold()),
        "test": [
            {
                "slug": "ep-a",
                "durationSec": 100,
                "lineCount": 4,
                "show": "Fixture Show",
                "source": "podcast",
            }
        ],
        "hard_negative": [
            {
                "slug": "clean-a",
                "durationSec": 50,
                "lineCount": 2,
                "show": "Clean Show",
                "source": "podcast",
            }
        ],
        "dev": [],
        "calibration": [],
        "train": [],
    }
    payload["contentSha256"] = manifest_content_sha256(payload)
    return payload


def _predictions(manifest: dict, *, include_decoder: bool = True, model_version: str = "v3") -> dict:
    episode = {
        "lineCount": 4,
        "lines": [
            {"index": 0, "startSec": 0, "endSec": 5, "probability": 0.0},
            {"index": 1, "startSec": 10, "endSec": 15, "probability": 0.95},
            {"index": 2, "startSec": 15, "endSec": 20, "probability": 0.95},
            {"index": 3, "startSec": 20, "endSec": 25, "probability": 0.0},
        ],
    }
    if include_decoder:
        episode["blocks"] = [{"startSec": 10, "endSec": 20}]
        episode["curves"] = {
            "0.5": [{"startSec": 10, "endSec": 20}],
            "0.9": [],
        }
    clean = {
        "lineCount": 2,
        "lines": [
            {"index": 0, "probability": 0.0},
            {"index": 1, "probability": 0.0},
        ],
    }
    if include_decoder:
        # Empty is intentionally explicit: it is a measured clean episode,
        # not omitted decoder output.
        clean["blocks"] = []
        clean["curves"] = {"0.5": []}
    return {
        "schemaVersion": 3,
        "modelVersion": model_version,
        "splitSha256": manifest["contentSha256"],
        "decoder": {"version": "engine-fixture-v1", "policySha256": POLICY_SHA},
        "calibrationSha256": "b" * 64,
        "episodes": {"ep-a": episode, "clean-a": clean},
    }


def _gold() -> dict:
    return {
        "episodes": [
            {
                "slug": "ep-a",
                "ads": [
                    {
                        "startSec": 10,
                        "endSec": 20,
                        "startLine": 1,
                        "endLine": 2,
                        "category": "hostReadSponsor",
                    }
                ],
            },
            {"slug": "clean-a", "ads": []},
        ]
    }


def test_manifest_hash_is_canonical_and_tampering_is_rejected(tmp_path: Path) -> None:
    manifest = _manifest()
    path = tmp_path / "manifest.json"
    _write_json(path, manifest)
    loaded = load_frozen_manifest(path)
    assert loaded.content_sha256 == manifest["contentSha256"]
    assert loaded.slugs("test") == ("ep-a",)

    tampered = copy.deepcopy(manifest)
    tampered["test"][0]["show"] = "changed"
    _write_json(path, tampered)
    with pytest.raises(V3EvaluationError, match="contentSha256"):
        load_frozen_manifest(path)


def test_prediction_loader_requires_external_decoder_and_accepts_empty_output(tmp_path: Path) -> None:
    manifest = _manifest()
    manifest_path = tmp_path / "manifest.json"
    pred_path = tmp_path / "predictions.json"
    _write_json(manifest_path, manifest)
    _write_json(pred_path, _predictions(manifest))
    durations = {"ep-a": 100.0, "clean-a": 50.0}
    artifact = load_prediction_artifact(
        pred_path,
        manifest_sha256=manifest["contentSha256"],
        policy_sha256=POLICY_SHA,
        required_slugs=("ep-a", "clean-a"),
        durations=durations,
    )
    assert artifact.blocks_for("clean-a") == []
    assert artifact.blocks_for("ep-a", 0.5) == [{"startSec": 10.0, "endSec": 20.0}]

    probabilities_only = tmp_path / "probabilities-only.json"
    _write_json(probabilities_only, _predictions(manifest, include_decoder=False))
    with pytest.raises(V3EvaluationError, match="no frozen decoder blocks"):
        load_prediction_artifact(
            probabilities_only,
            manifest_sha256=manifest["contentSha256"],
            policy_sha256=POLICY_SHA,
            required_slugs=("ep-a", "clean-a"),
            durations=durations,
        )


def test_b0_and_final_are_decoder_policy_independent_and_one_shot(tmp_path: Path) -> None:
    manifest = _manifest()
    manifest_path = tmp_path / "manifest.json"
    predictions_path = tmp_path / "predictions.json"
    gold_path = tmp_path / "gold.json"
    _write_json(manifest_path, manifest)
    _write_json(predictions_path, _predictions(manifest, model_version="v2"))
    _write_json(gold_path, _gold())

    b0_path = tmp_path / "b0.json"
    b0_receipt = tmp_path / "b0.receipt.json"
    b0 = run_b0(
        manifest_path=manifest_path,
        predictions_path=predictions_path,
        gold_path=gold_path,
        policy_sha256=POLICY_SHA,
        output_path=b0_path,
        receipt_path=b0_receipt,
        threshold=0.5,
        curve_thresholds=(0.5, 0.9),
        latency_seconds=1.0,
        bundle_bytes=10,
    )
    assert b0["test"]["score"]["adRecall"] == pytest.approx(1.0)
    assert b0["test"]["lineCalibration"]["lineCount"] == 4
    assert b0["hardNegative"]["status"] == "measured"
    assert b0["curve"]["count"] == 2

    final_path = tmp_path / "final.json"
    final_receipt = tmp_path / "final.receipt.json"
    _write_json(predictions_path, _predictions(manifest, model_version="v3"))
    final = run_final(
        manifest_path=manifest_path,
        predictions_path=predictions_path,
        gold_path=gold_path,
        b0_path=b0_path,
        policy_sha256=POLICY_SHA,
        output_path=final_path,
        receipt_path=final_receipt,
        threshold=0.5,
        curve_thresholds=(0.5, 0.9),
        latency_seconds=1.0,
        bundle_bytes=10,
        gate={"adRecallGain": 0.0},
    )
    assert final["gate"]["status"] == "pass"
    assert {name: row["status"] for name, row in final["gate"]["criteria"].items()} == {
        "adRecall": "pass",
        "contentLoss": "pass",
        "earlyContentSeconds": "pass",
        "earlyStartRate": "pass",
        "ece": "pass",
        "sub60MissRate": "pass",
        "inferenceSeconds60Min": "pass",
        "bundleBytes": "pass",
        "hardNegativeFpr": "pass",
    }
    with pytest.raises(OneShotViolation):
        run_final(
            manifest_path=manifest_path,
            predictions_path=predictions_path,
            gold_path=gold_path,
            b0_path=b0_path,
            policy_sha256=POLICY_SHA,
            output_path=tmp_path / "final-again.json",
            receipt_path=final_receipt,
            threshold=0.5,
            latency_seconds=1.0,
            bundle_bytes=10,
            gate={"adRecallGain": 0.0},
        )


def test_gate_preserves_unmeasured_states_and_fails_safety_criteria() -> None:
    baseline = {"adRecall": 0.60}
    candidate = {
        "adRecall": 0.70,
        "contentLoss": 0.005,
        "earlyContentSeconds": 9,
        "earlyStartRate": 2 / 13,
        "lineCalibration": {"ece": 0.06},
        "sub60": {"missRate": 0.20},
    }
    result = gate_verdict(baseline, candidate, latency_seconds=6, bundle_bytes=70_000_000)
    assert result["status"] == "fail"
    assert result["criteria"]["contentLoss"]["status"] == "fail"
    assert result["criteria"]["earlyContentSeconds"]["status"] == "fail"

    unmeasured = gate_verdict(
        baseline,
        {"adRecall": 0.70, "contentLoss": 0.0, "earlyContentSeconds": 0.0, "earlyStartRate": 0.0,
         "lineCalibration": {"ece": 0.0}, "sub60": {"missRate": 0.0}},
        latency_seconds=1,
        bundle_bytes=10,
    )
    assert unmeasured["status"] == "not-measured"
    assert unmeasured["criteria"]["hardNegativeFpr"]["status"] == "not-measured"


def test_claim_one_shot_is_atomic_and_does_not_overwrite(tmp_path: Path) -> None:
    receipt = tmp_path / "receipt.json"
    first = claim_one_shot(receipt, manifest_sha256="c" * 64, stage="final")
    assert first["stage"] == "final"
    assert json.loads(receipt.read_text(encoding="utf-8"))["manifestSha256"] == "c" * 64
    with pytest.raises(OneShotViolation):
        claim_one_shot(receipt, manifest_sha256="c" * 64, stage="final")
