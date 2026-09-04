"""Hermetic validation primitives for matrix manifests and inference input."""

from __future__ import annotations

import math
import sys
from pathlib import Path
from typing import Any, Mapping, Sequence

if __package__:
    from .matrix_io import (
        FITTED_SLUGS,
        GENERATED,
        MANIFEST,
        MODEL_CALIBRATION,
        MODEL_CHECKPOINTS,
        MODEL_ROOT,
        MODELS,
        MATRIX_ROOT,
        PARSERS,
        REPOSITORY,
        MatrixError,
        import_admodel,
        read_json,
        relative,
        sha256,
        write_json,
    )
else:
    from matrix_io import (
        FITTED_SLUGS,
        GENERATED,
        MANIFEST,
        MODEL_CALIBRATION,
        MODEL_CHECKPOINTS,
        MODEL_ROOT,
        MODELS,
        MATRIX_ROOT,
        PARSERS,
        REPOSITORY,
        MatrixError,
        import_admodel,
        read_json,
        relative,
        sha256,
        write_json,
    )


class MatrixInputError(ValueError):
    pass


def require_unique_rows(
    rows: Sequence[Mapping[str, Any]],
    *,
    expected_count: int,
    key: str = "slug",
) -> list[dict[str, Any]]:
    copied = [dict(row) for row in rows]
    identities = {str(row.get(key, "")) for row in copied}
    if "" in identities or len(copied) != expected_count or len(identities) != expected_count:
        raise MatrixInputError(
            f"corpus must contain {expected_count} unique rows, got {len(copied)}"
        )
    return copied


def transcript_segments(payload: Any, path: Path) -> list[dict[str, Any]]:
    segments = payload.get("segments") if isinstance(payload, Mapping) else payload
    if not isinstance(segments, list) or any(not isinstance(row, Mapping) for row in segments):
        raise MatrixInputError(f"transcript has no segment list: {path}")
    return [dict(value) for value in segments]


def validate_probabilities(
    model: str,
    payload: Mapping[str, Any],
    expected_line_counts: Mapping[str, int],
    *,
    expected_total: int,
) -> None:
    missing = sorted(set(expected_line_counts) - set(payload))
    if missing:
        raise MatrixInputError(
            f"{model}: probability cache is missing {len(missing)} episodes: {missing}"
        )
    total = 0
    for slug, count in expected_line_counts.items():
        values = payload.get(slug)
        if not isinstance(values, list) or len(values) != count:
            raise MatrixInputError(f"{model}/{slug}: expected {count} probabilities")
        if any(
            not isinstance(value, (int, float))
            or not math.isfinite(float(value))
            or not 0 <= float(value) <= 1
            for value in values
        ):
            raise MatrixInputError(f"{model}/{slug}: invalid probability")
        total += len(values)
    if total != expected_total:
        raise MatrixInputError(
            f"{model}: expected {expected_total} line probabilities, got {total}"
        )


def frozen_manifest():
    import_admodel()
    from admodel.v3_evaluate import load_frozen_manifest

    return load_frozen_manifest(MANIFEST)


def corpus_rows() -> list[dict[str, Any]]:
    manifest = frozen_manifest()
    rows = [dict(row) | {"partition": "test"} for row in manifest.rows("test")]
    rows += [
        dict(row) | {"partition": "hard_negative"}
        for row in manifest.rows("hard_negative")
    ]
    try:
        rows = require_unique_rows(rows, expected_count=57)
    except MatrixInputError as exc:
        raise MatrixError(str(exc).replace("corpus", "frozen corpus", 1)) from exc
    return sorted(rows, key=lambda row: str(row["slug"]))


def transcript_for(row: Mapping[str, Any]) -> tuple[Path, str, str]:
    slug = str(row["slug"])
    if slug in FITTED_SLUGS:
        path = REPOSITORY / f"benchmarks/data/transcripts/{slug}.json"
        # The Swift harness derives its data root by walking three parents up
        # from the generated manifest: benchmarks/.
        return path, f"data/transcripts/{slug}.json", "gold"
    path = MODEL_ROOT / f"data/normalized/v3/transcripts/{slug}.json"
    return (
        path,
        f"../ad-detection-model/data/normalized/v3/transcripts/{slug}.json",
        "v3-youtube",
    )


def validated_transcript(path: Path) -> list[dict[str, Any]]:
    try:
        return transcript_segments(read_json(path), path)
    except MatrixInputError as exc:
        raise MatrixError(str(exc)) from exc


