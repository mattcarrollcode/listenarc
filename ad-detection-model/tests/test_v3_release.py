import json

import pytest

from admodel.v3_calibration import fit_calibration
from admodel.v3_release import (
    MAX_BUNDLE_BYTES,
    V3ReleaseError,
    assemble,
    validate_line_probability_contract,
    validate_release_bundle,
)


def _inputs(tmp_path):
    artifact = tmp_path / "converted.mlpackage"
    (artifact / "Data" / "com.apple.CoreML" / "weights").mkdir(parents=True)
    (artifact / "Data" / "com.apple.CoreML" / "weights" / "weight.bin").write_bytes(b"weights")
    checkpoint = tmp_path / "checkpoint"
    checkpoint.mkdir()
    (checkpoint / "tokenizer.json").write_text("{}", encoding="utf-8")
    (checkpoint / "tokenizer_config.json").write_text("{}", encoding="utf-8")
    (checkpoint / "config.json").write_text(
        json.dumps({"_name_or_path": "microsoft/MiniLM-L12-H384-uncased"}),
        encoding="utf-8",
    )
    (checkpoint / "training.json").write_text(
        json.dumps({
            "schemaVersion": 3,
            "modelVersion": "v3",
            "frozenManifestSha256": "a" * 64,
            "config": {
                "base": "microsoft/MiniLM-L12-H384-uncased",
                "windowTokens": 512,
                "strideTokens": 256,
            },
        }),
        encoding="utf-8",
    )
    calibration = fit_calibration([0.1, 0.9], [0, 1])
    return artifact, checkpoint, calibration


def _evidence():
    criteria = {
        name: {"status": "pass", "value": 0.0, "threshold": 1.0, "relation": "<="}
        for name in (
            "adRecall", "contentLoss", "earlyContentSeconds", "earlyStartRate", "ece",
            "sub60MissRate", "inferenceSeconds60Min", "bundleBytes", "hardNegativeFpr",
        )
    }
    return {
        "parity": {"status": "green", "maxAbsDiff": 0.0001},
        "benchmark": {"latencySecPer60Min": 1.25, "computeUnits": "all"},
        "evaluation": {
            "schemaVersion": 3, "status": "measured",
            "gate": {"status": "pass", "pass": True, "criteria": criteria},
        },
    }


def test_line_probability_contract_is_exact_and_bounded():
    assert validate_line_probability_contract([0, 0.5, 1], 3) == [0.0, 0.5, 1.0]
    with pytest.raises(V3ReleaseError):
        validate_line_probability_contract([0.2], 2)
    with pytest.raises(V3ReleaseError):
        validate_line_probability_contract([float("nan")])


def test_strict_release_contains_calibration_measurements_and_manifest(tmp_path):
    artifact, checkpoint, calibration = _inputs(tmp_path)
    evidence = _evidence()
    release = assemble(
        tmp_path,
        artifact=artifact,
        checkpoint=checkpoint,
        calibration=calibration,
        calibration_ece=0.04,
        parity=evidence["parity"],
        benchmark=evidence["benchmark"],
        evaluation=evidence["evaluation"],
        output=tmp_path / "releases" / "adclassifier-v3",
        line_probabilities=[0.02, 0.97],
        sample={"lineCount": 2},
    )
    assert release.name == "adclassifier-v3"
    config = json.loads((release / "config.json").read_text())
    assert config["schemaVersion"] == 3
    assert config["gatePassed"] is True
    assert config["calibration"]["method"] == "isotonic"
    assert config["lineProbabilityContractAvailable"] is True
    assert (release / "AdClassifier.mlpackage").is_dir()
    assert (release / "tokenizer" / "tokenizer.json").is_file()
    assert (release / "MANIFEST.json").is_file()
    report = validate_release_bundle(release)
    assert report["gatePassed"] is True
    assert report["bundleBytes"] <= MAX_BUNDLE_BYTES


def test_missing_measurements_are_blocked_unless_experimental(tmp_path):
    artifact, checkpoint, calibration = _inputs(tmp_path)
    with pytest.raises(V3ReleaseError, match="blocked"):
        assemble(
            tmp_path,
            artifact=artifact,
            checkpoint=checkpoint,
            calibration=calibration,
            output=tmp_path / "releases" / "strict",
        )
    release = assemble(
        tmp_path,
        artifact=artifact,
        checkpoint=checkpoint,
        calibration=None,
        output=tmp_path / "releases" / "experimental",
        experimental=True,
        allow_unavailable=True,
    )
    config = json.loads((release / "config.json").read_text())
    assert config["experimental"] is True
    assert config["gatePassed"] is False
    assert config["coremlBenchmark"]["status"] == "unavailable"
    report = validate_release_bundle(release, require_measurements=False)
    assert report["experimental"] is True
    assert "coremlBenchmark" in report["failedCriteria"]


def test_release_refuses_v2_name_and_existing_output_without_overwrite(tmp_path):
    artifact, checkpoint, calibration = _inputs(tmp_path)
    evidence = _evidence()
    with pytest.raises(V3ReleaseError, match="v2"):
        assemble(
            tmp_path,
            artifact=artifact,
            checkpoint=checkpoint,
            calibration=calibration,
            parity=evidence["parity"],
            benchmark=evidence["benchmark"],
            evaluation=evidence["evaluation"],
            output=tmp_path / "releases" / "adclassifier-v2",
            line_probabilities=[0.2],
        )
    target = tmp_path / "releases" / "existing"
    target.mkdir(parents=True)
    with pytest.raises(V3ReleaseError, match="already exists"):
        assemble(
            tmp_path,
            artifact=artifact,
            checkpoint=checkpoint,
            calibration=calibration,
            parity=evidence["parity"],
            benchmark=evidence["benchmark"],
            evaluation=evidence["evaluation"],
            output=target,
            line_probabilities=[0.2],
        )


def test_oversize_artifact_is_rejected_before_staging(tmp_path):
    artifact = tmp_path / "large.mlpackage"
    artifact.mkdir()
    payload = artifact / "weights.bin"
    with payload.open("wb") as handle:
        handle.truncate(MAX_BUNDLE_BYTES + 1)
    with pytest.raises(V3ReleaseError, match="60MB"):
        assemble(tmp_path, artifact=artifact, output=tmp_path / "releases" / "too-large", experimental=True)
