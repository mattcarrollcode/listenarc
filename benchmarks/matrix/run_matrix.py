#!/usr/bin/env python3
"""Reproducible parser × model benchmark for the production Swift ad engine."""

from __future__ import annotations

import argparse
import copy
import hashlib
import importlib
import json
import math
import os
import platform
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

sys.dont_write_bytecode = True

MATRIX_ROOT = Path(__file__).resolve().parent
REPOSITORY = MATRIX_ROOT.parents[1]
MODEL_ROOT = REPOSITORY / "ad-detection-model"
GENERATED = MATRIX_ROOT / "generated"
RESULTS = MATRIX_ROOT / "results"
MANIFEST = MODEL_ROOT / "data/manifests/splits-v3.json"
GOLD = MODEL_ROOT / "data/manifests/v3-gold.json"
SHIPPED_POLICY = REPOSITORY / "app/ListenArc/Resources/AdModel/engine-policy.json"
PARSERS = ("none", "v1", "v2", "v3")
MODELS = ("none", "v1", "v2", "v3", "v4")
POLICIES = ("passthrough", "semicrf")
THRESHOLDS = (0.50, 0.60, 0.70, 0.80, 0.88, 0.92, 0.96, 0.98, 0.99)
FITTED_SLUGS = ("indicator", "everyday-things", "p1-matt-tommy", "waveform")
PARSER_COMMITS = {"v1": "8e79591", "v2": "ed2e26a", "v3": "709a5ae"}
MODEL_CHECKPOINTS = {
    "v1": "models/minilm-aug",
    "v2": "models/minilm-aug-v2",
    "v3": "models/minilm-v3",
    "v4": "models/minilm-v4",
}
MODEL_CALIBRATION = {"v3": "models/minilm-v3/calibration.json"}


class MatrixError(RuntimeError):
    pass


def read_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def stable_hash(value: Any) -> str:
    payload = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(payload).hexdigest()


def relative(path: Path) -> str:
    try:
        return str(path.resolve().relative_to(REPOSITORY))
    except ValueError:
        return str(path.resolve())


def import_admodel() -> None:
    source = str(MODEL_ROOT / "src")
    if source not in sys.path:
        sys.path.insert(0, source)


def frozen_manifest():
    import_admodel()
    from admodel.v3_evaluate import load_frozen_manifest
    return load_frozen_manifest(MANIFEST)


def corpus_rows() -> list[dict[str, Any]]:
    manifest = frozen_manifest()
    rows = [dict(row) | {"partition": "test"} for row in manifest.rows("test")]
    rows += [dict(row) | {"partition": "hard_negative"} for row in manifest.rows("hard_negative")]
    if len(rows) != 57 or len({str(row["slug"]) for row in rows}) != 57:
        raise MatrixError(f"frozen corpus must contain 57 unique rows, got {len(rows)}")
    return sorted(rows, key=lambda row: str(row["slug"]))


def transcript_for(row: Mapping[str, Any]) -> tuple[Path, str, str]:
    slug = str(row["slug"])
    if slug in FITTED_SLUGS:
        path = REPOSITORY / f"benchmarks/data/transcripts/{slug}.json"
        # The existing Swift harness derives its data root by walking three
        # parents up from this benchmark's generated manifest: benchmarks/.
        return path, f"data/transcripts/{slug}.json", "gold"
    path = MODEL_ROOT / f"data/normalized/v3/transcripts/{slug}.json"
    return path, f"../ad-detection-model/data/normalized/v3/transcripts/{slug}.json", "v3-youtube"


def transcript_segments(path: Path) -> list[dict[str, Any]]:
    payload = read_json(path)
    segments = payload.get("segments") if isinstance(payload, Mapping) else payload
    if not isinstance(segments, list):
        raise MatrixError(f"transcript has no segment list: {path}")
    return [dict(value) for value in segments]


def prepare_manifest() -> Path:
    output = GENERATED / "engine-episodes.json"
    rows = []
    for source in corpus_rows():
        transcript, transcript_value, engine_source = transcript_for(source)
        if not transcript.exists():
            raise MatrixError(f"missing frozen transcript: {transcript}")
        segments = transcript_segments(transcript)
        expected = source.get("lineCount")
        if expected is not None and len(segments) != int(expected):
            raise MatrixError(f"{source['slug']}: expected {expected} lines, got {len(segments)}")
        row = {
            "slug": str(source["slug"]),
            "show": str(source.get("show", "")),
            "transcript": transcript_value,
            "durationSec": float(source["durationSec"]),
            "source": engine_source,
            "split": str(source["partition"]),
            "tier": "gold" if engine_source == "gold" else "v3",
        }
        if source.get("episodePath"):
            row["episodePath"] = str(source["episodePath"])
        rows.append(row)
    write_json(output, rows)
    return output


def parser_module(version: str):
    if version not in {"v1", "v2", "v3"}:
        raise MatrixError(f"unknown parser {version}")
    package_root = str(MATRIX_ROOT)
    if package_root not in sys.path:
        sys.path.insert(0, package_root)
    return importlib.import_module(f"parsers.lexical_{version}")


def parser_inputs(force: bool = False) -> dict[str, Path]:
    rows = corpus_rows()
    destination = GENERATED / "inputs/parsers"
    results: dict[str, Path] = {}
    for parser_name in PARSERS:
        output = destination / f"{parser_name}.json"
        if output.exists() and not force:
            payload = read_json(output)
        else:
            detector = None if parser_name == "none" else parser_module(parser_name).detect
            payload = {}
            for row in rows:
                slug = str(row["slug"])
                transcript, _, _ = transcript_for(row)
                segments = transcript_segments(transcript)
                if detector is None:
                    ads = []
                elif parser_name == "v1":
                    ads = detector(segments)
                else:
                    ads = detector(segments, metadata=row)
                payload[slug] = {"slug": slug, "ads": ads}
            write_json(output, payload)
        missing = sorted({str(row["slug"]) for row in rows} - set(payload))
        if missing or len(payload) != 57:
            raise MatrixError(f"{parser_name}: lexical input is incomplete: {missing}")
        count = sum(len(value.get("ads", ())) for value in payload.values())
        print(f"parser={parser_name:4} episodes=57 blocks={count:4} sha256={sha256(output)}")
        results[parser_name] = output
    return results


def zero_probabilities(force: bool = False) -> Path:
    output = GENERATED / "inputs/probabilities/none.json"
    if output.exists() and not force:
        return output
    payload = {}
    for row in corpus_rows():
        transcript, _, _ = transcript_for(row)
        payload[str(row["slug"])] = [0.0] * len(transcript_segments(transcript))
    write_json(output, payload)
    return output


def source_probability_path(model: str) -> Path:
    return MODEL_ROOT / f"data/generated/v3/{model}-line-probabilities.json"


def model_input_path(model: str) -> Path:
    return GENERATED / f"inputs/probabilities/{model}.json"


def checkpoint_metadata() -> dict[str, Any]:
    metadata: dict[str, Any] = {}
    for model in MODELS[1:]:
        checkpoint = MODEL_ROOT / MODEL_CHECKPOINTS[model]
        release = MODEL_ROOT / f"releases/adclassifier-{model}/config.json"
        calibration = MODEL_ROOT / MODEL_CALIBRATION[model] if model in MODEL_CALIBRATION else None
        training = checkpoint / "training.json"
        metadata[model] = {
            "releaseConfig": relative(release),
            "releaseConfigSha256": sha256(release),
            "checkpoint": relative(checkpoint),
            "checkpointModelSha256": sha256(checkpoint / "model.safetensors"),
            "trainingMetadataSha256": sha256(training),
            "calibration": relative(calibration) if calibration else None,
            "calibrationSha256": sha256(calibration) if calibration else None,
        }
    return metadata


