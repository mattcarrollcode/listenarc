"""Bridge V3 manifests/model emissions to the exact production Swift engine.

The bridge never implements a decoder. It compiles the production engine
sources owned by ``app/`` and feeds them frozen transcripts, lexical evidence,
and one probability per line. All generated files remain under
``ad-detection-model/data/generated/v3`` or ``/private/tmp``.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import os
import subprocess
import tempfile
from pathlib import Path
from typing import Any, Mapping, Sequence

from .artifacts import atomic_write_json, file_sha256, read_json
from .infer import load_tokenizer_and_model, predict_windows
from .lexical import detect
from .schema import read_transcript
from .v3_calibration import apply_calibration, read_calibration
from .v3_dataset import build_timeline, line_labels
from .v3_evaluate import load_frozen_manifest


class V3BridgeError(RuntimeError):
    pass


DEFAULT_CURVE_THRESHOLDS = (0.50, 0.60, 0.70, 0.80, 0.88, 0.92, 0.96, 0.98, 0.99)


def _read(path: Path) -> Any:
    return read_json(path)


def _write(path: Path, payload: Any) -> None:
    atomic_write_json(path, payload)


def prepare_engine_inputs(
    root: Path,
    manifest_path: Path,
    *,
    partitions: Sequence[str] = ("test", "hard_negative"),
) -> dict[str, Path]:
    root = root.resolve()
    frozen = load_frozen_manifest(manifest_path)
    existing = {
        str(row["slug"]): row for row in _read(root / "data/manifests/episodes.json")
    }
    engine_rows: list[dict[str, Any]] = []
    lexical_map: dict[str, Any] = {}
    gold_lexical = _read(root / "data/analysis/lexical_baseline.json")
    allowed = {"calibration", "dev", "test", "hard_negative"}
    selected = tuple(dict.fromkeys(str(value).strip() for value in partitions if str(value).strip()))
    if not selected or not set(selected) <= allowed:
        raise V3BridgeError(f"invalid inference partitions: {selected!r}")
    for partition in selected:
        for row in frozen.rows(partition):
            slug = str(row["slug"])
            if slug in existing:
                source = existing[slug]
                transcript_value = str(source["transcript"])
                engine_source = "gold"
                lexical_map[slug] = gold_lexical.get(slug, {"slug": slug, "ads": []})
            else:
                transcript_value = f"data/normalized/v3/transcripts/{slug}.json"
                engine_source = "v3-youtube"
                transcript = read_transcript(root / transcript_value, slug)
                blocks = detect(transcript.lines, project_root=root, metadata=row)
                lexical_map[slug] = {
                    "slug": slug,
                    "ads": [
                        {
                            "startLine": block.start_line,
                            "endLine": block.end_line,
                            "startSec": block.start,
                            "endSec": block.end,
                            "openerHits": 0,
                            "ctaHits": 0,
                            "commercialHits": 0,
                            "evidence": [block.rationale] if block.rationale else [],
                        }
                        for block in blocks
                    ],
                }
            engine_row = {
                "slug": slug,
                "show": str(row.get("show", "")),
                "transcript": transcript_value,
                "durationSec": float(row.get("durationSec", 0.0)),
                "source": engine_source,
                "split": partition,
                "tier": "gold" if engine_source == "gold" else "v3",
            }
            if row.get("episodePath"):
                engine_row["episodePath"] = str(row["episodePath"])
            engine_rows.append(engine_row)
    generated = root / "data/generated/v3"
    # The production replay runner intentionally derives modelRoot by walking
    # three parents up from the manifest file.  Put the bridge manifest at
    # data/generated/<file> so that resolves to the ad-detection-model root.
    engine_manifest = root / "data/generated/v3-engine-episodes.json"
    lexical_path = generated / "engine-lexical.json"
    _write(engine_manifest, sorted(engine_rows, key=lambda row: row["slug"]))
    _write(lexical_path, lexical_map)
    return {"manifest": engine_manifest, "lexical": lexical_path}


def infer_probabilities(
    root: Path,
    *,
    engine_manifest: Path,
    checkpoint: Path,
    output: Path,
    device: str,
    calibration: Path | None = None,
) -> Path:
    rows = _read(engine_manifest)
    tokenizer, model = load_tokenizer_and_model(checkpoint, device=device)
    mapping = read_calibration(calibration) if calibration is not None else None
    result: dict[str, list[float]] = {}
    for number, row in enumerate(rows, 1):
        slug = str(row["slug"])
        transcript_path = root / str(row["transcript"])
        transcript = read_transcript(transcript_path, slug)
        _, values = predict_windows(
            transcript.lines, tokenizer, model,
            max_tokens=512, stride=256, device=device,
        )
        line_values = [float(values.get(line.index, 0.0)) for line in transcript.lines]
        result[slug] = apply_calibration(mapping, line_values) if mapping is not None else line_values
        print(f"v3 bridge inference {number}/{len(rows)}: {slug}", flush=True)
    _write(output, result)
    return output


def engine_package_inputs(repository: Path) -> list[Path]:
    """Return every checked-in file that determines the replay executable."""

    package = repository / "app/Packages/AdDetectionCore"
    inputs = [package / "Package.swift"]
    inputs.extend(sorted(path for path in (package / "Sources").rglob("*") if path.is_file()))
    missing = [str(path) for path in inputs if not path.exists()]
    if missing:
        raise V3BridgeError("AdDetectionCore package is incomplete: " + ", ".join(missing))
    return inputs


def _swift_sources(repository: Path) -> list[Path]:
    """Compatibility hook returning SwiftPM package inputs, not an ad-hoc compile list."""

    return engine_package_inputs(repository)


def engine_source_sha256(repository: Path) -> str:
    """Bind a result to every compiled production decoder source."""

    digest = hashlib.sha256()
    for path in _swift_sources(repository):
        digest.update(str(path.relative_to(repository)).encode("utf-8"))
        digest.update(b"\0")
        digest.update(path.read_bytes())
        digest.update(b"\0")
    return digest.hexdigest()


def _compile_engine(repository: Path, build: Path) -> Path:
    package = repository / "app/Packages/AdDetectionCore"
    build.mkdir(parents=True, exist_ok=True)
    command = [
        "swift", "build", "--package-path", str(package),
        "--scratch-path", str(build), "-c", "release",
    ]
    module_cache = build / "module-cache"
    module_cache.mkdir(parents=True, exist_ok=True)
    environment = os.environ.copy()
    environment["CLANG_MODULE_CACHE_PATH"] = str(module_cache)
    environment["SWIFTPM_MODULECACHE_OVERRIDE"] = str(module_cache)
    subprocess.run(
        [*command, "--product", "ad-engine-replay"],
        cwd=repository,
        check=True,
        env=environment,
    )
    result = subprocess.run(
        [
            *command, "--show-bin-path",
        ],
        cwd=repository,
        check=True,
        capture_output=True,
        text=True,
        env=environment,
    )
    executable = Path(result.stdout.strip().splitlines()[-1]) / "ad-engine-replay"
    if not executable.is_file():
        raise V3BridgeError(f"SwiftPM did not produce replay executable: {executable}")
    return executable


def _execute_engine(
    repository: Path,
    executable: Path,
    *,
    engine_manifest: Path,
    lexical_path: Path,
    probabilities: Path,
    policy: Path,
    output: Path,
) -> None:
    subprocess.run(
        [
            str(executable), "--root", str(repository),
            "--manifest", str(engine_manifest),
            "--top100-lexical", str(lexical_path),
            "--gold-lexical", str(lexical_path),
            "--policy", str(policy),
            "--probabilities", str(probabilities),
            "--model-calibrated", "true", "--emit-model-only", "true",
            "--output", str(output),
        ],
        cwd=repository,
        check=True,
    )


def run_engine(
    root: Path,
    *,
    engine_manifest: Path,
    lexical_path: Path,
    probabilities: Path,
    policy: Path,
    output: Path,
) -> Path:
    repository = root.parent
    with tempfile.TemporaryDirectory(prefix="dop-v3-engine-", dir="/private/tmp") as temp:
        build = Path(temp)
        executable = _compile_engine(repository, build)
        _execute_engine(
            repository, executable, engine_manifest=engine_manifest,
            lexical_path=lexical_path, probabilities=probabilities,
            policy=policy, output=output,
        )
    return output


def run_engine_curves(
    root: Path,
    *,
    engine_manifest: Path,
    lexical_path: Path,
    probabilities: Path,
    policy: Path,
    output_dir: Path,
    thresholds: Sequence[float],
) -> dict[float, Path]:
    """Run a probability-labelled acceptance curve through one compiled engine.

    The frozen engine currently uses the semi-CRF decoder, where
    ``decode.enterThreshold`` is intentionally unused.  Its actual conservative
    operating control is ``acceptLogOdds``.  Curve labels remain probabilities
    for report readability and are mapped exactly with logit(p).  The base
    operating point is always emitted separately from the unmodified policy.
    """

    base = _read(policy)
    if not isinstance(base, Mapping) or not isinstance(base.get("decode"), Mapping):
        raise V3BridgeError("engine policy must contain a decode object")
    checked: list[float] = []
    for raw in thresholds:
        threshold = float(raw)
        if not math.isfinite(threshold) or not 0.0 < threshold < 1.0:
            raise V3BridgeError(f"curve threshold must be strictly between 0 and 1, got {raw!r}")
        checked.append(threshold)
    repository = root.parent
    results: dict[float, Path] = {}
    output_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="dop-v3-curves-", dir="/private/tmp") as temp:
        build = Path(temp)
        executable = _compile_engine(repository, build)
        for threshold in sorted(set(checked)):
            varied = copy.deepcopy(dict(base))
            varied["acceptLogOdds"] = math.log(threshold / (1.0 - threshold))
            varied["policyVersion"] = f"{base.get('policyVersion', 'engine')}-curve-{threshold:.4f}"
            varied_policy = build / f"policy-{threshold:.4f}.json"
            _write(varied_policy, varied)
            destination = output_dir / f"engine-{threshold:.4f}.json"
            _execute_engine(
                repository, executable, engine_manifest=engine_manifest,
                lexical_path=lexical_path, probabilities=probabilities,
                policy=varied_policy, output=destination,
            )
            results[threshold] = destination
    return results


def prediction_artifact(
    root: Path,
    *,
    frozen_manifest: Path,
    engine_manifest: Path,
    probabilities_path: Path,
    engine_output: Path,
    policy: Path,
    model_version: str,
    output: Path,
    calibration: Path | None = None,
    curve_outputs: Mapping[float, Path] | None = None,
) -> Path:
    frozen = load_frozen_manifest(frozen_manifest)
    rows = {str(row["slug"]): row for row in _read(engine_manifest)}
    probabilities = _read(probabilities_path)
    raw = _read(engine_output)
    decoded = {str(row["slug"]): row for row in raw.get("episodes", [])}
    decoded_curves: dict[float, dict[str, Any]] = {}
    for threshold, path in (curve_outputs or {}).items():
        payload = _read(path)
        decoded_curves[float(threshold)] = {
            str(row["slug"]): row for row in payload.get("episodes", [])
        }
    episodes: dict[str, Any] = {}
    for slug, row in sorted(rows.items()):
        transcript = read_transcript(root / str(row["transcript"]), slug)
        values = probabilities.get(slug)
        if not isinstance(values, list) or len(values) != len(transcript.lines):
            raise V3BridgeError(f"{slug}: probability count does not match transcript")
        output_row = decoded.get(slug)
        if not isinstance(output_row, Mapping):
            raise V3BridgeError(f"{slug}: production engine output is missing")
        curves: dict[str, list[dict[str, float]]] = {}
        for threshold, curve_rows in sorted(decoded_curves.items()):
            curve_row = curve_rows.get(slug)
            if not isinstance(curve_row, Mapping):
                raise V3BridgeError(f"{slug}: curve {threshold} engine output is missing")
            curves[f"{threshold:.12g}"] = [
                {"startSec": float(block["startSec"]), "endSec": float(block["endSec"])}
                for block in curve_row.get("blocks", [])
            ]
        episodes[slug] = {
            "lineCount": len(transcript.lines),
            "lines": [
                {
                    "index": line.index, "startSec": line.start, "endSec": line.end,
                    "probability": float(values[index]),
                }
                for index, line in enumerate(transcript.lines)
            ],
            "blocks": [
                {"startSec": float(block["startSec"]), "endSec": float(block["endSec"])}
                for block in output_row.get("blocks", [])
            ],
            "curves": curves,
        }
    payload = {
        "schemaVersion": 3,
        "modelVersion": model_version,
        "splitSha256": frozen.content_sha256,
        "decoder": {
            "version": str(raw.get("policyVersion", "engine-v1")),
            "policySha256": file_sha256(policy),
            "engineSourceSha256": engine_source_sha256(root.parent),
            "source": "production Swift AdEngine",
            "curveControl": "acceptLogOdds=logit(curve probability); base blocks use unmodified policy",
        },
        "calibrationSha256": file_sha256(calibration) if calibration is not None else None,
        "episodes": episodes,
    }
    _write(output, payload)
    return output


def calibration_rows(
    root: Path,
    *,
    engine_manifest: Path,
    probabilities_path: Path,
    output: Path,
) -> Path:
    """Join raw line emissions to SponsorBlock labels on calibration only."""

    rows = _read(engine_manifest)
    probabilities = _read(probabilities_path)
    result: list[dict[str, Any]] = []
    for episode in rows:
        if str(episode.get("split")) != "calibration":
            continue
        slug = str(episode["slug"])
        transcript = read_transcript(root / str(episode["transcript"]), slug)
        source = _read(root / str(episode.get("episodePath", ""))) if episode.get("episodePath") else {}
        sponsor_ranges = source.get("sponsor_ranges", source.get("sponsorRanges", []))
        timeline = build_timeline(float(episode["durationSec"]), sponsor_ranges)
        labels = line_labels(transcript.lines, timeline)
        values = probabilities.get(slug)
        if not isinstance(values, list) or len(values) != len(transcript.lines):
            raise V3BridgeError(f"{slug}: calibration probability count mismatch")
        for index, line in enumerate(transcript.lines):
            label = labels[line.index]
            if label == -100:
                continue
            result.append({
                "slug": slug, "lineIndex": line.index, "partition": "calibration",
                "rawProbability": float(values[index]), "label": label,
            })
    if not result:
        raise V3BridgeError("no calibration rows were produced")
    _write(output, result)
    return output


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command",
        choices=("prepare", "infer", "calibration-rows", "decode", "curves", "artifact", "all"),
    )
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--manifest", default="data/manifests/splits-v3.json")
    parser.add_argument("--checkpoint", default="models/minilm-aug-v2")
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default="mps")
    parser.add_argument("--model-version", default="v2")
    parser.add_argument("--policy", default="../app/ListenArc/Resources/AdModel/engine-policy.json")
    parser.add_argument("--calibration")
    parser.add_argument("--partitions", default="test,hard_negative")
    parser.add_argument(
        "--curve-thresholds",
        default=",".join(str(value) for value in DEFAULT_CURVE_THRESHOLDS),
    )
    args = parser.parse_args(argv)
    root = Path(args.project_root).resolve()
    generated = root / "data/generated/v3"
    partitions = tuple(value.strip() for value in args.partitions.split(",") if value.strip())
    inputs = prepare_engine_inputs(root, root / args.manifest, partitions=partitions)
    probability_path = generated / f"{args.model_version}-line-probabilities.json"
    engine_output = generated / f"{args.model_version}-engine-output.json"
    artifact_output = generated / f"{args.model_version}-prediction-artifact.json"
    calibration_path = (root / args.calibration).resolve() if args.calibration else None
    if args.command == "prepare":
        print(json.dumps({key: str(value) for key, value in inputs.items()}, indent=2))
        return 0
    if args.command in {"infer", "all"}:
        infer_probabilities(
            root, engine_manifest=inputs["manifest"], checkpoint=root / args.checkpoint,
            output=probability_path, device=args.device, calibration=calibration_path,
        )
        if args.command == "infer":
            return 0
    if args.command == "calibration-rows":
        calibration_rows(
            root, engine_manifest=inputs["manifest"], probabilities_path=probability_path,
            output=generated / f"{args.model_version}-calibration-rows.json",
        )
        return 0
    if args.command in {"decode", "all"}:
        run_engine(
            root, engine_manifest=inputs["manifest"], lexical_path=inputs["lexical"],
            probabilities=probability_path, policy=(root / args.policy).resolve(), output=engine_output,
        )
        if args.command == "decode":
            return 0
    curve_outputs: dict[float, Path] = {}
    if args.command in {"curves", "all"}:
        thresholds = tuple(float(value) for value in args.curve_thresholds.split(",") if value.strip())
        curve_outputs = run_engine_curves(
            root, engine_manifest=inputs["manifest"], lexical_path=inputs["lexical"],
            probabilities=probability_path, policy=(root / args.policy).resolve(),
            output_dir=generated / f"{args.model_version}-curves", thresholds=thresholds,
        )
        if args.command == "curves":
            return 0
    elif args.command == "artifact":
        for threshold in (float(value) for value in args.curve_thresholds.split(",") if value.strip()):
            candidate = generated / f"{args.model_version}-curves" / f"engine-{threshold:.4f}.json"
            if candidate.exists():
                curve_outputs[threshold] = candidate
    prediction_artifact(
        root, frozen_manifest=root / args.manifest, engine_manifest=inputs["manifest"],
        probabilities_path=probability_path, engine_output=engine_output,
        policy=(root / args.policy).resolve(), model_version=args.model_version,
        output=artifact_output, calibration=calibration_path, curve_outputs=curve_outputs,
    )
    print(artifact_output)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
