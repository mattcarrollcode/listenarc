from __future__ import annotations

import json
from pathlib import Path

import pytest

import admodel.v3_engine_bridge as bridge
from admodel.v3_evaluate import manifest_content_sha256


def _write(path: Path, payload: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def _frozen() -> dict:
    payload = {
        "schemaVersion": 3,
        "status": "frozen",
        "train": [],
        "dev": [],
        "calibration": [],
        "test": [{"slug": "episode", "durationSec": 20, "lineCount": 2}],
        "hard_negative": [],
    }
    payload["contentSha256"] = manifest_content_sha256(payload)
    return payload


def test_prediction_artifact_binds_lines_decoder_calibration_and_curves(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    root = tmp_path / "ad-detection-model"
    _write(root / "data/transcript.json", {
        "segments": [
            {"index": 0, "start": 0, "end": 10, "text": "content"},
            {"index": 1, "start": 10, "end": 20, "text": "sponsor"},
        ]
    })
    frozen = _frozen()
    _write(root / "data/manifests/splits-v3.json", frozen)
    _write(root / "data/generated/v3/engine-episodes.json", [{
        "slug": "episode", "transcript": "data/transcript.json", "durationSec": 20,
        "show": "Fixture", "source": "gold", "split": "test", "tier": "gold",
    }])
    _write(root / "data/generated/v3/probabilities.json", {"episode": [0.1, 0.9]})
    _write(root / "data/generated/v3/engine.json", {
        "policyVersion": "engine-v1",
        "episodes": [{"slug": "episode", "blocks": [{"startSec": 10, "endSec": 20}]}],
    })
    _write(root / "data/generated/v3/curve.json", {
        "episodes": [{"slug": "episode", "blocks": []}],
    })
    _write(root / "policy.json", {"policyVersion": "engine-v1"})
    _write(root / "calibration.json", {"calibration": {"method": "isotonic", "knots": [[0, 0], [1, 1]]}})
    monkeypatch.setattr(bridge, "engine_source_sha256", lambda _: "e" * 64)

    destination = root / "data/generated/v3/artifact.json"
    bridge.prediction_artifact(
        root,
        frozen_manifest=root / "data/manifests/splits-v3.json",
        engine_manifest=root / "data/generated/v3/engine-episodes.json",
        probabilities_path=root / "data/generated/v3/probabilities.json",
        engine_output=root / "data/generated/v3/engine.json",
        policy=root / "policy.json",
        model_version="v3",
        output=destination,
        calibration=root / "calibration.json",
        curve_outputs={0.96: root / "data/generated/v3/curve.json"},
    )
    payload = json.loads(destination.read_text())
    assert payload["schemaVersion"] == 3
    assert payload["splitSha256"] == frozen["contentSha256"]
    assert payload["decoder"]["engineSourceSha256"] == "e" * 64
    assert len(payload["calibrationSha256"]) == 64
    assert payload["episodes"]["episode"]["lines"][1]["probability"] == 0.9
    assert payload["episodes"]["episode"]["curves"] == {"0.96": []}


def test_curve_thresholds_must_be_open_probabilities(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    root = tmp_path / "ad-detection-model"
    policy = root / "policy.json"
    _write(policy, {"policyVersion": "fixture", "decode": {"stayThreshold": 0.5}})
    monkeypatch.setattr(bridge, "_swift_sources", lambda _: [])
    with pytest.raises(bridge.V3BridgeError, match="curve threshold"):
        bridge.run_engine_curves(
            root,
            engine_manifest=root / "manifest.json",
            lexical_path=root / "lexical.json",
            probabilities=root / "probabilities.json",
            policy=policy,
            output_dir=root / "curves",
            thresholds=(1.0,),
        )


def test_engine_source_digest_covers_relative_paths_and_bytes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repository = tmp_path / "repository"
    first = repository / "Package.swift"
    second = repository / "Sources/Engine.swift"
    first.parent.mkdir(parents=True)
    second.parent.mkdir(parents=True)
    first.write_text("// package\n", encoding="utf-8")
    second.write_text("// engine\n", encoding="utf-8")
    monkeypatch.setattr(bridge, "_swift_sources", lambda _: [first, second])

    initial = bridge.engine_source_sha256(repository)
    assert len(initial) == 64
    second.write_text("// changed engine\n", encoding="utf-8")
    assert bridge.engine_source_sha256(repository) != initial
