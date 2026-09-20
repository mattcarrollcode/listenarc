from __future__ import annotations

import json
import inspect
from pathlib import Path

import pytest

import matrix_execution
import matrix_inputs
import matrix_reporting
import matrix_scoring
import run_matrix
from matrix_execution import cache_matches
from matrix_inputs import MatrixInputError, require_unique_rows, transcript_segments, validate_probabilities
from matrix_io import stable_hash
from matrix_io import read_json, write_json, sha256, relative, REPOSITORY
from matrix_reporting import matrix_markdown
from matrix_scoring import complement_pairs, intersect_pairs, pairs_length


def test_archived_stages_fail_before_creating_outputs(monkeypatch):
    def forbidden(*args, **kwargs):
        pytest.fail("Archived acquisition/inference must never run")
    monkeypatch.setattr(run_matrix, "reproduce_models", forbidden)
    monkeypatch.setattr(run_matrix, "prepare_manifest", forbidden)
    for command in ("models", "parsers", "all"):
        with pytest.raises(SystemExit) as failure:
            run_matrix.main([command])
        assert failure.value.code == 2
    monkeypatch.setattr(run_matrix, "write_report", lambda: "saved historical report")
    assert run_matrix.main([]) == 0


def test_artifact_helpers_work_without_the_retired_model_package(tmp_path):
    import hashlib
    target = tmp_path / "nested/receipt.json"
    write_json(target, {"sha256": "fixture", "values": [1, 2]})
    assert read_json(target) == {"sha256": "fixture", "values": [1, 2]}
    before = target.read_bytes()
    assert sha256(target) == hashlib.sha256(before).hexdigest()
    assert relative(REPOSITORY / "benchmarks/matrix") == "benchmarks/matrix"
    assert relative(target) == str(target.resolve())
    with pytest.raises(ValueError):
        write_json(target, {"nonfinite": float("nan")})
    assert target.read_bytes() == before
    assert list(target.parent.iterdir()) == [target]


def test_manifest_and_probability_validation_are_hermetic(tmp_path: Path) -> None:
    rows = require_unique_rows([{"slug": "a"}, {"slug": "b"}], expected_count=2)
    assert [row["slug"] for row in rows] == ["a", "b"]
    transcript = tmp_path / "transcript.json"
    transcript.write_text(json.dumps({"segments": [{"text": "hello"}]}), encoding="utf-8")
    assert transcript_segments(json.loads(transcript.read_text()), transcript) == [{"text": "hello"}]
    validate_probabilities("v-test", {"a": [0.0], "b": [0.5, 1.0]}, {"a": 1, "b": 2}, expected_total=3)

    with pytest.raises(MatrixInputError, match="invalid probability"):
        validate_probabilities("v-test", {"a": [float("nan")]}, {"a": 1}, expected_total=1)


def test_execution_cache_binds_signature_and_output_hash(tmp_path: Path) -> None:
    output = tmp_path / "engine.json"
    output.write_bytes(b"result")
    receipt = {"inputSignature": "inputs", "outputSha256": "digest"}
    assert cache_matches(
        receipt,
        signature_field="inputSignature",
        expected_signature="inputs",
        output=output,
        output_field="outputSha256",
        hash_file=lambda _: "digest",
    )
    assert not cache_matches(
        receipt,
        signature_field="inputSignature",
        expected_signature="changed",
        output=output,
    )


def test_scoring_and_report_helpers_preserve_contract() -> None:
    assert intersect_pairs([(0, 4), (8, 10)], [(2, 9)]) == [(2, 4), (8, 9)]
    assert complement_pairs([(2, 4), (8, 12)], 10) == [(0.0, 2), (4, 8)]
    assert pairs_length([(2, 4), (8, 9)]) == 3
    cell = {
        "variants": {"toggle-on": {"headline": {"adRecall": 0.5, "contentLoss": 0.25}, "hardNegative": {"episodeFpr": 0.1}}},
        "gateFailures": [],
    }
    lines = matrix_markdown(
        {"cells": {"policy/parser-model": cell}},
        "policy",
        parsers=("parser",),
        models=("model",),
    )
    assert lines[4] == "| Parser \\ Model | model |"
    assert lines[6] == "| parser | 0.5000 / 0.2500 / 0.1000 |"


def test_runner_is_thin_orchestration_with_compatible_stage_exports() -> None:
    assert run_matrix.prepare_manifest is matrix_inputs.prepare_manifest
    assert run_matrix.run_cells is matrix_execution.run_cells
    assert run_matrix.score_cells is matrix_scoring.score_cells
    assert run_matrix.report_markdown is matrix_reporting.report_markdown
    assert run_matrix.transcript_segments is matrix_inputs.validated_transcript
    locally_defined = {
        name
        for name, function in inspect.getmembers(run_matrix, inspect.isfunction)
        if function.__module__ == run_matrix.__name__
    }
    assert locally_defined == {"main"}
    assert len(inspect.getsource(run_matrix).splitlines()) < 150


def test_report_generation_is_byte_exact_with_frozen_report() -> None:
    root = Path(__file__).resolve().parent
    payload = json.loads((root / "results/matrix.json").read_text(encoding="utf-8"))
    parity = json.loads((root / "results/w0-parity.json").read_text(encoding="utf-8"))
    rendered = matrix_reporting.report_markdown(payload, parity)
    assert rendered.encode() == (root / "REPORT.md").read_bytes()


def test_stored_cell_signature_retains_all_historical_source_digests() -> None:
    root = Path(__file__).resolve().parent
    receipt_path = root / "generated/passthrough/none-none/cell.json"
    if not receipt_path.exists():
        pytest.skip("matrix cells have not been generated")
    receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
    assert {"engineSourceSha256", "runnerSha256", "compatibilitySha256"} <= set(
        receipt["inputs"]
    )
    assert stable_hash(receipt["inputs"]) == receipt["inputSignature"]
