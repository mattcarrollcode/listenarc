import json
from pathlib import Path

import pytest

from admodel.dataset import TokenExample, assert_v2_training_invariants
from admodel.fuse import select_threshold_v2
from admodel.novelty import compute_novelty, corpus_gate
from admodel.schema import AdBlock, SchemaError, Transcript, TranscriptLine
from admodel.v2 import interval_iou, validate_label_entry


def _transcript() -> Transcript:
    return Transcript(
        "ep",
        tuple(TranscriptLine(i, i * 5.0, (i + 1) * 5.0, f"line {i}") for i in range(8)),
        40.0,
    )


def _entry(**overrides):
    value = {
        "slug": "ep",
        "labeler": "sonnet-manual-read",
        "protocolSha": "a" * 64,
        "labeledAt": "2026-08-26T12:00:00Z",
        "adFree": False,
        "linesRead": 8,
        "passBFindings": 0,
        "blocks": [{
            "startLine": 1,
            "endLine": 3,
            "startSec": 5.0,
            "endSec": 20.0,
            "category": "hostReadSponsor",
            "advertisers": ["Acme"],
            "announced": False,
            "foundInPass": "A",
            "confidence": 0.9,
            "rationale": "The host shifts into a second-person product pitch and says the service saves you time.",
        }],
    }
    value.update(overrides)
    return value


def test_v2_validator_accepts_derived_boundaries():
    result = validate_label_entry(_entry(), _transcript(), expected_protocol=None)
    assert result["blocks"][0]["startSec"] == 5.0


@pytest.mark.parametrize(
    "mutator",
    [
        lambda block: block.update(startLine=99),
        lambda block: block.update(startLine=4, endLine=3),
        lambda block: block.update(startSec=4.0),
    ],
)
def test_v2_validator_rejects_bad_index_order_and_seconds(mutator):
    entry = _entry()
    mutator(entry["blocks"][0])
    with pytest.raises(SchemaError):
        validate_label_entry(entry, _transcript(), expected_protocol=None)


def test_v2_validator_rejects_unsorted_overlapping_blocks():
    entry = _entry()
    second = dict(entry["blocks"][0])
    second.update(startLine=3, endLine=4, startSec=15.0, endSec=25.0)
    entry["blocks"].append(second)
    with pytest.raises(SchemaError, match="sorted"):
        validate_label_entry(entry, _transcript(), expected_protocol=None)


def test_v2_validator_requires_pass_b_count_and_ad_free_reason():
    entry = _entry(passBFindings=1)
    with pytest.raises(SchemaError, match="passBFindings"):
        validate_label_entry(entry, _transcript(), expected_protocol=None)
    with pytest.raises(SchemaError, match="adFreeReason"):
        validate_label_entry(
            {"slug": "ep", "labeler": "x", "protocolSha": "a" * 64, "labeledAt": "2026-08-26T12:00:00Z", "adFree": True, "linesRead": 8, "passBFindings": 0, "blocks": []},
            _transcript(),
        )


def test_novelty_uses_iou_not_containment_only():
    assert interval_iou(0, 10, 0, 10) == 1.0
    assert interval_iou(0, 10, 5, 15) == 1 / 3
    labels = [{**_entry(), "blocks": [{**_entry()["blocks"][0], "startLine": 1, "endLine": 3, "startSec": 5.0, "endSec": 20.0}]}]
    payload = compute_novelty(labels, {"ep": [AdBlock(5.0, 20.0)]})
    assert payload["counts"]["novelBlocks"] == 0


def _counts(**overrides):
    value = {
        "blocks": 1, "novelBlocks": 1, "novelShare": 1.0, "novelPerEpisode": 1.0,
        "unannouncedBlocks": 1,
    }
    value.update(overrides)
    return value


def test_v2_gate_requires_all_three_conditions():
    labels = [_entry()]
    novelty = {"counts": _counts()}
    assert corpus_gate(labels, novelty, minimum_episodes=1)["pass"]
    labels[0]["adFree"] = True
    labels[0]["blocks"] = []
    labels[0]["adFreeReason"] = "Read every line in both passes; no commercial or membership pitch appeared."
    assert not corpus_gate(labels, novelty, minimum_episodes=1)["pass"]


def test_v2_gate_refuses_a_verdict_on_a_partial_tranche():
    """Ratio thresholds alone would let three episodes 'pass' a 30-episode gate."""
    gate = corpus_gate([_entry()], {"counts": _counts()})
    assert not gate["pass"]
    assert gate["checks"]["episodeCount"] is False
    assert gate["checks"]["novelShare"] is True


def test_v2_gate_fails_a_corpus_whose_blocks_are_all_announced():
    gate = corpus_gate(
        [_entry() for _ in range(30)],
        {"counts": _counts(blocks=30, novelBlocks=30, unannouncedBlocks=0)},
        minimum_episodes=30,
    )
    assert not gate["pass"]
    assert gate["checks"]["unannouncedShare"] is False