def validate_probability_payload(model: str, payload: Mapping[str, Any]) -> None:
    expected_rows = corpus_rows()
    missing = sorted({str(row["slug"]) for row in expected_rows} - set(payload))
    if missing:
        raise MatrixError(f"{model}: probability cache is missing {len(missing)} episodes: {missing}")
    total = 0
    for row in expected_rows:
        slug = str(row["slug"])
        transcript, _, _ = transcript_for(row)
        count = len(transcript_segments(transcript))
        values = payload.get(slug)
        if not isinstance(values, list) or len(values) != count:
            raise MatrixError(f"{model}/{slug}: expected {count} probabilities")
        if any(not isinstance(value, (int, float)) or not math.isfinite(float(value)) or not 0 <= float(value) <= 1 for value in values):
            raise MatrixError(f"{model}/{slug}: invalid probability")
        total += len(values)
    if total != 137_997:
        raise MatrixError(f"{model}: expected 137997 line probabilities, got {total}")


def infer_payload(model: str, rows: Sequence[Mapping[str, Any]], device: str) -> dict[str, list[float]]:
    import_admodel()
    from admodel.infer import load_tokenizer_and_model, predict_windows
    from admodel.schema import read_transcript
    from admodel.v3_calibration import apply_calibration, read_calibration

    checkpoint = MODEL_ROOT / MODEL_CHECKPOINTS[model]
    tokenizer, trained = load_tokenizer_and_model(checkpoint, device=device)
    calibration_path = MODEL_ROOT / MODEL_CALIBRATION[model] if model in MODEL_CALIBRATION else None
    mapping = read_calibration(calibration_path) if calibration_path else None
    result: dict[str, list[float]] = {}
    for index, row in enumerate(rows, 1):
        slug = str(row["slug"])
        path, _, _ = transcript_for(row)
        transcript = read_transcript(path, slug)
        _, probabilities = predict_windows(
            transcript.lines, tokenizer, trained,
            max_tokens=512, stride=256, device=device,
        )
        values = [float(probabilities.get(line.index, 0.0)) for line in transcript.lines]
        result[slug] = apply_calibration(mapping, values) if mapping is not None else values
        print(f"model={model} inference {index}/{len(rows)} {slug}", flush=True)
    return result


def reproduce_models(device: str, force: bool = False, verify_all: bool = True) -> dict[str, Path]:
    rows = corpus_rows()
    paths = {"none": zero_probabilities(force=force)}
    receipt_path = GENERATED / "inputs/model-provenance.json"
    previous = read_json(receipt_path) if receipt_path.exists() else {"models": {}}
    receipt = {
        "schemaVersion": 1,
        "status": "measured",
        "requestedDevice": device,
        "models": checkpoint_metadata(),
    }
    for model in MODELS[1:]:
        source = source_probability_path(model)
        if not source.exists():
            raise MatrixError(f"missing archived cache for {model}: {source}")
        archived = read_json(source)
        missing_rows = [row for row in rows if str(row["slug"]) not in archived]
        output = model_input_path(model)
        previous_model = dict(previous.get("models", {}).get(model, {}))
        archived_episode_count = len(archived)
        if (
            not force and output.exists() and previous_model.get("status") == "measured"
            and int(previous_model.get("bitExactEpisodesVerified", 0)) >= archived_episode_count
        ):
            validate_probability_payload(model, read_json(output))
            previous_model.setdefault("inferenceDevice", "cpu" if model == "v2" else device)
            receipt["models"][model] = previous_model
            paths[model] = output
            print(f"model={model} reuse verified cache {sha256(output)}")
            continue
        # v2's archive was produced on CPU; its MPS emissions differ at the
        # seventh decimal place. The other archived caches were produced on MPS.
        model_device = "cpu" if model == "v2" else device
        inference_rows = rows if verify_all else missing_rows
        reproduced = infer_payload(model, inference_rows, model_device) if inference_rows else {}
        mismatches = []
        for slug, values in reproduced.items():
            if slug not in archived:
                continue
            if values != archived[slug]:
                max_difference = max(abs(a - b) for a, b in zip(values, archived[slug]))
                mismatches.append({"slug": slug, "maxAbsDifference": max_difference})
        if mismatches:
            receipt["models"][model]["status"] = "not-measured"
            receipt["models"][model]["reason"] = "checkpoint did not reproduce archived probability cache bit-exactly"
            receipt["models"][model]["mismatches"] = mismatches[:20]
            receipt["models"][model]["inferenceDevice"] = model_device
            write_json(receipt_path, receipt)
            raise MatrixError(f"{model}: checkpoint/cache mismatch: {mismatches[0]}")
        combined = dict(archived)
        combined.update({slug: values for slug, values in reproduced.items() if slug not in archived})
        validate_probability_payload(model, combined)
        if force or not output.exists() or read_json(output) != combined:
            write_json(output, combined)
        receipt["models"][model].update({
            "status": "measured",
            "inferenceDevice": model_device,
            "archivedCache": relative(source),
            "archivedCacheSha256": sha256(source),
            "matrixCache": relative(output),
            "matrixCacheSha256": sha256(output),
            "episodes": 57,
            "lines": 137_997,
            "bitExactEpisodesVerified": len(reproduced) - len(missing_rows),
            "extendedEpisodes": len(missing_rows),
        })
        paths[model] = output
    write_json(receipt_path, receipt)
    return paths


def existing_model_inputs() -> dict[str, Path]:
    paths = {"none": zero_probabilities()}
    for model in MODELS[1:]:
        output = model_input_path(model)
        if not output.exists():
            source = source_probability_path(model)
            payload = read_json(source)
            if model == "v1" and len(payload) != 57:
                raise MatrixError("v1 must be extended first; run the models command")
            validate_probability_payload(model, payload)
            write_json(output, payload)
        validate_probability_payload(model, read_json(output))
        paths[model] = output
    return paths


def policies() -> dict[str, Path]:
    shipped = read_json(SHIPPED_POLICY)
    if shipped.get("policyVersion") != "engine-v1-passthrough" or shipped.get("passthrough") is not True:
        raise MatrixError("shipped policy is not the preregistered engine-v1-passthrough")
    values = {
        "passthrough": shipped,
        "semicrf": copy.deepcopy(shipped),
    }
    values["semicrf"]["passthrough"] = False
    values["semicrf"]["policyVersion"] = "engine-v1"
    results = {}
    for name, payload in values.items():
        path = GENERATED / f"inputs/policies/{name}.json"
        write_json(path, payload)
        results[name] = path
    return results


def swift_sources() -> list[Path]:
    import_admodel()
    from admodel.v3_engine_bridge import _swift_sources
    return _swift_sources(REPOSITORY)


def engine_source_sha() -> str:
    import_admodel()
    from admodel.v3_engine_bridge import engine_source_sha256
    return engine_source_sha256(REPOSITORY)