def prepare_manifest() -> Path:
    output = GENERATED / "engine-episodes.json"
    rows = []
    for source in corpus_rows():
        transcript, transcript_value, engine_source = transcript_for(source)
        if not transcript.exists():
            raise MatrixError(f"missing frozen transcript: {transcript}")
        segments = validated_transcript(transcript)
        expected = source.get("lineCount")
        if expected is not None and len(segments) != int(expected):
            raise MatrixError(
                f"{source['slug']}: expected {expected} lines, got {len(segments)}"
            )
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
    return __import__(f"parsers.lexical_{version}", fromlist=["detect"])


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
                segments = validated_transcript(transcript)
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
        print(
            f"parser={parser_name:4} episodes=57 blocks={count:4} "
            f"sha256={sha256(output)}"
        )
        results[parser_name] = output
    return results


def zero_probabilities(force: bool = False) -> Path:
    output = GENERATED / "inputs/probabilities/none.json"
    if output.exists() and not force:
        return output
    payload = {}
    for row in corpus_rows():
        transcript, _, _ = transcript_for(row)
        payload[str(row["slug"])] = [0.0] * len(validated_transcript(transcript))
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
        calibration = (
            MODEL_ROOT / MODEL_CALIBRATION[model]
            if model in MODEL_CALIBRATION
            else None
        )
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
    counts = {}
    for row in corpus_rows():
        slug = str(row["slug"])
        transcript, _, _ = transcript_for(row)
        counts[slug] = len(validated_transcript(transcript))
    try:
        validate_probabilities(model, payload, counts, expected_total=137_997)
    except MatrixInputError as exc:
        raise MatrixError(str(exc)) from exc


def infer_payload(
    model: str, rows: Sequence[Mapping[str, Any]], device: str
) -> dict[str, list[float]]:
    import_admodel()
    from admodel.infer import load_tokenizer_and_model, predict_windows
    from admodel.schema import read_transcript
    from admodel.v3_calibration import apply_calibration, read_calibration

    checkpoint = MODEL_ROOT / MODEL_CHECKPOINTS[model]
    tokenizer, trained = load_tokenizer_and_model(checkpoint, device=device)
    calibration_path = (
        MODEL_ROOT / MODEL_CALIBRATION[model]
        if model in MODEL_CALIBRATION
        else None
    )
    mapping = read_calibration(calibration_path) if calibration_path else None
    result: dict[str, list[float]] = {}
    for index, row in enumerate(rows, 1):
        slug = str(row["slug"])
        path, _, _ = transcript_for(row)
        transcript = read_transcript(path, slug)
        _, probabilities = predict_windows(
            transcript.lines,
            tokenizer,
            trained,
            max_tokens=512,
            stride=256,
            device=device,
        )
        values = [
            float(probabilities.get(line.index, 0.0)) for line in transcript.lines
        ]
        result[slug] = (
            apply_calibration(mapping, values) if mapping is not None else values
        )
        print(f"model={model} inference {index}/{len(rows)} {slug}", flush=True)
    return result


def reproduce_models(
    device: str, force: bool = False, verify_all: bool = True
) -> dict[str, Path]:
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
            not force
            and output.exists()
            and previous_model.get("status") == "measured"
            and int(previous_model.get("bitExactEpisodesVerified", 0))
            >= archived_episode_count
        ):
            validate_probability_payload(model, read_json(output))
            previous_model.setdefault(
                "inferenceDevice", "cpu" if model == "v2" else device
            )
            receipt["models"][model] = previous_model
            paths[model] = output
            print(f"model={model} reuse verified cache {sha256(output)}")
            continue
        model_device = "cpu" if model == "v2" else device
        inference_rows = rows if verify_all else missing_rows
        reproduced = (
            infer_payload(model, inference_rows, model_device)
            if inference_rows
            else {}
        )
        mismatches = []
        for slug, values in reproduced.items():
            if slug in archived and values != archived[slug]:
                max_difference = max(
                    abs(a - b) for a, b in zip(values, archived[slug])
                )
                mismatches.append(
                    {"slug": slug, "maxAbsDifference": max_difference}
                )
        if mismatches:
            receipt["models"][model]["status"] = "not-measured"
            receipt["models"][model]["reason"] = (
                "checkpoint did not reproduce archived probability cache bit-exactly"
            )
            receipt["models"][model]["mismatches"] = mismatches[:20]
            receipt["models"][model]["inferenceDevice"] = model_device
            write_json(receipt_path, receipt)
            raise MatrixError(f"{model}: checkpoint/cache mismatch: {mismatches[0]}")
        combined = dict(archived)
        combined.update(
            {slug: values for slug, values in reproduced.items() if slug not in archived}
        )
        validate_probability_payload(model, combined)
        if force or not output.exists() or read_json(output) != combined:
            write_json(output, combined)
        receipt["models"][model].update(
            {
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
            }
        )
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
