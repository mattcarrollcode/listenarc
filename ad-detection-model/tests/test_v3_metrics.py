from __future__ import annotations

import pytest

from admodel.v3_metrics import (
    MetricError,
    early_content_seconds,
    early_start_count,
    expected_calibration_error,
    hard_negative_fpr,
    intersection_length,
    reliability_bins,
    score_collection,
    sub60_miss,
    union_intervals,
)


def test_interval_union_and_intersection_are_exact_and_order_independent() -> None:
    assert union_intervals([(4, 8), (1, 3), (2, 5), (8, 9)]) == [(1.0, 9.0)]
    assert intersection_length([(1, 8), (12, 15)], [(4, 10), (13, 20)]) == 6.0


def test_collection_reports_recall_content_safety_and_early_metrics() -> None:
    gold = {
        "short": [
            {"startSec": 10, "endSec": 20, "category": "programmaticSpot"},
            {"startSec": 70, "endSec": 80, "category": "selfPromo"},
        ],
        "long": [
            {"startSec": 100, "endSec": 170, "category": "hostReadSponsor"},
        ],
    }
    predictions = {
        # The first prediction starts exactly two seconds early, while the
        # second starts three seconds early and is counted by the >2s rule.
        "short": [{"startSec": 8, "endSec": 20}, {"startSec": 67, "endSec": 80}],
        # A split prediction still gets full time recall, and a disjoint false
        # positive contributes only to content loss.
        "long": [
            {"startSec": 100, "endSec": 130},
            {"startSec": 130, "endSec": 170},
            {"startSec": 250, "endSec": 260},
        ],
    }
    metrics = score_collection(
        gold,
        predictions,
        {"short": 100, "long": 400},
        metadata_by_slug={
            "short": {"show": "Short Show", "source": "podcast"},
            "long": {"show": "Long Show", "source": "youtube"},
        },
    )

    assert metrics["adRecall"] == pytest.approx(1.0)
    # Five seconds of pre-ad content plus ten seconds of a disjoint false
    # positive, over 410 seconds of content.
    assert metrics["contentWronglySkippedSeconds"] == pytest.approx(15.0)
    assert metrics["contentLoss"] == pytest.approx(15 / 410)
    assert metrics["earlyContentSeconds"] == pytest.approx(5.0)
    assert metrics["preAdEarlySkipSeconds"] == pytest.approx(5.0)
    assert metrics["earlyStartCount"] == 1
    assert metrics["earlyStartRate"] == pytest.approx(1 / 3)
    assert metrics["falseAlarmBlocks"] == 1
    assert metrics["durationBands"][0]["groundTruthBlocks"] == 2
    assert metrics["categories"]
    assert {row["show"] for row in metrics["shows"]} == {"Long Show", "Short Show"}
    assert {row["source"] for row in metrics["sources"]} == {"podcast", "youtube"}


def test_sub60_miss_is_zero_overlap_not_partial_overlap() -> None:
    gold = {
        "episode": [
            {"startSec": 10, "endSec": 20},
            {"startSec": 40, "endSec": 50},
        ]
    }
    metrics = score_collection(
        gold,
        {"episode": [{"startSec": 15, "endSec": 20}]},
        {"episode": 100},
    )
    result = sub60_miss(metrics)
    assert result["status"] == "measured"
    assert result["blocks"] == 2
    assert result["missedEntirely"] == 1
    assert result["missRate"] == pytest.approx(0.5)


def test_group_breakdowns_never_cross_cover_between_episodes() -> None:
    metrics = score_collection(
        {
            "detected": [{"startSec": 10, "endSec": 20, "category": "sponsor"}],
            "missed": [{"startSec": 10, "endSec": 20, "category": "sponsor"}],
        },
        {
            "detected": [{"startSec": 10, "endSec": 20}],
            "missed": [],
        },
        {"detected": 100, "missed": 100},
        metadata_by_slug={
            "detected": {"show": "Shared", "source": "youtube"},
            "missed": {"show": "Shared", "source": "youtube"},
        },
    )

    assert metrics["adRecall"] == pytest.approx(0.5)
    assert metrics["sources"][0]["adRecall"] == pytest.approx(0.5)
    assert metrics["shows"][0]["adRecall"] == pytest.approx(0.5)
    assert metrics["categories"][0]["adRecall"] == pytest.approx(0.5)
    assert metrics["sources"][0]["predictedBlocks"] == 1


def test_early_content_and_early_start_use_the_registered_boundaries() -> None:
    gold = [{"startSec": 100, "endSec": 110}, {"startSec": 200, "endSec": 210}]
    predictions = [
        {"startSec": 95, "endSec": 105},
        {"startSec": 195, "endSec": 205},
    ]
    assert early_content_seconds(gold, predictions) == pytest.approx(10.0)
    result = early_start_count(gold, predictions)
    assert result["count"] == 2
    assert result["denominator"] == 2
    assert result["detectedDenominator"] == 2
    assert result["rate"] == pytest.approx(1.0)

    split = early_start_count(
        [{"startSec": 100, "endSec": 110}],
        [{"startSec": 95, "endSec": 102}, {"startSec": 102, "endSec": 110}],
    )
    assert split["detectedDenominator"] == 1
    assert split["count"] == 1


def test_reliability_bins_and_ece_are_fixed_width_and_deterministic() -> None:
    table = reliability_bins([0.0, 0.49, 0.5, 1.0], [0, 1, 0, 1], bin_count=2)
    assert [row["count"] for row in table] == [2, 2]
    assert table[0]["upperExclusive"] == 0.5
    assert table[1]["upperExclusive"] == 1.0
    result = expected_calibration_error([0.0, 0.49, 0.5, 1.0], [0, 1, 0, 1], bin_count=2)
    assert result["lineCount"] == 4
    assert result["ece"] == pytest.approx(0.2525)
    assert result["brier"] == pytest.approx((0 + 0.51**2 + 0.5**2 + 0) / 4)


def test_reliability_rejects_nonbinary_targets_and_mismatched_lengths() -> None:
    with pytest.raises(MetricError):
        reliability_bins([0.2], [2])
    with pytest.raises(MetricError):
        expected_calibration_error([0.2], [])


def test_hard_negative_fpr_reports_episode_and_time_rates() -> None:
    result = hard_negative_fpr(
        {"clean": [], "commercial": [{"startSec": 5, "endSec": 15}]},
        {"clean": 100, "commercial": 100},
    )
    assert result["episodes"] == 2
    assert result["falsePositiveEpisodes"] == 1
    assert result["episodeFpr"] == pytest.approx(0.5)
    assert result["falsePositiveSeconds"] == pytest.approx(10.0)
    assert result["timeFpr"] == pytest.approx(0.05)


def test_early_safety_aggregate_can_exclude_unverified_episodes() -> None:
    gold = {
        "verified": [{"startSec": 10, "endSec": 20}],
        "unverified": [{"startSec": 10, "endSec": 20}],
    }
    predictions = {
        "verified": [{"startSec": 5, "endSec": 20}],
        "unverified": [{"startSec": 5, "endSec": 20}],
    }
    metrics = score_collection(
        gold,
        predictions,
        {"verified": 100, "unverified": 100},
        metadata_by_slug={
            "verified": {"audioVerified": True},
            "unverified": {"audioVerified": False},
        },
    )
    assert metrics["earlyContentSeconds"] == pytest.approx(5.0)
    assert metrics["earlyContentSecondsAllEpisodes"] == pytest.approx(10.0)
    assert metrics["earlyStartCount"] == 1
    assert metrics["earlyStartDenominator"] == 1
