"""Assemble and validate the MiniLM v3 Core ML release bundle.

The release step is intentionally stricter than training.  It accepts a
Core ML artifact only when the calibrated line-probability contract, size
limit, parity evidence, and on-device benchmark are represented in one
config.  A missing measurement is recorded as unavailable and blocks a
normal release; an explicit experimental bundle may be assembled for local
debugging, but it is stamped as ungated.

This module does not invoke Xcode or Core ML conversion.  Those operations
remain in the existing export and benchmark tools.  Their JSON evidence is
passed to assemble and copied into the release manifest.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import shutil
import tempfile
from pathlib import Path
from typing import Any, Mapping, Sequence

from .provenance import file_sha256, git_sha, manifest_hash, write_sidecar
from .v3_calibration import CalibrationMapping, CalibrationResult


MAX_BUNDLE_BYTES = 60 * 1024 * 1024
MAX_BENCHMARK_SECONDS = 5.0
V2_RELEASE_NAMES = {"adclassifier-v2", "adclassifier_v2"}


class V3ReleaseError(ValueError):
    """Raised when a v3 bundle cannot satisfy its release contract."""


INTEGRATION = """# AdClassifier v3 integration

The bundled Core ML model is a fixed-shape MiniLM token classifier.  For each
transcript line, prepend a newline before tokenization and pack whole lines
into 512-token windows with a 256-token stride.  Run the model for every
window, compute softmax(logits)[ad] for each token, and average token values
back to the corresponding line.  The runtime must emit exactly one value in
[0, 1] for every input line, in input order.

Apply the bundled isotonic mapping to those raw line values.  The result is
the calibrated per-line probability.  Thresholding, line-run merging, block
duration filtering, and lexical fusion remain outside the model.  A model
block must never subtract from a lexical block.

