#!/usr/bin/env python3
"""Archived parser × model matrix. Historical reports remain readable."""

from __future__ import annotations

import argparse
import json
import os
import sys
from typing import Sequence

if __package__:
    from .matrix_execution import (
        cache_matches, compile_engine, engine_source_sha, finalist_combinations,
        policies, run_cell, run_cells, run_curves, swift_sources,
    )
    from .matrix_inputs import (
        checkpoint_metadata, corpus_rows, existing_model_inputs, frozen_manifest,
        infer_payload, model_input_path, parser_inputs, parser_module,
        prepare_manifest, reproduce_models, source_probability_path,
        transcript_for, validated_transcript as transcript_segments,
        validate_probability_payload, zero_probabilities,
    )
    from .matrix_io import (
        FITTED_SLUGS, GENERATED, GOLD, MANIFEST, MATRIX_ROOT, MODEL_CALIBRATION,
        MODEL_CHECKPOINTS, MODEL_ROOT, MODELS, PARSER_COMMITS, PARSERS, POLICIES,
        REPOSITORY, RESULTS, SHIPPED_POLICY, THRESHOLDS, MatrixError,
        import_admodel, read_json, relative, sha256, stable_hash, write_json,
    )
    from .matrix_reporting import (
        format_number, matrix_markdown, report_markdown, write_report,
    )
    from .matrix_scoring import (
        attribution, calibration_ece, choose_winner, complement_pairs,
        failure_example, gate_failures, gold_blocks, hard_negative_metrics,
        intersect_pairs, interval_pairs, manifest_metadata, model_costs,
        output_episodes, pairs_length, score_cells, score_slice, selected_blocks,
        slug_sets, w0_parity,
    )
else:
    from matrix_execution import (
        cache_matches, compile_engine, engine_source_sha, finalist_combinations,
        policies, run_cell, run_cells, run_curves, swift_sources,
    )
    from matrix_inputs import (
        checkpoint_metadata, corpus_rows, existing_model_inputs, frozen_manifest,
        infer_payload, model_input_path, parser_inputs, parser_module,
        prepare_manifest, reproduce_models, source_probability_path,
        transcript_for, validated_transcript as transcript_segments,
        validate_probability_payload, zero_probabilities,
    )
    from matrix_io import (
        FITTED_SLUGS, GENERATED, GOLD, MANIFEST, MATRIX_ROOT, MODEL_CALIBRATION,
        MODEL_CHECKPOINTS, MODEL_ROOT, MODELS, PARSER_COMMITS, PARSERS, POLICIES,
        REPOSITORY, RESULTS, SHIPPED_POLICY, THRESHOLDS, MatrixError,
        import_admodel, read_json, relative, sha256, stable_hash, write_json,
    )
    from matrix_reporting import (
        format_number, matrix_markdown, report_markdown, write_report,
    )
    from matrix_scoring import (
        attribution, calibration_ece, choose_winner, complement_pairs,
        failure_example, gate_failures, gold_blocks, hard_negative_metrics,
        intersect_pairs, interval_pairs, manifest_metadata, model_costs,
        output_episodes, pairs_length, score_cells, score_slice, selected_blocks,
        slug_sets, w0_parity,
    )

sys.dont_write_bytecode = True


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command",
        choices=("w0", "parsers", "models", "run", "score", "curves", "report", "all"),
        nargs="?",
        default="report",
    )
    parser.add_argument(
        "--device", choices=("cpu", "mps", "cuda"),
        default=os.environ.get("ADM_DEVICE", "mps"),
    )
    parser.add_argument("--force", action="store_true")
    parser.add_argument(
        "--verify-all-models",
        action=argparse.BooleanOptionalAction,
        default=True,
    )
    args = parser.parse_args(argv)

    if args.command != "report":
        parser.error("This matrix's acquisition/inference stages are archived: their admodel package and corpus were retired. "
                     "Read benchmarks/matrix/README.md; use the current quality evaluation and replay workflows.")

    if args.command in {"w0", "all"}:
        print(json.dumps(w0_parity(), indent=2, sort_keys=True))
    if args.command in {"parsers", "all"}:
        prepare_manifest()
        parser_inputs(force=args.force)
    if args.command in {"models", "all"}:
        reproduce_models(
            args.device, force=args.force, verify_all=args.verify_all_models
        )
    if args.command in {"run", "all"}:
        run_cells(force=args.force)
    if args.command in {"score", "all"}:
        score_cells()
    if args.command in {"curves", "all"}:
        run_curves(force=args.force)
    if args.command in {"report", "all"}:
        print(write_report())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