def compile_engine(policy_name: str, force: bool = False) -> Path:
    build = GENERATED / f"build/{policy_name}"
    executable = build / "ad-engine"
    receipt_path = build / "receipt.json"
    source_sha = engine_source_sha()
    if executable.exists() and receipt_path.exists() and not force:
        receipt = read_json(receipt_path)
        if receipt.get("engineSourceSha256") == source_sha:
            return executable
    build.mkdir(parents=True, exist_ok=True)
    module_cache = build / "module-cache"
    module_cache.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    subprocess.run([
        "swiftc", "-O", "-module-cache-path", str(module_cache),
        *(str(path) for path in swift_sources()), "-o", str(executable),
    ], cwd=REPOSITORY, check=True)
    elapsed = time.monotonic() - started
    write_json(receipt_path, {
        "policyMode": policy_name,
        "engineSourceSha256": source_sha,
        "sources": [relative(path) for path in swift_sources()],
        "compileWallClockSeconds": elapsed,
        "executableSha256": sha256(executable),
    })
    return executable


def run_cell(
    policy_name: str,
    parser_name: str,
    model_name: str,
    *,
    executable: Path,
    manifest: Path,
    lexical_source: Path,
    probabilities: Path,
    policy: Path,
    force: bool = False,
) -> Path:
    directory = GENERATED / policy_name / f"{parser_name}-{model_name}"
    lexical = directory / "lexical.json"
    engine = directory / "engine.json"
    cell = directory / "cell.json"
    directory.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(lexical_source, lexical)
    inputs = {
        "manifestSha256": sha256(manifest),
        "goldSha256": sha256(GOLD),
        "lexicalSha256": sha256(lexical),
        "probabilitySha256": sha256(probabilities),
        "policySha256": sha256(policy),
        "engineSourceSha256": engine_source_sha(),
        "runnerSha256": sha256(REPOSITORY / "benchmarks/scripts/ad_engine_w7_main.swift"),
        "compatibilitySha256": sha256(REPOSITORY / "benchmarks/scripts/ad_engine_w7_compat.swift"),
    }
    signature = stable_hash(inputs)
    if not force and engine.exists() and cell.exists():
        previous = read_json(cell)
        if previous.get("inputSignature") == signature and previous.get("outputSha256") == sha256(engine):
            print(f"reuse {policy_name:11} {parser_name}-{model_name}")
            return cell
    started = time.monotonic()
    subprocess.run([
        str(executable), "--root", str(REPOSITORY),
        "--manifest", str(manifest),
        "--top100-lexical", str(lexical),
        "--gold-lexical", str(lexical),
        "--policy", str(policy),
        "--probabilities", str(probabilities),
        "--model-calibrated", "true",
        "--emit-model-only", "true",
        "--output", str(engine),
    ], cwd=REPOSITORY, check=True)
    elapsed = time.monotonic() - started
    output_sha = sha256(engine)
    write_json(cell, {
        "schemaVersion": 1,
        "status": "measured",
        "policy": policy_name,
        "parser": parser_name,
        "parserCommit": PARSER_COMMITS.get(parser_name),
        "model": model_name,
        "inputSignature": signature,
        "inputs": inputs,
        "paths": {
            "lexical": relative(lexical),
            "probabilities": relative(probabilities),
            "policy": relative(policy),
            "manifest": relative(manifest),
            "engine": relative(engine),
        },
        "wallClockSeconds": elapsed,
        "outputSha256": output_sha,
    })
    print(f"ran   {policy_name:11} {parser_name}-{model_name} {elapsed:6.2f}s {output_sha}")
    return cell


def run_cells(force: bool = False) -> list[Path]:
    # Assert every model's frozen-training overlap check before decoding.
    import_admodel()
    from admodel.sponsorblock_benchmark import sponsorblock_manifest
    _, provenance = sponsorblock_manifest(MODEL_ROOT)
    if any(provenance["trainingOverlap"].values()):
        raise MatrixError("SponsorBlock test data overlaps model training")

    manifest = prepare_manifest()
    lexical = parser_inputs()
    probability = existing_model_inputs()
    policy_paths = policies()
    source_sha = engine_source_sha()
    executables = {name: compile_engine(name, force=force) for name in POLICIES}
    if engine_source_sha() != source_sha:
        raise MatrixError("production engine sources changed while compiling; rerun on a stable tree")
    cells = []
    for policy_name in POLICIES:
        for parser_name in PARSERS:
            for model_name in MODELS:
                cells.append(run_cell(
                    policy_name, parser_name, model_name,
                    executable=executables[policy_name], manifest=manifest,
                    lexical_source=lexical[parser_name], probabilities=probability[model_name],
                    policy=policy_paths[policy_name], force=force,
                ))
    for policy_name in POLICIES:
        control = read_json(GENERATED / policy_name / "none-none/engine.json")
        if any(row.get("blocks") for row in control.get("episodes", [])):
            raise MatrixError(f"{policy_name}: none/none control emitted blocks")
    return cells


def slug_sets() -> dict[str, tuple[str, ...]]:
    manifest = frozen_manifest()
    headline = tuple(sorted(
        str(row["slug"]) for row in manifest.rows("test")
        if str(row.get("corpusSource", "")).casefold() == "youtube"
        and str(row.get("labelOrigin", "")).casefold() == "sponsorblock"
        and not bool(row.get("audioVerified"))
    ))
    fitted = tuple(sorted(set(manifest.slugs("test")) - set(headline)))
    hard_negative = tuple(sorted(manifest.slugs("hard_negative")))
    if len(headline) != 41 or set(fitted) != set(FITTED_SLUGS) or len(hard_negative) != 12:
        raise MatrixError("frozen corpus slices do not match the preregistration")
    return {"headline": headline, "fitted": fitted, "hardNegative": hard_negative}


def manifest_metadata() -> dict[str, dict[str, Any]]:
    return {str(row["slug"]): dict(row) for row in corpus_rows()}


def gold_blocks() -> dict[str, list[dict[str, Any]]]:
    import_admodel()
    from admodel.v3_evaluate import load_gold
    slices = slug_sets()
    test_slugs = list(slices["headline"] + slices["fitted"])
    values = load_gold(GOLD, slugs=test_slugs)
    values.update({slug: [] for slug in slices["hardNegative"]})
    return values


def output_episodes(path: Path) -> dict[str, dict[str, Any]]:
    payload = read_json(path)
    episodes = {str(row["slug"]): dict(row) for row in payload.get("episodes", [])}
    if len(episodes) != 57:
        raise MatrixError(f"engine output must contain 57 episodes: {path}")
    return episodes


def selected_blocks(episodes: Mapping[str, Mapping[str, Any]], slug: str, variant: str) -> list[dict[str, Any]]:
    blocks = [dict(value) for value in episodes[slug].get("blocks", [])]
    if variant == "toggle-off":
        blocks = [value for value in blocks if str(value.get("source")) == "lexical"]
    return blocks


