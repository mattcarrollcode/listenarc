from __future__ import annotations

from admodel import v3_corpus, v3_evaluate
from admodel import v3_corpus_acquisition as acquisition
from admodel import v3_corpus_cli as corpus_cli
from admodel import v3_corpus_manifest as manifest
from admodel import v3_corpus_normalization as normalization
from admodel import v3_corpus_validation as corpus_validation
from admodel import v3_evaluate_cli as evaluate_cli
from admodel import v3_evaluate_metrics as metrics
from admodel import v3_evaluate_receipts as receipts
from admodel import v3_evaluate_validation as evaluate_validation


def test_corpus_facade_preserves_focused_boundary_exports() -> None:
    assert v3_corpus.ImmutableRawCache is acquisition.ImmutableRawCache
    assert v3_corpus.fetch_candidates is acquisition.fetch_candidates
    assert v3_corpus.parse_transcript_payload is normalization.parse_transcript_payload
    assert v3_corpus.build_timeline is normalization.build_timeline
    assert v3_corpus.preflight_candidate is corpus_validation.preflight_candidate
    assert v3_corpus.validate_dataset is manifest.validate_dataset
    assert v3_corpus.deduplicate_sponsor_reads is manifest.deduplicate_sponsor_reads
    assert v3_corpus.freeze_json_manifest is manifest.freeze_json_manifest


def test_evaluator_facade_preserves_focused_boundary_exports() -> None:
    assert v3_evaluate.load_frozen_manifest is evaluate_validation.load_frozen_manifest
    assert v3_evaluate.load_prediction_artifact is evaluate_validation.load_prediction_artifact
    assert v3_evaluate.evaluate_curve is metrics.evaluate_curve
    assert v3_evaluate.gate_verdict is metrics.gate_verdict
    assert v3_evaluate.claim_one_shot is receipts.claim_one_shot
    assert v3_evaluate.run_b0 is evaluate_cli.run_b0
    assert v3_evaluate.run_final is evaluate_cli.run_final


def test_compatibility_cli_parsers_keep_commands_and_flags(capsys) -> None:
    try:
        corpus_cli.command_main(["--help"])
    except SystemExit as exc:
        assert exc.code == 0
    else:  # pragma: no cover - argparse help always exits.
        raise AssertionError("corpus --help did not exit")
    corpus_help = capsys.readouterr().out
    assert "{discover,fetch,preflight,build,freeze,validate,report,all}" in corpus_help
    evaluation_parser = evaluate_cli.build_parser()
    assert evaluation_parser.parse_args(
        ["verify-manifest", "--manifest", "fixture.json"]
    ).command == "verify-manifest"