The release is usable only when config.json says gatePassed=true.  An
experimental bundle explicitly carries gatePassed=false and is not evidence
that the quality, parity, latency, or size gates passed.
"""


def directory_size(path: str | Path) -> int:
    """Return bytes occupied by a file or all regular files below a package."""

    value = Path(path)
    if value.is_file():
        return value.stat().st_size
    if not value.exists():
        return 0
    return sum(item.stat().st_size for item in value.rglob("*") if item.is_file())


def _tree_sha256(path: str | Path) -> str:
    value = Path(path)
    if value.is_file():
        return file_sha256(value)
    digest = hashlib.sha256()
    for item in sorted(
        (child for child in value.rglob("*") if child.is_file()),
        key=lambda child: str(child.relative_to(value)),
    ):
        digest.update(str(item.relative_to(value)).encode("utf-8"))
        digest.update(b"\0")
        digest.update(file_sha256(item).encode("ascii"))
        digest.update(b"\n")
    return digest.hexdigest()


def validate_line_probability_contract(
    probabilities: Sequence[Any] | None,
    line_count: int | None = None,
) -> list[float]:
    """Validate one finite probability in [0, 1] for each transcript line."""

    if probabilities is None:
        raise V3ReleaseError("line probabilities are unavailable")
    if isinstance(probabilities, (str, bytes)):
        raise V3ReleaseError("line probabilities must be a sequence of numbers")
    try:
        values = [float(value) for value in probabilities]
    except (TypeError, ValueError) as exc:
        raise V3ReleaseError("line probabilities must be numeric") from exc
    if line_count is not None and len(values) != int(line_count):
        raise V3ReleaseError(
            f"line probability count {len(values)} does not equal line count {line_count}"
        )
    if any(not math.isfinite(value) or not 0.0 <= value <= 1.0 for value in values):
        raise V3ReleaseError("line probabilities must be finite and in [0, 1]")
    return values


def _json_value(value: Any) -> Any:
    if value is None:
        return None
    if isinstance(value, CalibrationMapping):
        return value.as_dict()
    if isinstance(value, CalibrationResult):
        return value.as_dict()
    if isinstance(value, Mapping):
        return dict(value)
    if isinstance(value, (str, Path)):
        path = Path(value)
        if not path.exists():
            raise FileNotFoundError(path)
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            raise V3ReleaseError(f"{path}: invalid JSON evidence") from exc
    raise V3ReleaseError(f"unsupported evidence value {type(value).__name__}")


def _calibration(value: Any) -> tuple[CalibrationMapping | None, float | None, dict[str, Any]]:
    if value is None:
        return None, None, {"status": "unavailable", "available": False, "pass": False}
    payload = _json_value(value)
    if isinstance(payload, CalibrationMapping):
        return payload, None, {"status": "available", "available": True, "pass": True}
    if not isinstance(payload, Mapping):
        raise V3ReleaseError("calibration evidence must be an object")
    mapping_value = payload.get("calibration", payload)
    if not isinstance(mapping_value, Mapping):
        raise V3ReleaseError("calibration evidence has no mapping")
    try:
        mapping = CalibrationMapping.from_dict(mapping_value)
    except Exception as exc:
        raise V3ReleaseError(f"invalid calibration mapping: {exc}") from exc
    raw_ece = payload.get("ece", payload.get("calibrationECE"))
    ece = None if raw_ece is None else float(raw_ece)
    if ece is not None and (not math.isfinite(ece) or ece < 0.0):
        raise V3ReleaseError("calibration ECE must be finite and non-negative")
    status = {
        "status": "available",
        "available": True,
        "pass": ece is None or ece <= 0.05,
    }
    return mapping, ece, status


def _mapping_status(value: Any, *, kind: str) -> dict[str, Any]:
    if value is None:
        return {"status": "unavailable", "available": False, "pass": False}
    payload = _json_value(value)
    if isinstance(payload, bool):
        return {"status": "pass" if payload else "fail", "available": True, "pass": payload}
    if isinstance(payload, str):
        status = payload.casefold()
        passed = status in {"pass", "passed", "green", "ok", "available", "true"}
        return {"status": "pass" if passed else "fail", "available": True, "pass": passed}
    if not isinstance(payload, Mapping):
        raise V3ReleaseError(f"{kind} evidence must be an object, string, or boolean")
    copied = dict(payload)
    raw_status = str(copied.get("status", "")).casefold()
    explicit = copied.get("pass", copied.get("passed", copied.get("primaryPass")))
    passed = bool(explicit) if explicit is not None else raw_status in {
        "pass", "passed", "green", "ok", "available", "true",
    }
    if raw_status in {"unavailable", "not-recorded", "unknown"}:
        passed = False
        status = "unavailable"
        available = False
    else:
        status = "pass" if passed else ("fail" if copied else "unavailable")
        available = bool(copied)
    return {**copied, "status": status, "available": available, "pass": passed}


def _benchmark_status(value: Any) -> dict[str, Any]:
    """Normalize benchmark evidence and apply the five-second gate."""

    if value is None:
        return {"status": "unavailable", "available": False, "pass": False}
    payload = _json_value(value)
    if not isinstance(payload, Mapping):
        raise V3ReleaseError("benchmark evidence must be an object")
    copied = dict(payload)
    nested = copied.get("benchmark", copied.get("coreml", {}))
    if isinstance(nested, Mapping):
        search = {**dict(nested), **copied}
    else:
        search = copied
    candidates = (
        "latencySecPer60Min",
        "coremlLatencySecPer60Min",
        "latency_seconds",
        "latencySeconds",
        "wallClockSec",
        "secondsPer60Min",
    )
    latency_key = next((key for key in candidates if search.get(key) is not None), None)
    latency: float | None = None
    if latency_key is not None:
        try:
            latency = float(search[latency_key])
        except (TypeError, ValueError) as exc:
            raise V3ReleaseError("benchmark latency must be numeric") from exc
        if not math.isfinite(latency) or latency < 0:
            raise V3ReleaseError("benchmark latency must be finite and non-negative")
    # A boolean assertion is not a benchmark. Pass is derived only from the
    # measured latency, so contradictory evidence cannot be waved through.
    passed = latency is not None and latency <= MAX_BENCHMARK_SECONDS
    available = latency is not None
    status = "pass" if passed else ("fail" if available else "unavailable")
    result = {**copied, "status": status, "available": available, "pass": passed}
    if latency is not None:
        result["latencySecPer60Min"] = latency
        result["limitSecPer60Min"] = MAX_BENCHMARK_SECONDS
    return result


QUALITY_CRITERIA = {
    "adRecall", "contentLoss", "earlyContentSeconds", "earlyStartRate", "ece",
    "sub60MissRate", "inferenceSeconds60Min", "bundleBytes", "hardNegativeFpr",
}


def _evaluation_status(value: Any) -> dict[str, Any]:
    if value is None:
        return {"status": "unavailable", "available": False, "pass": False}
    payload = _json_value(value)
    if not isinstance(payload, Mapping):
        raise V3ReleaseError("final evaluation evidence must be a V3 report object")
    if payload.get("status") == "unavailable" and payload.get("available") is False:
        return {"status": "unavailable", "available": False, "pass": False}
    if isinstance(payload.get("report"), Mapping):
        payload = payload["report"]
    gate = payload.get("gate")
    criteria = gate.get("criteria") if isinstance(gate, Mapping) else None
    if int(payload.get("schemaVersion", 0)) != 3 or payload.get("status") != "measured":
        raise V3ReleaseError("final evaluation must be a measured schemaVersion=3 report")
    if not isinstance(criteria, Mapping) or set(criteria) != QUALITY_CRITERIA:
        raise V3ReleaseError("final evaluation must contain exactly the nine V3 criteria")
    for name, row in criteria.items():
        if not isinstance(row, Mapping) or row.get("status") != "pass" or row.get("value") is None:
            return {"status": "fail", "available": True, "pass": False, "report": dict(payload)}
    passed = bool(gate.get("pass")) and gate.get("status") == "pass"
    return {
        "status": "pass" if passed else "fail", "available": True,
        "pass": passed, "report": dict(payload),
    }


def _resolve(root: Path, value: str | Path) -> Path:
    path = Path(value)
    return path if path.is_absolute() else root / path


def _copy_artifact(source: Path, destination: Path) -> dict[str, Any]:
    if not source.exists():
        raise FileNotFoundError(source)
    size = directory_size(source)
    info = {
        "source": str(source),
        "path": destination.name,
        "artifactBytes": size,
        "artifactSha256": _tree_sha256(source),
    }
    if source.is_dir():
        shutil.copytree(source, destination)
    else:
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)
    return info


def _copy_tokenizer(checkpoint: Path | None, destination: Path) -> bool:
    """Copy only tokenizer assets; never copy the HF training weights."""

    if checkpoint is None or not checkpoint.exists():
        return False
    source_dir = checkpoint / "tokenizer"
    if source_dir.is_dir():
        destination.mkdir(parents=True, exist_ok=True)
        for item in source_dir.iterdir():
            if item.is_file():
                shutil.copy2(item, destination / item.name)
    else:
        destination.mkdir(parents=True, exist_ok=True)
        names = {
            "tokenizer.json",
            "tokenizer_config.json",
            "special_tokens_map.json",
            "vocab.txt",
            "merges.txt",
            "sentencepiece.bpe.model",
            "spiece.model",
            "config.json",
        }
        for item in checkpoint.iterdir():
            if item.is_file() and (item.name in names or item.name.startswith("tokenizer")):
                shutil.copy2(item, destination / item.name)
    return any(item.is_file() for item in destination.glob("*"))


def _checkpoint_config(checkpoint: Path | None) -> dict[str, Any]:
    if checkpoint is None:
        return {}
    for name in ("training.json", "config.json"):
        path = checkpoint / name
        if path.exists():
            try:
                payload = json.loads(path.read_text(encoding="utf-8"))
            except json.JSONDecodeError:
                continue
            if isinstance(payload, Mapping):
                return dict(payload)
    return {}


def _sample_payload(
    sample: Any,
    line_probabilities: Sequence[Any] | None,
) -> tuple[dict[str, Any], list[float] | None]:
    payload: dict[str, Any] = {}
    if sample is not None:
        raw = _json_value(sample)
        if not isinstance(raw, Mapping):
            raise V3ReleaseError("sample evidence must be an object")
        payload.update(dict(raw))
    values = line_probabilities
    if values is None and payload.get("lineProbabilities") is not None:
        values = payload["lineProbabilities"]
    if values is None:
        payload.setdefault("lineProbabilityStatus", "unavailable")
        payload.setdefault("lineProbabilities", None)
        return payload, None
    checked = validate_line_probability_contract(values, payload.get("lineCount"))
    payload["lineCount"] = len(checked)
    payload["lineProbabilities"] = checked
    payload["lineProbabilityStatus"] = "available"
    return payload, checked


def _criteria(
    *,
    calibration: CalibrationMapping | None,
    calibration_ece: float | None,
    parity: Mapping[str, Any],
    benchmark: Mapping[str, Any],
    evaluation: Mapping[str, Any],
    line_contract_available: bool,
    bundle_bytes: int | None = None,
) -> dict[str, bool]:
    return {
        "calibration": calibration is not None,
        "calibrationECE": calibration_ece is not None and calibration_ece <= 0.05,
        "coremlParity": bool(parity.get("pass", False)),
        "coremlBenchmark": bool(benchmark.get("pass", False)),
        "finalEvaluation": bool(evaluation.get("pass", False)),
        "lineProbabilityContract": line_contract_available,
        "bundleSize": bundle_bytes is None or bundle_bytes <= MAX_BUNDLE_BYTES,
    }


def validate_release_bundle(
    release: str | Path,
    *,
    max_bytes: int = MAX_BUNDLE_BYTES,
    require_measurements: bool = True,
) -> dict[str, Any]:
    """Validate an assembled bundle and return its auditable summary."""

    path = Path(release)
    if not path.is_dir():
        raise V3ReleaseError(f"release directory is missing: {path}")
    config_path = path / "config.json"
    if not config_path.is_file():
        raise V3ReleaseError("release is missing config.json")
    try:
        config = json.loads(config_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise V3ReleaseError("release config.json is not valid JSON") from exc
    if not isinstance(config, Mapping) or int(config.get("schemaVersion", 0)) != 3:
        raise V3ReleaseError("release config must declare schemaVersion 3")
    artifact_info = config.get("artifact", {})
    artifact_name = (
        artifact_info.get("path", "AdClassifier.mlpackage")
        if isinstance(artifact_info, Mapping)
        else "AdClassifier.mlpackage"
    )
    artifact_path = path / str(artifact_name)
    if not artifact_path.exists():
        artifact_path = path / "AdClassifier.mlpackage"
    if not artifact_path.exists():
        raise V3ReleaseError("release is missing its Core ML artifact")
    artifact_bytes = directory_size(artifact_path)
    bundle_bytes = directory_size(path)
    if artifact_bytes > max_bytes or bundle_bytes > max_bytes:
        raise V3ReleaseError(
            f"v3 bundle exceeds {max_bytes} bytes: artifact={artifact_bytes}, bundle={bundle_bytes}"
        )
    if isinstance(artifact_info, Mapping):
        recorded_sha = str(artifact_info.get("artifactSha256", ""))
        if not recorded_sha or recorded_sha != _tree_sha256(artifact_path):
            raise V3ReleaseError("release artifact hash does not match config.json")
        if int(artifact_info.get("artifactBytes", -1)) != artifact_bytes:
            raise V3ReleaseError("release artifact byte count does not match config.json")
    manifest_path = path / "MANIFEST.json"
    if not manifest_path.is_file():
        raise V3ReleaseError("release is missing MANIFEST.json")
    contract = config.get("lineProbabilityContract")
    if isinstance(contract, Mapping):
        encoded_contract = json.dumps(contract, sort_keys=True).casefold()
        contract_ok = "line" in encoded_contract and "probab" in encoded_contract
    else:
        contract_ok = (
            isinstance(contract, str)
            and "line" in contract.casefold()
            and "probab" in contract.casefold()
        )
    if not contract_ok:
        raise V3ReleaseError("release does not declare calibrated per-line probabilities")
    calibration_value = config.get("calibration")
    calibration: CalibrationMapping | None = None
    if calibration_value is not None:
        calibration = CalibrationMapping.from_dict(calibration_value)
    calibration_ece = config.get("calibrationECE")
    if calibration_ece is not None:
        calibration_ece = float(calibration_ece)
    parity = _mapping_status(config.get("coremlParity"), kind="parity")
    benchmark = _benchmark_status(config.get("coremlBenchmark"))
    evaluation = _evaluation_status(config.get("finalEvaluation"))
    contract_available = bool(config.get("lineProbabilityContractAvailable", True))
    criteria = _criteria(
        calibration=calibration,
        calibration_ece=calibration_ece,
        parity=parity,
        benchmark=benchmark,
        evaluation=evaluation,
        line_contract_available=contract_available,
        bundle_bytes=bundle_bytes,
    )
    failed = sorted(name for name, passed in criteria.items() if not passed)
    experimental = bool(config.get("experimental", False))
    if require_measurements and failed and not experimental:
        raise V3ReleaseError(f"v3 release gates failed: {', '.join(failed)}")
    if bool(config.get("gatePassed", False)) and failed:
        raise V3ReleaseError("release claims gatePassed=true while criteria are failing")
    sample_path = path / "sample" / "expected.json"
    sample = None
    if sample_path.exists():
        try:
            sample = json.loads(sample_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            raise V3ReleaseError("release sample expected.json is invalid") from exc
        if isinstance(sample, Mapping) and sample.get("lineProbabilities") is not None:
            validate_line_probability_contract(
                sample["lineProbabilities"], sample.get("lineCount")
            )
    return {
        "release": str(path),
        "schemaVersion": 3,
        "artifactBytes": artifact_bytes,
        "bundleBytes": bundle_bytes,
        "calibrationECE": calibration_ece,
        "coremlParity": parity,
        "coremlBenchmark": benchmark,
        "finalEvaluation": evaluation,
        "criteria": criteria,
        "failedCriteria": failed,
        "gatePassed": bool(config.get("gatePassed", False)) and not failed,
        "experimental": experimental,
        "sample": sample,
    }


def assemble(
    project_root: str | Path = ".",
    *,
    artifact: str | Path,
    checkpoint: str | Path | None = None,
    calibration: Any = None,
    calibration_ece: float | None = None,
    parity: Any = None,
    benchmark: Any = None,
    evaluation: Any = None,
    output: str | Path = "releases/adclassifier-v3",
    threshold: float = 0.96,
    merge_gap_lines: int = 3,
    min_block_sec: float = 8.0,
    sample: Any = None,
    line_probabilities: Sequence[Any] | None = None,
    allow_unavailable: bool = False,
    experimental: bool = False,
    overwrite: bool = False,
) -> Path:
    """Stage a v3 bundle, validate it, and atomically move it into place."""

    root = Path(project_root).resolve()
    artifact_path = _resolve(root, artifact)
    checkpoint_path = _resolve(root, checkpoint) if checkpoint is not None else None
    release = _resolve(root, output).resolve()
    releases_root = (root / "releases").resolve()
    if release.parent != releases_root:
        raise V3ReleaseError("v3 release output must be a direct child of ad-detection-model/releases")
    if release.name.casefold() in V2_RELEASE_NAMES or release == (root / "releases" / "adclassifier-v2").resolve():
        raise V3ReleaseError("refusing to write an adclassifier-v2 release from v3 code")
    if release.exists() and not overwrite:
        raise V3ReleaseError(f"release already exists; pass overwrite=True to replace: {release}")
    if not artifact_path.exists():
        raise FileNotFoundError(artifact_path)
    if "adclassifier-v2" in str(artifact_path).casefold():
        raise V3ReleaseError("refusing to package a V2 artifact as V3")
    if directory_size(artifact_path) > MAX_BUNDLE_BYTES:
        raise V3ReleaseError("Core ML artifact already exceeds the 60MB v3 bundle limit")
    if checkpoint_path is not None and not checkpoint_path.exists():
        raise FileNotFoundError(checkpoint_path)
    mapping, _fit_ece, calibration_status = _calibration(calibration)
    # The mapping's fit-partition ECE is provenance, not criterion 5. Require
    # the untouched test-set ECE as an explicit external measurement.
    if calibration_ece is not None and (not math.isfinite(float(calibration_ece)) or float(calibration_ece) < 0):
        raise V3ReleaseError("calibration_ece must be finite and non-negative")
    parity_status = _mapping_status(parity, kind="parity")
    benchmark_status = _benchmark_status(benchmark)
    evaluation_status = _evaluation_status(evaluation)
    sample_data, checked_line_probabilities = _sample_payload(sample, line_probabilities)
    contract_available = checked_line_probabilities is not None
    failures = _criteria(
        calibration=mapping,
        calibration_ece=calibration_ece,
        parity=parity_status,
        benchmark=benchmark_status,
        evaluation=evaluation_status,
        line_contract_available=contract_available,
    )
    failed = sorted(name for name, passed in failures.items() if not passed)
    strict = not (allow_unavailable or experimental)
    if strict and failed:
        raise V3ReleaseError(f"v3 release blocked; unavailable or failed gates: {', '.join(failed)}")
    if release.parent:
        release.parent.mkdir(parents=True, exist_ok=True)
    training = _checkpoint_config(checkpoint_path)
    if strict and (
        not isinstance(training, Mapping)
        or int(training.get("schemaVersion", 0)) != 3
        or str(training.get("modelVersion", "")).casefold() != "v3"
        or not training.get("frozenManifestSha256")
    ):
        raise V3ReleaseError("strict V3 release requires V3 checkpoint metadata bound to a frozen manifest")
    training_config = training.get("config", {}) if isinstance(training, Mapping) else {}
    if not isinstance(training_config, Mapping):
        training_config = {}
    with tempfile.TemporaryDirectory(prefix=".adclassifier-v3-", dir=str(release.parent)) as temp:
        stage = Path(temp)
        artifact_info = _copy_artifact(artifact_path, stage / "AdClassifier.mlpackage")
        tokenizer_available = _copy_tokenizer(checkpoint_path, stage / "tokenizer")
        if strict and not tokenizer_available:
            raise V3ReleaseError("v3 release requires tokenizer assets from the checkpoint")
        config: dict[str, Any] = {
            "schemaVersion": 3,
            "modelVersion": "v3",
            "experimental": bool(experimental or allow_unavailable or failed),
            "gatePassed": not failed,
            "failedCriteria": failed,
            "gitSha": git_sha(root),
            "base": training_config.get("base", "microsoft/MiniLM-L12-H384-uncased"),
            "windowTokens": int(training_config.get("windowTokens", 512)),
            "strideTokens": int(training_config.get("strideTokens", 256)),
            "threshold": float(threshold),
            "mergeGapLines": int(merge_gap_lines),
            "minBlockSec": float(min_block_sec),
            "fusion": "union-never-veto",
            "lineProbabilityContract": {
                "output": "one calibrated probability per transcript line",
                "range": [0.0, 1.0],
                "order": "input line order",
                "decoder": "external",
            },
            "lineProbabilityContractAvailable": contract_available,
            "calibration": mapping.as_dict() if mapping is not None else None,
            "calibrationECE": calibration_ece,
            "coremlParity": parity_status,
            "coremlBenchmark": benchmark_status,
            "finalEvaluation": evaluation_status,
            "artifact": artifact_info,
            "tokenizerAvailable": tokenizer_available,
            "bundleLimitBytes": MAX_BUNDLE_BYTES,
            "trainedOnManifestSha": manifest_hash(root),
            "trainingMetadata": str(checkpoint_path / "training.json") if checkpoint_path else None,
            "metrics": {
                "calibration": calibration_status,
                "coremlParity": parity_status,
                "coremlBenchmark": benchmark_status,
                "finalEvaluation": evaluation_status,
            },
        }
        (stage / "config.json").write_text(
            json.dumps(config, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        (stage / "INTEGRATION.md").write_text(INTEGRATION, encoding="utf-8")
        sample_dir = stage / "sample"
        sample_dir.mkdir(parents=True, exist_ok=True)
        (sample_dir / "expected.json").write_text(
            json.dumps(sample_data, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        config_hash = file_sha256(stage / "config.json")
        write_sidecar(stage / "config.json", root, config, {"stage": "v3 release"})
        write_sidecar(
            stage / "INTEGRATION.md",
            root,
            {"stage": "v3 release", "configSha256": config_hash},
        )
        write_sidecar(
            sample_dir / "expected.json",
            root,
            {"stage": "v3 release sample", "configSha256": config_hash},
        )
        manifest = {
            "schemaVersion": 3,
            "release": "adclassifier-v3",
            "artifact": artifact_info,
            "configSha256": config_hash,
            "calibrationECE": calibration_ece,
            "criteria": failures,
            "lineProbabilityContract": config["lineProbabilityContract"],
            "sample": {
                "path": "sample/expected.json",
                "lineCount": sample_data.get("lineCount"),
                "lineProbabilityStatus": sample_data.get("lineProbabilityStatus"),
            },
        }
        (stage / "MANIFEST.json").write_text(
            json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        write_sidecar(
            stage / "MANIFEST.json",
            root,
            {"stage": "v3 release manifest", "configSha256": config_hash},
        )
        bundle_bytes = directory_size(stage)
        if bundle_bytes > MAX_BUNDLE_BYTES:
            raise V3ReleaseError(
                f"v3 bundle exceeds {MAX_BUNDLE_BYTES} bytes after metadata: {bundle_bytes}"
            )
        validate_release_bundle(
            stage,
            max_bytes=MAX_BUNDLE_BYTES,
            require_measurements=not (allow_unavailable or experimental),
        )
        if release.exists():
            if release.is_dir():
                shutil.rmtree(release)
            else:
                release.unlink()
        shutil.move(str(stage), str(release))
    return release


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--artifact", required=True)
    parser.add_argument("--checkpoint")
    parser.add_argument("--calibration")
    parser.add_argument("--calibration-ece", type=float)
    parser.add_argument("--parity")
    parser.add_argument("--benchmark")
    parser.add_argument("--evaluation")
    parser.add_argument("--sample", help="JSON sample containing one calibrated probability per line")
    parser.add_argument("--output", default="releases/adclassifier-v3")
    parser.add_argument("--threshold", type=float, default=0.96)
    parser.add_argument("--experimental", action="store_true")
    parser.add_argument("--allow-unavailable", action="store_true")
    parser.add_argument("--overwrite", action="store_true")
    args = parser.parse_args(argv)
    result = assemble(
        args.project_root,
        artifact=args.artifact,
        checkpoint=args.checkpoint,
        calibration=args.calibration,
        calibration_ece=args.calibration_ece,
        parity=args.parity,
        benchmark=args.benchmark,
        evaluation=args.evaluation,
        sample=args.sample,
        output=args.output,
        threshold=args.threshold,
        allow_unavailable=args.allow_unavailable,
        experimental=args.experimental,
        overwrite=args.overwrite,
    )
    print(result)
    print(json.dumps(validate_release_bundle(result, require_measurements=False), indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