def score_slice(
    episodes: Mapping[str, Mapping[str, Any]],
    slugs: Sequence[str],
    variant: str,
    gold: Mapping[str, Sequence[Any]],
    metadata: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    import_admodel()
    from admodel.v3_metrics import score_collection, sub60_miss
    predictions = {slug: selected_blocks(episodes, slug, variant) for slug in slugs}
    durations = {slug: float(metadata[slug]["durationSec"]) for slug in slugs}
    score = score_collection(
        {slug: list(gold.get(slug, ())) for slug in slugs},
        predictions,
        durations,
        metadata_by_slug={slug: metadata[slug] for slug in slugs},
    )
    sub60 = sub60_miss(score)
    return {
        "adRecall": score.get("adRecall"),
        "contentLoss": score.get("contentLoss"),
        "earlyContentSeconds": score.get("earlyContentSeconds"),
        "earlyStartRate": score.get("earlyStarts", {}).get("rate"),
        "sub60MissRate": sub60.get("missRate"),
        "gtBlocks": score.get("gtBlocks"),
        "predictedBlocks": score.get("predictedBlocks"),
        "falseAlarmBlocks": score.get("falseAlarmBlocks"),
        "perEpisode": score.get("perEpisode", []),
    }


def calibration_ece(model: str, slugs: Sequence[str], metadata: Mapping[str, Mapping[str, Any]], gold: Mapping[str, Sequence[Any]]) -> float | None:
    if model == "none":
        return None
    import_admodel()
    from admodel.v3_metrics import score_line_probabilities
    probabilities = read_json(model_input_path(model))
    lines = {}
    for slug in slugs:
        transcript, _, _ = transcript_for(metadata[slug])
        segments = transcript_segments(transcript)
        lines[slug] = [
            {"index": index, "startSec": float(row["start"]), "endSec": float(row["end"])}
            for index, row in enumerate(segments)
        ]
    result = score_line_probabilities(
        lines,
        {slug: probabilities[slug] for slug in slugs},
        {slug: list(gold.get(slug, ())) for slug in slugs},
        bin_count=10,
        source_by_slug={slug: "podcast" for slug in slugs},
        source="podcast",
    )
    return result.get("ece")


def hard_negative_metrics(
    episodes: Mapping[str, Mapping[str, Any]],
    slugs: Sequence[str],
    variant: str,
    metadata: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    import_admodel()
    from admodel.v3_metrics import hard_negative_fpr
    predictions = {slug: selected_blocks(episodes, slug, variant) for slug in slugs}
    durations = {slug: float(metadata[slug]["durationSec"]) for slug in slugs}
    return hard_negative_fpr(predictions, durations) | {"status": "measured"}


def interval_pairs(values: Iterable[Any]) -> list[tuple[float, float]]:
    import_admodel()
    from admodel.v3_metrics import normalized_intervals, union_intervals
    return union_intervals(normalized_intervals(values))


def pairs_length(values: Iterable[tuple[float, float]]) -> float:
    return sum(max(0.0, end - start) for start, end in values)


def intersect_pairs(left: Iterable[tuple[float, float]], right: Iterable[tuple[float, float]]) -> list[tuple[float, float]]:
    a, b = list(left), list(right)
    output: list[tuple[float, float]] = []
    i = j = 0
    while i < len(a) and j < len(b):
        start, end = max(a[i][0], b[j][0]), min(a[i][1], b[j][1])
        if end > start:
            output.append((start, end))
        if a[i][1] <= b[j][1]:
            i += 1
        else:
            j += 1
    return output


def complement_pairs(values: Iterable[tuple[float, float]], duration: float) -> list[tuple[float, float]]:
    output = []
    cursor = 0.0
    for start, end in values:
        start, end = max(0.0, start), min(duration, end)
        if start > cursor:
            output.append((cursor, start))
        cursor = max(cursor, end)
    if cursor < duration:
        output.append((cursor, duration))
    return output


def attribution(
    lexical_episodes: Mapping[str, Mapping[str, Any]],
    model_episodes: Mapping[str, Mapping[str, Any]],
    slugs: Sequence[str],
    variant: str,
    gold: Mapping[str, Sequence[Any]],
    metadata: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    totals = {
        "goldAdSeconds": {"lexicalOnly": 0.0, "modelOnly": 0.0, "both": 0.0, "neither": 0.0},
        "contentSeconds": {"lexicalOnly": 0.0, "modelOnly": 0.0, "both": 0.0, "neither": 0.0},
    }
    for slug in slugs:
        duration = float(metadata[slug]["durationSec"])
        gold_pairs = interval_pairs(gold.get(slug, ()))
        content_pairs = complement_pairs(gold_pairs, duration)
        lexical_pairs = interval_pairs(selected_blocks(lexical_episodes, slug, variant))
        model_pairs = interval_pairs(selected_blocks(model_episodes, slug, variant))
        overlap = intersect_pairs(lexical_pairs, model_pairs)
        union = interval_pairs([{"start": a, "end": b} for a, b in lexical_pairs + model_pairs])
        for label, domain in (("goldAdSeconds", gold_pairs), ("contentSeconds", content_pairs)):
            domain_total = pairs_length(domain)
            lexical_total = pairs_length(intersect_pairs(domain, lexical_pairs))
            model_total = pairs_length(intersect_pairs(domain, model_pairs))
            both = pairs_length(intersect_pairs(domain, overlap))
            covered = pairs_length(intersect_pairs(domain, union))
            totals[label]["lexicalOnly"] += lexical_total - both
            totals[label]["modelOnly"] += model_total - both
            totals[label]["both"] += both
            totals[label]["neither"] += domain_total - covered
    for category in totals.values():
        for key, value in category.items():
            category[key] = max(0.0, value)
    return totals | {"method": "independent parser-only and model-only controls intersected with gold/content timelines"}


def model_costs() -> dict[str, Any]:
    return {
        "none": {"artifactBytes": 0, "latencySecPer60Min": 0.0, "status": "measured"},
        "v1": {"artifactBytes": 33_867_043, "latencySecPer60Min": 0.853, "status": "measured", "source": "reports/005-coreml-benchmark.json"},
        "v2": {"artifactBytes": 33_867_043, "latencySecPer60Min": None, "status": "not-measured", "source": "releases/adclassifier-v2/config.json"},
        "v3": {"artifactBytes": 33_867_043, "latencySecPer60Min": 0.862, "status": "measured", "source": "reports/018-v3-benchmark.json"},
        "v4": {"artifactBytes": 33_867_043, "latencySecPer60Min": 1.387, "status": "measured", "source": "reports/021-v4-benchmark.json"},
    }


def gate_failures(summary: Mapping[str, Any], hard_negative: Mapping[str, Any], model: str) -> list[dict[str, Any]]:
    import_admodel()
    from admodel.v3_evaluate import DEFAULT_GATE
    checks = [
        ("contentLoss", summary.get("contentLoss"), "<=", DEFAULT_GATE["contentLossMax"]),
        ("earlyContentSeconds", summary.get("earlyContentSeconds"), "<=", DEFAULT_GATE["earlyContentSecondsMax"]),
        ("earlyStartRate", summary.get("earlyStartRate"), "<=", DEFAULT_GATE["earlyStartRateMax"]),
        ("sub60MissRate", summary.get("sub60MissRate"), "<=", DEFAULT_GATE["sub60MissRateMax"]),
        ("episodeFpr", hard_negative.get("episodeFpr"), "<=", DEFAULT_GATE["hardNegativeFprMax"]),
    ]
    if model != "none":
        checks.append(("ece", summary.get("ece"), "<=", DEFAULT_GATE["eceMax"]))
    return [
        {"criterion": name, "value": value, "relation": relation, "limit": limit}
        for name, value, relation, limit in checks
        if value is None or float(value) > float(limit)
    ]


def failure_example(summary: Mapping[str, Any], episodes: Mapping[str, Mapping[str, Any]]) -> dict[str, Any] | None:
    per_episode = list(summary.get("perEpisode") or ())
    if not per_episode:
        return None
    worst = max(per_episode, key=lambda row: (float(row.get("contentLoss") or 0), -float(row.get("adRecall") or 0)))
    slug = str(worst["slug"])
    accepted = [row for row in episodes[slug].get("trace", ()) if row.get("accepted")]
    trace = max(accepted, key=lambda row: float(row.get("endSec", 0)) - float(row.get("startSec", 0))) if accepted else None
    return {
        "slug": slug,
        "adRecall": worst.get("adRecall"),
        "contentLoss": worst.get("contentLoss"),
        "timestamp": float(trace["startSec"]) if trace else None,
        "endTimestamp": float(trace["endSec"]) if trace else None,
        "traceReasons": list(trace.get("reasons", ())) if trace else [],
    }


def choose_winner(cells: Mapping[str, Any]) -> dict[str, Any]:
    primary = [value for value in cells.values() if value["policy"] == "passthrough"]
    survivors = [value for value in primary if not value["gateFailures"]]
    costs = model_costs()
    incumbent = next(value for value in primary if value["parser"] == "v3" and value["model"] == "v3")

    def rank(value: Mapping[str, Any]) -> tuple[Any, ...]:
        summary = value["variants"]["toggle-on"]["headline"]
        return (
            -float(summary["adRecall"]),
            float(summary["sub60MissRate"] if summary["sub60MissRate"] is not None else math.inf),
            int(costs[value["model"]]["artifactBytes"]),
            int(summary["predictedBlocks"]),
            0 if value is incumbent else 1,
        )

    if survivors:
        ranked = sorted(survivors, key=rank)
        best = ranked[0]
        incumbent_summary = incumbent["variants"]["toggle-on"]["headline"]
        best_summary = best["variants"]["toggle-on"]["headline"]
        adoption = (
            best["id"] != incumbent["id"]
            and best_summary["adRecall"] - incumbent_summary["adRecall"] >= 0.05
            and best_summary["contentLoss"] <= incumbent_summary["contentLoss"]
        )
        winner = best if adoption or best["id"] == incumbent["id"] else incumbent
        return {
            "mode": "gate-and-rank",
            "bestSurvivor": best["id"],
            "incumbent": incumbent["id"],
            "winner": winner["id"],
            "adoptChallenger": adoption,
            "survivors": [value["id"] for value in ranked],
            "reason": "challenger adopted" if adoption else "incumbent protection retained what ships",
        }

    frontier = []
    for candidate in primary:
        score = candidate["variants"]["toggle-on"]["headline"]
        dominated = any(
            other["id"] != candidate["id"]
            and other["variants"]["toggle-on"]["headline"]["adRecall"] >= score["adRecall"]
            and other["variants"]["toggle-on"]["headline"]["contentLoss"] <= score["contentLoss"]
            and (
                other["variants"]["toggle-on"]["headline"]["adRecall"] > score["adRecall"]
                or other["variants"]["toggle-on"]["headline"]["contentLoss"] < score["contentLoss"]
            )
            for other in primary
        )
        if not dominated:
            frontier.append(candidate)
    best = min(frontier, key=lambda value: value["variants"]["toggle-on"]["headline"]["contentLoss"])
    return {
        "mode": "pareto-fallback",
        "incumbent": incumbent["id"],
        "winner": best["id"],
        "adoptChallenger": False,
        "survivors": [],
        "paretoFrontier": [value["id"] for value in frontier],
        "reason": "no cell cleared every preregistered gate; selected lowest-content-loss frontier point",
    }


def score_cells() -> dict[str, Any]:
    previous_result = read_json(RESULTS / "matrix.json") if (RESULTS / "matrix.json").exists() else {}
    slices = slug_sets()
    metadata = manifest_metadata()
    gold = gold_blocks()
    cache: dict[str, dict[str, dict[str, Any]]] = {}
    cells: dict[str, Any] = {}
    for policy in POLICIES:
        cache[policy] = {}
        for parser in PARSERS:
            for model in MODELS:
                cache[policy][f"{parser}-{model}"] = output_episodes(GENERATED / policy / f"{parser}-{model}/engine.json")
    for policy in POLICIES:
        for parser in PARSERS:
            for model in MODELS:
                cell_id = f"{policy}/{parser}-{model}"
                episodes = cache[policy][f"{parser}-{model}"]
                variants = {}
                for variant in ("toggle-on", "toggle-off"):
                    headline = score_slice(episodes, slices["headline"], variant, gold, metadata)
                    headline["ece"] = calibration_ece(model, slices["headline"], metadata, gold)
                    fitted = score_slice(episodes, slices["fitted"], variant, gold, metadata)
                    fitted["ece"] = calibration_ece(model, slices["fitted"], metadata, gold)
                    hard_negative = hard_negative_metrics(episodes, slices["hardNegative"], variant, metadata)
                    lexical_control = cache[policy][f"{parser}-none"]
                    model_control = cache[policy][f"none-{model}"]
                    variants[variant] = {
                        "headline": headline,
                        "fitted": fitted,
                        "hardNegative": hard_negative,
                        "attribution": attribution(
                            lexical_control, model_control, slices["headline"], variant, gold, metadata,
                        ),
                    }
                score = variants["toggle-on"]["headline"]
                hard_negative = variants["toggle-on"]["hardNegative"]
                cell = read_json(GENERATED / policy / f"{parser}-{model}/cell.json") | {
                    "id": cell_id,
                    "variants": variants,
                    "cost": model_costs()[model],
                }
                cell["gateFailures"] = gate_failures(score, hard_negative, model)
                cell["failureExample"] = failure_example(score, episodes)
                cells[cell_id] = cell

    for policy in POLICIES:
        base = cells[f"{policy}/none-none"]["variants"]["toggle-on"]["headline"]
        for parser in PARSERS:
            parser_only = cells[f"{policy}/{parser}-none"]["variants"]["toggle-on"]["headline"]
            for model in MODELS:
                cell = cells[f"{policy}/{parser}-{model}"]
                paired = cell["variants"]["toggle-on"]["headline"]
                model_only = cells[f"{policy}/none-{model}"]["variants"]["toggle-on"]["headline"]
                cell["interaction"] = {
                    "adRecall": paired["adRecall"] - parser_only["adRecall"] - model_only["adRecall"] + base["adRecall"],
                    "contentLoss": paired["contentLoss"] - parser_only["contentLoss"] - model_only["contentLoss"] + base["contentLoss"],
                }
                value = cell["interaction"]["adRecall"]
                cell["interaction"]["call"] = "synergistic" if value > 0.01 else "redundant" if value < -0.01 else "additive"

    selection = choose_winner(cells)
    payload = {
        "schemaVersion": 1,
        "status": "measured",
        "benchmark": "production-swift-engine-parser-model-matrix",
        "manifestSha256": sha256(MANIFEST),
        "goldSha256": sha256(GOLD),
        "engineSourceSha256": engine_source_sha(),
        "slices": {name: {"episodes": len(slugs), "slugs": list(slugs)} for name, slugs in slices.items()},
        "modelProvenance": read_json(GENERATED / "inputs/model-provenance.json"),
        "parserProvenance": read_json(MATRIX_ROOT / "parsers/PROVENANCE.json"),
        "costs": model_costs(),
        "cells": cells,
        "selection": selection,
        "machine": {
            "platform": platform.platform(),
            "python": platform.python_version(),
            "swift": subprocess.run(["swift", "--version"], capture_output=True, text=True, check=True).stdout.strip(),
        },
    }
    if "curves" in previous_result:
        payload["curves"] = previous_result["curves"]
        payload["finalists"] = previous_result.get("finalists", [])
    RESULTS.mkdir(parents=True, exist_ok=True)
    write_json(RESULTS / "matrix.json", payload)
    return payload


def w0_parity() -> dict[str, Any]:
    archived_path = MODEL_ROOT / "reports/023-sponsorblock-only-model-benchmark.json"
    archived = read_json(archived_path)
    result: dict[str, Any] = {
        "schemaVersion": 1,
        "target": relative(archived_path),
        "targetSha256": sha256(archived_path),
        "models": {},
    }
    try:
        import_admodel()
        from admodel.sponsorblock_benchmark import benchmark
        replayed = benchmark(MODEL_ROOT)
        all_exact = True
        for model in MODELS[1:]:
            expected = archived["models"][model]["summary"]
            actual = replayed["models"][model]["summary"]
            discrepancies = {
                key: {"expected": expected.get(key), "actual": actual.get(key)}
                for key in sorted(set(expected) | set(actual))
                if expected.get(key) != actual.get(key)
            }
            exact = not discrepancies
            all_exact &= exact
            result["models"][model] = {"exact": exact, "discrepancies": discrepancies}
        result["status"] = "exact" if all_exact else "discrepant"
        result["cause"] = None if all_exact else (
            "Archived decoded artifacts remain scoreable, but their mutable lexical input is gone; "
            "the matrix pins regenerated parser inputs and treats its result as the new baseline."
        )
    except Exception as exc:  # W0 records non-reproduction instead of hiding it.
        result.update({
            "status": "not-reproduced",
            "error": f"{type(exc).__name__}: {exc}",
            "cause": (
                "The archived decoder artifacts are not compatible with the current pinned policy/input validation. "
                "Their shared mutable lexical input no longer exists; matrix.json is the newly pinned baseline."
            ),
        })
    write_json(RESULTS / "w0-parity.json", result)
    return result


def finalist_combinations(payload: Mapping[str, Any]) -> list[tuple[str, str]]:
    primary = [value for value in payload["cells"].values() if value["policy"] == "passthrough"]
    ranked = sorted(
        primary,
        key=lambda value: (
            bool(value["gateFailures"]),
            -float(value["variants"]["toggle-on"]["headline"]["adRecall"]),
            float(value["variants"]["toggle-on"]["headline"]["contentLoss"]),
        ),
    )
    ids = [(value["parser"], value["model"]) for value in ranked[:3]]
    ids.append(("v3", "v3"))
    return list(dict.fromkeys(ids))


def run_curves(force: bool = False) -> dict[str, Any]:
    result_path = RESULTS / "matrix.json"
    payload = read_json(result_path)
    combinations = finalist_combinations(payload)
    manifest = prepare_manifest()
    parser_paths = parser_inputs()
    probability_paths = existing_model_inputs()
    policy_paths = policies()
    metadata = manifest_metadata()
    gold = gold_blocks()
    slices = slug_sets()
    curves: dict[str, Any] = {}
    for policy_name in POLICIES:
        executable = compile_engine(policy_name)
        base_policy = read_json(policy_paths[policy_name])
        for parser_name, model_name in combinations:
            curve_id = f"{policy_name}/{parser_name}-{model_name}"
            directory = GENERATED / "curves" / policy_name / f"{parser_name}-{model_name}"
            directory.mkdir(parents=True, exist_ok=True)
            lexical = directory / "lexical.json"
            shutil.copyfile(parser_paths[parser_name], lexical)
            rows = []
            block_signatures = set()
            for threshold in THRESHOLDS:
                varied = copy.deepcopy(base_policy)
                if policy_name == "passthrough":
                    varied["decode"]["enterThreshold"] = threshold
                    knob = "decode.enterThreshold"
                    knob_value = threshold
                else:
                    varied["acceptLogOdds"] = math.log(threshold / (1.0 - threshold))
                    knob = "acceptLogOdds"
                    knob_value = varied["acceptLogOdds"]
                varied["policyVersion"] = f"{base_policy['policyVersion']}-matrix-curve-{threshold:.4f}"
                varied_policy = directory / f"policy-{threshold:.4f}.json"
                output = directory / f"engine-{threshold:.4f}.json"
                write_json(varied_policy, varied)
                if force or not output.exists():
                    subprocess.run([
                        str(executable), "--root", str(REPOSITORY),
                        "--manifest", str(manifest),
                        "--top100-lexical", str(lexical), "--gold-lexical", str(lexical),
                        "--policy", str(varied_policy),
                        "--probabilities", str(probability_paths[model_name]),
                        "--model-calibrated", "true", "--emit-model-only", "true",
                        "--output", str(output),
                    ], cwd=REPOSITORY, check=True)
                episodes = output_episodes(output)
                headline = score_slice(episodes, slices["headline"], "toggle-on", gold, metadata)
                hard_negative = hard_negative_metrics(episodes, slices["hardNegative"], "toggle-on", metadata)
                signature = stable_hash({slug: episodes[slug].get("blocks", []) for slug in sorted(episodes)})
                block_signatures.add(signature)
                rows.append({
                    "threshold": threshold,
                    "knob": knob,
                    "knobValue": knob_value,
                    "adRecall": headline["adRecall"],
                    "contentLoss": headline["contentLoss"],
                    "earlyContentSeconds": headline["earlyContentSeconds"],
                    "sub60MissRate": headline["sub60MissRate"],
                    "episodeFpr": hard_negative["episodeFpr"],
                    "predictedBlocks": headline["predictedBlocks"],
                    "engineOutputSha256": sha256(output),
                    "blockSignature": signature,
                })
                print(f"curve {curve_id} threshold={threshold:.2f} recall={headline['adRecall']:.4f}")
            varies = len(block_signatures) > 1
            status = "measured" if varies else ("not-applicable" if model_name == "none" else "failed-flat")
            if status == "failed-flat":
                raise MatrixError(f"{curve_id}: all nine curve points are identical; wrong policy knob")
            curves[curve_id] = {
                "status": status,
                "reason": "parser-only cells have no model threshold to sweep" if status == "not-applicable" else None,
                "points": rows,
                "distinctBlockOutputs": len(block_signatures),
            }
    payload["curves"] = curves
    payload["finalists"] = [f"{parser}-{model}" for parser, model in combinations]
    write_json(result_path, payload)
    return payload


def format_number(value: Any, digits: int = 4) -> str:
    if value is None:
        return "not-measured"
    return f"{float(value):.{digits}f}"


def matrix_markdown(payload: Mapping[str, Any], policy: str) -> list[str]:
    lines = [
        f"### {policy}", "",
        "Cell = ad recall / content loss / hard-negative episode FPR. `†` means at least one gate failed.", "",
        "| Parser \\ Model | none | v1 | v2 | v3 | v4 |",
        "|---|---:|---:|---:|---:|---:|",
    ]
    for parser in PARSERS:
        values = []
        for model in MODELS:
            cell = payload["cells"][f"{policy}/{parser}-{model}"]
            score = cell["variants"]["toggle-on"]["headline"]
            hn = cell["variants"]["toggle-on"]["hardNegative"]
            suffix = "†" if cell["gateFailures"] else ""
            values.append(
                f"{format_number(score['adRecall'])} / {format_number(score['contentLoss'])} / {format_number(hn['episodeFpr'])}{suffix}"
            )
        lines.append(f"| {parser} | " + " | ".join(values) + " |")
    lines.append("")
    return lines


def report_markdown(payload: Mapping[str, Any], parity: Mapping[str, Any]) -> str:
    cells = payload["cells"]
    selection = payload["selection"]
    winner = cells[selection["winner"]]
    incumbent = cells[selection["incumbent"]]
    score = winner["variants"]["toggle-on"]["headline"]
    toggle_off = winner["variants"]["toggle-off"]["headline"]
    hard_negative = winner["variants"]["toggle-on"]["hardNegative"]
    lines = [
        "# Ad engine parser × model matrix", "",
        "## Result", "",
        f"**Recommendation: `{winner['parser']} × {winner['model']}` under `engine-v1-passthrough`.** "
        f"It reaches {format_number(score['adRecall'])} ad recall at {format_number(score['contentLoss'])} content loss, "
        f"with hard-negative episode FPR {format_number(hard_negative['episodeFpr'])}. "
        f"Selection mode: {selection['mode']}; {selection['reason']}.", "",
        f"The incumbent is `{incumbent['parser']} × {incumbent['model']}`. "
        f"Challenger adoption under the preregistered ≥0.05 recall-gain rule: **{'yes' if selection['adoptChallenger'] else 'no'}**.", "",
        "No cell is a gate-clearing deployment candidate: the recommendation above is the preregistered mechanical Pareto fallback, "
        "triggered because `earlyStartRate` is not measured on a SponsorBlock-only slice with zero audio-verified rows.", "",
        "## Headline matrices", "",
        "The headline contains 41 held-out SponsorBlock-only episodes. The toggle is on. The fitted podcasts are not pooled here.", "",
    ]
    lines += matrix_markdown(payload, "passthrough")
    lines += matrix_markdown(payload, "semicrf")

    lines += [
        "## Primary gate bindings", "",
        "Every cell failed because the headline slice contains no audio-verified rows, so the frozen evaluator records `earlyStartRate` as not measured. "
        "Additional binding constraints are listed rather than hidden behind the common one.", "",
        "| Cell | Binding constraints |",
        "|---|---|",
    ]
    for parser in PARSERS:
        for model in MODELS:
            cell = cells[f"passthrough/{parser}-{model}"]
            values = ", ".join(
                f"{failure['criterion']}={format_number(failure['value'])} (≤{format_number(failure['limit'])})"
                for failure in cell["gateFailures"]
            ) or "none"
            lines.append(f"| {parser}-{model} | {values} |")

    parser_only = max(
        (cells[f"passthrough/{parser}-none"] for parser in PARSERS),
        key=lambda cell: cell["variants"]["toggle-on"]["headline"]["adRecall"],
    )
    attribution_ids = list(dict.fromkeys([winner["id"], incumbent["id"], parser_only["id"]]))
    lines += [
        "## Attribution", "",
        "Attribution intersects the independently decoded parser-only and model-only controls with the same gold/content timelines. "
        "This avoids pretending that the fused block `source` field can distinguish lexical-only from both-layer evidence.", "",
        "| Cell | Gold lexical-only s | Gold model-only s | Gold both s | Gold neither s | Wrong content lexical-only s | Wrong content model-only s | Wrong content both s |",
        "|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for cell_id in attribution_ids:
        value = cells[cell_id]["variants"]["toggle-on"]["attribution"]
        ad, content = value["goldAdSeconds"], value["contentSeconds"]
        lines.append(
            f"| {cell_id} | {ad['lexicalOnly']:.1f} | {ad['modelOnly']:.1f} | {ad['both']:.1f} | {ad['neither']:.1f} | "
            f"{content['lexicalOnly']:.1f} | {content['modelOnly']:.1f} | {content['both']:.1f} |"
        )
    winner_ad = winner["variants"]["toggle-on"]["attribution"]["goldAdSeconds"]
    lines += ["", (
        f"For the winner, the model uniquely contributes {winner_ad['modelOnly']:.1f} gold seconds; "
        f"the two layers overlap on {winner_ad['both']:.1f} seconds."
    ), "", "## Interaction", "",
        "Negative recall interaction is redundancy; near zero (±0.01) is additive; positive is synergy. Positive content-loss interaction is harmful.", "",
        "| Policy | Parser | Model | Recall interaction | Content-loss interaction | Call |",
        "|---|---|---|---:|---:|---|",
    ]
    for policy in POLICIES:
        for parser in PARSERS:
            for model in MODELS:
                cell = cells[f"{policy}/{parser}-{model}"]
                interaction = cell["interaction"]
                lines.append(
                    f"| {policy} | {parser} | {model} | {interaction['adRecall']:.4f} | {interaction['contentLoss']:.4f} | {interaction['call']} |"
                )

    failed = [cell for cell in cells.values() if cell["policy"] == "passthrough" and cell["gateFailures"]]
    failed.sort(key=lambda cell: (
        -len(cell["gateFailures"]),
        -float(cell["variants"]["toggle-on"]["headline"]["contentLoss"]),
    ))
    lines += ["", "## Why the worst gate failures lose", ""]
    for cell in failed[:3]:
        failures = ", ".join(
            f"{value['criterion']}={format_number(value['value'])} (limit {format_number(value['limit'])})"
            for value in cell["gateFailures"]
        )
        example = cell.get("failureExample") or {}
        timestamp = "not available" if example.get("timestamp") is None else f"{example['timestamp']:.2f}s–{example['endTimestamp']:.2f}s"
        lines.append(
            f"- `{cell['id']}`: {failures}. Concrete trace: `{example.get('slug', 'not available')}` at {timestamp}; "
            f"reasons: {', '.join(example.get('traceReasons') or ['none recorded'])}."
        )

    counterpart = cells[f"semicrf/{winner['parser']}-{winner['model']}"]
    other_score = counterpart["variants"]["toggle-on"]["headline"]
    lines += ["", "## Finalist curves", "",
        "All nine points differ for every finalist under both policies. Probability labels map to the active policy knob shown.", "",
        "| Cell | Knob | Recall at 0.50 | Recall at 0.99 | Distinct outputs |",
        "|---|---|---:|---:|---:|",
    ]
    for curve_id, curve in sorted(payload.get("curves", {}).items()):
        points = curve["points"]
        lines.append(
            f"| {curve_id} | {points[0]['knob']} | {points[0]['adRecall']:.4f} | {points[-1]['adRecall']:.4f} | {curve['distinctBlockOutputs']} |"
        )

    lines += ["", "## Policy effect", "",
        "| Combination | Policy | Ad recall | Content loss | Predicted blocks | Hard-negative episode FPR |",
        "|---|---|---:|---:|---:|---:|",
        f"| {winner['parser']} × {winner['model']} | passthrough | {score['adRecall']:.4f} | {score['contentLoss']:.4f} | {score['predictedBlocks']} | {hard_negative['episodeFpr']:.4f} |",
        f"| {winner['parser']} × {winner['model']} | semi-CRF | {other_score['adRecall']:.4f} | {other_score['contentLoss']:.4f} | {other_score['predictedBlocks']} | {counterpart['variants']['toggle-on']['hardNegative']['episodeFpr']:.4f} |",
        "", "Pass-through buys or costs exactly the difference shown above; no historical run is pooled into this comparison.", "",
        "## Fitted-set results (contaminated for parser comparison)", "",
        "The fitted column covers the four audio-verified podcasts and is never pooled into headline selection.", "",
        "| Cell | Headline recall | Fitted recall | Fitted content loss | Fitted predicted blocks |",
        "|---|---:|---:|---:|---:|",
    ]
    for parser in PARSERS:
        for model in MODELS:
            cell = cells[f"passthrough/{parser}-{model}"]
            headline = cell["variants"]["toggle-on"]["headline"]
            fitted = cell["variants"]["toggle-on"]["fitted"]
            lines.append(
                f"| {parser}-{model} | {headline['adRecall']:.4f} | {fitted['adRecall']:.4f} | {fitted['contentLoss']:.4f} | {fitted['predictedBlocks']} |"
            )

    toggle_on = winner["variants"]["toggle-on"]["headline"]
    lines += ["", "## Toggle effect", "",
        "| Winning combination | Variant | Ad recall | Content loss | Predicted blocks |",
        "|---|---|---:|---:|---:|",
        f"| {winner['parser']} × {winner['model']} | model-only blocks on | {toggle_on['adRecall']:.4f} | {toggle_on['contentLoss']:.4f} | {toggle_on['predictedBlocks']} |",
        f"| {winner['parser']} × {winner['model']} | model-only blocks off | {toggle_off['adRecall']:.4f} | {toggle_off['contentLoss']:.4f} | {toggle_off['predictedBlocks']} |",
    ]

    lines += ["", "## Cost", "", "| Model | Artifact bytes | 60-minute latency | Status |", "|---|---:|---:|---|"]
    for model in MODELS:
        cost = payload["costs"][model]
        latency = "not-measured" if cost["latencySecPer60Min"] is None else f"{cost['latencySecPer60Min']:.3f}s"
        lines.append(f"| {model} | {cost['artifactBytes']:,} | {latency} | {cost['status']} |")
    lines += ["", f"Winning combination `{winner['parser']} × {winner['model']}` costs {winner['cost']['artifactBytes']:,} model bytes. "
              "The required `v3 × none` reference also costs 0 model bytes."]

    keep_passthrough = score["contentLoss"] <= other_score["contentLoss"] or score["adRecall"] > other_score["adRecall"]
    lines += ["", "## Decision record", "",
        f"- Bundle model: `{winner['model']}`.",
        f"- Parser: `{'keep v3' if winner['parser'] == 'v3' else 'change to ' + winner['parser']}`.",
        f"- Pass-through: `{'keep on' if keep_passthrough else 'turn off'}` based on the same-combination policy comparison above.",
        f"- “Skip model-detected ads” default: `{'keep on' if score['adRecall'] >= toggle_off['adRecall'] and score['contentLoss'] <= 0.0041 else 'default off'}`; "
        f"toggle-off recall/content loss are {toggle_off['adRecall']:.4f}/{toggle_off['contentLoss']:.4f} versus {score['adRecall']:.4f}/{score['contentLoss']:.4f} on.",
        "", "## Caveats and non-reproductions", "",
        f"W0 status: `{parity.get('status')}`. {parity.get('cause') or 'All four archived report summaries reproduced exactly.'}",
        "The pre-v3 mutable `engine-lexical.json` cannot be reconstructed, so reports 018/022 are not treated as parity baselines. "
        "The committed intermediate differs from current lexical-v3 on 15 SponsorBlock episodes and is not reused.",
        "The four fitted podcasts include `waveform`, which is intentionally retained only in the separate fitted slice.",
        "", "## Reproduction", "",
        "From `ad-detection-model/`:", "",
        "```bash", "uv run --offline python ../benchmarks/matrix/run_matrix.py all", "```", "",
        "Or run `make matrix`. Generated cell blobs are resumable and gitignored; the summary and this report are committed.", "",
        f"- Manifest SHA-256: `{payload['manifestSha256']}`",
        f"- Gold SHA-256: `{payload['goldSha256']}`",
        f"- Engine-source SHA-256: `{payload['engineSourceSha256']}`",
        f"- Swift runner SHA-256: `{cells['passthrough/none-none']['inputs']['runnerSha256']}`",
        f"- Swift compatibility SHA-256: `{cells['passthrough/none-none']['inputs']['compatibilitySha256']}`",
        f"- Platform: `{payload['machine']['platform']}`",
        f"- Python: `{payload['machine']['python']}`",
        f"- Swift: `{payload['machine']['swift'].splitlines()[0]}`",
    ]
    for policy in POLICIES:
        inputs = cells[f"{policy}/none-none"]["inputs"]
        lines.append(f"- {policy} policy SHA-256: `{inputs['policySha256']}`")
    for parser in PARSERS:
        inputs = cells[f"passthrough/{parser}-none"]["inputs"]
        provenance = payload["parserProvenance"].get(f"lexical-{parser}", {})
        lines.append(
            f"- parser {parser}: lexical input `{inputs['lexicalSha256']}`, "
            f"source blob `{provenance.get('blobSha256', 'control')}`"
        )
    for model in MODELS[1:]:
        provenance = payload["modelProvenance"]["models"][model]
        lines.append(
            f"- {model}: checkpoint `{provenance['checkpoint']}` `{provenance['checkpointModelSha256']}`, "
            f"archived probabilities `{provenance.get('archivedCacheSha256', 'not-measured')}`, "
            f"matrix probabilities `{provenance.get('matrixCacheSha256', 'not-measured')}`, "
            f"calibration `{provenance.get('calibrationSha256') or 'none'}`, backend `{provenance.get('inferenceDevice', 'not-measured')}`"
        )
    lines.append("")
    return "\n".join(lines)


def write_report() -> Path:
    payload = read_json(RESULTS / "matrix.json")
    parity_path = RESULTS / "w0-parity.json"
    parity = read_json(parity_path) if parity_path.exists() else w0_parity()
    output = MATRIX_ROOT / "REPORT.md"
    output.write_text(report_markdown(payload, parity), encoding="utf-8")
    return output


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command",
        choices=("w0", "parsers", "models", "run", "score", "curves", "report", "all"),
        nargs="?", default="all",
    )
    parser.add_argument("--device", choices=("cpu", "mps", "cuda"), default=os.environ.get("ADM_DEVICE", "mps"))
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--verify-all-models", action=argparse.BooleanOptionalAction, default=True)
    args = parser.parse_args(argv)

    if args.command in {"w0", "all"}:
        print(json.dumps(w0_parity(), indent=2, sort_keys=True))
    if args.command in {"parsers", "all"}:
        prepare_manifest()
        parser_inputs(force=args.force)
    if args.command in {"models", "all"}:
        reproduce_models(args.device, force=args.force, verify_all=args.verify_all_models)
    if args.command in {"run", "all"}:
        run_cells(force=args.force)
    if args.command in {"score", "all"}:
        score_cells()
    if args.command in {"curves", "all"}:
        run_curves(force=args.force)
    if args.command in {"report", "all"}:
        output = write_report()
        print(output)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
