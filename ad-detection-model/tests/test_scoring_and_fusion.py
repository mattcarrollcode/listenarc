import json
from pathlib import Path

import pytest

from admodel.fuse import fuse_episode, select_threshold, union_blocks
from admodel.schema import AdBlock, read_gold_ads
from admodel.score import report, score_episode


ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.corpus
def test_lexical_baseline_matches_reference():
    gold = read_gold_ads(ROOT / "data/ground_truth/ads.json")
    lexical_payload = json.loads((ROOT / "data/analysis/lexical_baseline.json").read_text())
    lexical = {
        slug: [
            AdBlock(start=value["startSec"], end=value["endSec"], start_line=value["startLine"], end_line=value["endLine"])
            for value in episode["ads"]
        ]
        for slug, episode in lexical_payload.items()
    }
    summary = report("lexical", lexical, gold)
    assert summary["contentPreservationRate"] == 1.0
    assert summary["falseAlarmBlocks"] == 0
    assert summary["blocksDetected"] == 13
    assert summary["blockMisses"] == 0


def test_score_block_miss_and_false_alarm_rules():
    gold = [AdBlock(10, 20)]
    assert score_episode(gold, [AdBlock(12, 18)], 30)["blocksDetected"] == 1
    assert score_episode(gold, [AdBlock(0, 5)], 30)["falseAlarmBlocks"] == 1
    assert score_episode(gold, [], 30)["blockMisses"] == 1


def test_union_never_shrinks_lexical_block():
    lexical = [AdBlock(10, 20, category="lexical")]
    model = [AdBlock(12, 30, category="model")]
    fused = fuse_episode(lexical, model)
    assert [(block.start, block.end) for block in fused] == [(10, 30)]
    assert union_blocks([AdBlock(10, 20)], [AdBlock(21, 30)])


def test_threshold_selection_smallest_zero_false_alarm():
    gold = {"ep": type("Gold", (), {"blocks": (AdBlock(0, 20),), "duration": 30})()}
    probs = {"ep": {0: 0.6, 1: 0.6, 2: 0.4}}
    lines = {"ep": [
        {"index": 0, "start": 0, "end": 5, "text": "a"},
        {"index": 1, "start": 5, "end": 20, "text": "b"},
        {"index": 2, "start": 20, "end": 30, "text": "c"},
    ]}
    selected = select_threshold(gold, probs, {"ep": []}, lines, thresholds=[0.5, 0.6, 0.7], min_sec=8)
    assert selected["threshold"] == 0.5
