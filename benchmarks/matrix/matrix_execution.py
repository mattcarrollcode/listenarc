"""Compiled-engine, cache, matrix-cell, and threshold-curve execution."""

from __future__ import annotations

import copy
import math
import shutil
import subprocess
import time
from pathlib import Path
from typing import Any, Callable, Mapping

if __package__:
    from .matrix_inputs import (
        existing_model_inputs,
        parser_inputs,
        prepare_manifest,
    )
    from .matrix_io import (
        GENERATED,
        GOLD,
        MODEL_ROOT,
        PARSER_COMMITS,
        PARSERS,
        POLICIES,
        REPOSITORY,
        RESULTS,
        SHIPPED_POLICY,
        THRESHOLDS,
        MODELS,
        MatrixError,
        import_admodel,
        read_json,
        relative,
        sha256,
        stable_hash,
        write_json,
    )
else:
    from matrix_inputs import existing_model_inputs, parser_inputs, prepare_manifest
    from matrix_io import (
        GENERATED,
        GOLD,
        MODEL_ROOT,
        PARSER_COMMITS,
        PARSERS,
        POLICIES,
        REPOSITORY,
        RESULTS,
        SHIPPED_POLICY,
        THRESHOLDS,
        MODELS,
        MatrixError,
        import_admodel,
        read_json,
        relative,
        sha256,
        stable_hash,
        write_json,
    )


def cache_matches(
    receipt: Mapping[str, Any],
    *,
    signature_field: str,
    expected_signature: str,
    output: Path,
    output_field: str | None = None,
    hash_file: Callable[[Path], str] | None = None,
) -> bool:
    if not output.exists() or receipt.get(signature_field) != expected_signature:
        return False
    if output_field is None:
        return True
    if hash_file is None:
        raise ValueError("hash_file is required when output_field is checked")
    return receipt.get(output_field) == hash_file(output)


def policies() -> dict[str, Path]:
    shipped = read_json(SHIPPED_POLICY)
    if (
        shipped.get("policyVersion") != "engine-v1-passthrough"
        or shipped.get("passthrough") is not True
    ):
        raise MatrixError(
            "shipped policy is not the preregistered engine-v1-passthrough"
        )
    values = {"passthrough": shipped, "semicrf": copy.deepcopy(shipped)}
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
    from admodel.v3_engine_bridge import engine_package_inputs

    return engine_package_inputs(REPOSITORY)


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
        if cache_matches(
            receipt,
            signature_field="engineSourceSha256",
            expected_signature=source_sha,
            output=executable,
        ):
            return executable
    build.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    import_admodel()
    from admodel.v3_engine_bridge import _compile_engine

    built = _compile_engine(REPOSITORY, build / "swiftpm")
    shutil.copyfile(built, executable)
    elapsed = time.monotonic() - started
    write_json(
        receipt_path,
        {
            "policyMode": policy_name,
            "engineSourceSha256": source_sha,
            "sources": [relative(path) for path in swift_sources()],
            "compileWallClockSeconds": elapsed,
            "executableSha256": sha256(executable),
        },
    )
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
        "runnerSha256": sha256(
            REPOSITORY / "benchmarks/scripts/ad_engine_w7_main.swift"
        ),
        "compatibilitySha256": sha256(
            REPOSITORY / "benchmarks/scripts/ad_engine_w7_compat.swift"
        ),
    }
    signature = stable_hash(inputs)
    if not force and engine.exists() and cell.exists():
        previous = read_json(cell)
        if cache_matches(
            previous,
            signature_field="inputSignature",
            expected_signature=signature,
            output=engine,
            output_field="outputSha256",
            hash_file=sha256,
        ):
            print(f"reuse {policy_name:11} {parser_name}-{model_name}")
            return cell
    started = time.monotonic()
    subprocess.run(
        [
            str(executable),
            "--root",
            str(REPOSITORY),
            "--manifest",
            str(manifest),
            "--top100-lexical",
            str(lexical),
            "--gold-lexical",
            str(lexical),
            "--policy",
            str(policy),
            "--probabilities",
            str(probabilities),
            "--model-calibrated",
            "true",
            "--emit-model-only",
            "true",
            "--output",
            str(engine),
        ],
        cwd=REPOSITORY,
        check=True,
    )
    elapsed = time.monotonic() - started
    output_sha = sha256(engine)
    write_json(
        cell,
        {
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
        },
    )
    print(
        f"ran   {policy_name:11} {parser_name}-{model_name} "
        f"{elapsed:6.2f}s {output_sha}"
    )
    return cell