def test_novelty_separates_real_misses_from_boundary_disagreement():
    block = {**_entry()["blocks"][0], "startLine": 1, "endLine": 3, "startSec": 5.0, "endSec": 20.0}
    # Lexical overlaps the same ad but delimits it differently: IoU < 0.5, yet
    # this is not an ad lexical missed.
    disputed = compute_novelty([{**_entry(), "blocks": [block]}], {"ep": [AdBlock(18.0, 60.0)]})
    assert disputed["counts"]["novelBlocks"] == 1
    assert disputed["counts"]["boundaryDisagreementBlocks"] == 1
    assert disputed["counts"]["strictNovelBlocks"] == 0
    assert disputed["episodes"][0]["blocks"][0]["novelKind"] == "boundaryDisagreement"
    # Lexical does not touch it at all: this is the signal the model can learn.
    missed = compute_novelty([{**_entry(), "blocks": [block]}], {"ep": [AdBlock(100.0, 160.0)]})
    assert missed["counts"]["strictNovelBlocks"] == 1
    assert missed["counts"]["boundaryDisagreementBlocks"] == 0
    assert missed["episodes"][0]["blocks"][0]["novelKind"] == "noLexicalOverlap"


def test_codex_workers_get_an_isolated_codex_home(tmp_path, monkeypatch):
    """Workers must not share one CODEX_HOME: its SQLite state deadlocks them."""
    from admodel.codex_labeler import build_command, prepare_codex_home

    shared = tmp_path / "shared-home"
    shared.mkdir()
    (shared / "auth.json").write_text('{"token": "x"}', encoding="utf-8")
    monkeypatch.setenv("CODEX_HOME", str(shared))
    workdir = tmp_path / "ep"
    workdir.mkdir()
    home = prepare_codex_home(workdir)
    assert home == workdir / ".codex"
    assert (home / "auth.json").read_text(encoding="utf-8") == '{"token": "x"}'
    # The real user config must not be layered in, or its settings (approval
    # policy, notify hooks) leak into every worker.
    assert "--ignore-user-config" in build_command(workdir, model="m", effort="high")


def test_adjacent_spots_merge_into_one_pod_block():
    """ads.json treats a commercial pod as one block; per-advertiser splits score as FPs."""
    from admodel.codex_labeler import merge_adjacent_blocks

    def spot(start, end, announced, advertiser, pass_="A"):
        return {
            "startLine": start, "endLine": end, "startSec": float(start), "endSec": float(end),
            "category": "programmaticSpot", "advertisers": [advertiser], "announced": announced,
            "foundInPass": pass_, "confidence": 0.9, "rationale": "r",
        }

    merged = merge_adjacent_blocks([
        spot(0, 5, True, "Progressive"),
        spot(6, 9, False, "Dell"),          # adjacent: same pod
        spot(40, 48, False, "Acme", "B"),   # far away: its own block
    ])
    assert len(merged) == 2
    assert (merged[0]["startLine"], merged[0]["endLine"]) == (0, 9)
    assert merged[0]["advertisers"] == ["Progressive", "Dell"]
    # A pod containing any URL-bearing spot is findable by a pattern matcher,
    # so calling the merged pod unannounced would overstate corpus novelty.
    assert merged[0]["announced"] is True
    assert merged[1]["announced"] is False
    assert merged[1]["foundInPass"] == "B"


def test_v2_threshold_selection_never_falls_back_to_silent_model():
    assert select_threshold_v2([
        {"threshold": 0.5, "falseAlarmBlocks": 1, "novelBlockRecall": 0.9},
        {"threshold": 0.9, "falseAlarmBlocks": 0, "novelBlockRecall": 0.0},
    ])["failed"]
    selected = select_threshold_v2([
        {"threshold": 0.5, "falseAlarmBlocks": 0, "novelBlockRecall": 0.3},
        {"threshold": 0.9, "falseAlarmBlocks": 0, "novelBlockRecall": 0.3},
    ])
    assert selected["threshold"] == 0.9


def test_v2_training_assertions_cover_rate_and_novel_share(tmp_path):
    transcript_path = tmp_path / "ep.jsonl"
    transcript_path.write_text("\n".join(json.dumps({"index": i, "start": i * 5.0, "end": (i + 1) * 5.0, "text": f"line {i}"}) for i in range(8)) + "\n")
    episodes = [{"slug": "ep", "transcript": str(transcript_path)}]
    labels = {"ep": (AdBlock(5.0, 20.0, 1, 3),)}
    novelty_path = tmp_path / "novelty.json"
    novelty_path.write_text(json.dumps({"episodes": [{"slug": "ep", "blocks": [{"blockIndex": 0, "novel": True}]}]}))
    examples = [TokenExample(list(range(10)), [1] * 10, [0] * 7 + [1] * 3, list(range(10)), 0, "ep")]
    stats = assert_v2_training_invariants(episodes, labels, examples, novelty_path=novelty_path)
    assert stats["novelBlockShare"] == 1.0