def run_cells(force: bool = False) -> list[Path]:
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
        raise MatrixError(
            "production engine sources changed while compiling; rerun on a stable tree"
        )
    cells = []
    for policy_name in POLICIES:
        for parser_name in PARSERS:
            for model_name in MODELS:
                cells.append(
                    run_cell(
                        policy_name,
                        parser_name,
                        model_name,
                        executable=executables[policy_name],
                        manifest=manifest,
                        lexical_source=lexical[parser_name],
                        probabilities=probability[model_name],
                        policy=policy_paths[policy_name],
                        force=force,
                    )
                )
    for policy_name in POLICIES:
        control = read_json(GENERATED / policy_name / "none-none/engine.json")
        if any(row.get("blocks") for row in control.get("episodes", [])):
            raise MatrixError(f"{policy_name}: none/none control emitted blocks")
    return cells


def finalist_combinations(payload: Mapping[str, Any]) -> list[tuple[str, str]]:
    primary = [
        value for value in payload["cells"].values()
        if value["policy"] == "passthrough"
    ]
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
    # Local import keeps the dependency direction acyclic while letting the
    # execution stage reuse the scoring boundary for each generated point.
    if __package__:
        from .matrix_scoring import (
            gold_blocks,
            hard_negative_metrics,
            manifest_metadata,
            output_episodes,
            score_slice,
            slug_sets,
        )
    else:
        from matrix_scoring import (
            gold_blocks,
            hard_negative_metrics,
            manifest_metadata,
            output_episodes,
            score_slice,
            slug_sets,
        )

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
            directory = (
                GENERATED / "curves" / policy_name / f"{parser_name}-{model_name}"
            )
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
                varied["policyVersion"] = (
                    f"{base_policy['policyVersion']}-matrix-curve-{threshold:.4f}"
                )
                varied_policy = directory / f"policy-{threshold:.4f}.json"
                output = directory / f"engine-{threshold:.4f}.json"
                write_json(varied_policy, varied)
                if force or not output.exists():
                    subprocess.run(
                        [
                            str(executable),
                            "--root",
                            str(REPOSITORY),
                            "--manifest",
                            str(manifest),
                            "--top100-lexical",
                            str(lexical),
                            "--gold-lexical",
                            str(lexical),
                            "--policy",
                            str(varied_policy),
                            "--probabilities",
                            str(probability_paths[model_name]),
                            "--model-calibrated",
                            "true",
                            "--emit-model-only",
                            "true",
                            "--output",
                            str(output),
                        ],
                        cwd=REPOSITORY,
                        check=True,
                    )
                episodes = output_episodes(output)
                headline = score_slice(
                    episodes, slices["headline"], "toggle-on", gold, metadata
                )
                hard_negative = hard_negative_metrics(
                    episodes,
                    slices["hardNegative"],
                    "toggle-on",
                    metadata,
                )
                signature = stable_hash(
                    {
                        slug: episodes[slug].get("blocks", [])
                        for slug in sorted(episodes)
                    }
                )
                block_signatures.add(signature)
                rows.append(
                    {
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
                    }
                )
                print(
                    f"curve {curve_id} threshold={threshold:.2f} "
                    f"recall={headline['adRecall']:.4f}"
                )
            varies = len(block_signatures) > 1
            status = (
                "measured"
                if varies
                else ("not-applicable" if model_name == "none" else "failed-flat")
            )
            if status == "failed-flat":
                raise MatrixError(
                    f"{curve_id}: all nine curve points are identical; wrong policy knob"
                )
            curves[curve_id] = {
                "status": status,
                "reason": (
                    "parser-only cells have no model threshold to sweep"
                    if status == "not-applicable"
                    else None
                ),
                "points": rows,
                "distinctBlockOutputs": len(block_signatures),
            }
    payload["curves"] = curves
    payload["finalists"] = [
        f"{parser}-{model}" for parser, model in combinations
    ]
    write_json(result_path, payload)
    return payload
