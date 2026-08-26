#!/usr/bin/env python3
"""Deterministic tests for the committed W6b/W0 replay."""

from __future__ import annotations

import math
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

# ``python3 -m unittest benchmarks/scripts/test_replay_ad_engine.py`` loads
# this file as a module from the repository root.  The scripts directory is
# intentionally not a package, so make the sibling replay module importable
# for both that command and direct script execution.
SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from replay_ad_engine import (
    DEFAULT_LABELS,
    DEFAULT_MANIFEST,
    DEFAULT_REPORT,
    DEFAULT_SPLITS,
    DEFAULT_DURATION_BINS,
    duration_bands,
    fit_duration_histogram,
    hysteresis_line_indices,
    load_dev_inputs,
    load_prediction_map,
)


class HysteresisTests(unittest.TestCase):
    def test_enter_stay_state_and_frozen_merge_gap(self) -> None:
        self.assertEqual(
            hysteresis_line_indices([0.95, 0.99, 0.75, 0.50, 0.49, 0.97]),
            [1, 2, 3, 5],
        )

    def test_invalid_threshold_order_is_rejected(self) -> None:
        with self.assertRaises(ValueError):
            hysteresis_line_indices([0.5], enter_threshold=0.4, stay_threshold=0.5)


class ReplayCorpusTests(unittest.TestCase):
    def test_frozen_report_reproduces_section_1_3(self) -> None:
        slugs, gold, _ = load_dev_inputs(
            labels_path=DEFAULT_LABELS,
            manifest_path=DEFAULT_MANIFEST,
            splits_path=DEFAULT_SPLITS,
        )
        predictions = load_prediction_map(DEFAULT_REPORT)
        self.assertEqual(len(slugs), 18)
        self.assertEqual(sum(len(values) for values in gold.values()), 74)
        bands = duration_bands(gold, predictions)
        self.assertEqual([row["groundTruthBlocks"] for row in bands], [23, 30, 20, 1])
        # The first three rows are the values printed in §1.3.  Keep these
        # assertions tolerant only to floating-point arithmetic, not to a
        # changed coverage or miss definition.
        self.assertAlmostEqual(bands[0]["averagePredictedBlocks"], 0.70, places=2)
        self.assertAlmostEqual(bands[0]["coverage"], 0.641, places=3)
        self.assertEqual(bands[0]["missedEntirely"], 7)
        self.assertAlmostEqual(bands[1]["coverage"], 0.829, places=3)
        self.assertEqual(bands[1]["missedEntirely"], 1)
        self.assertAlmostEqual(bands[2]["coverage"], 0.748, places=3)
        self.assertEqual(bands[2]["missedEntirely"], 2)

    def test_duration_histogram_uses_authoritative_labels_v2(self) -> None:
        result = fit_duration_histogram(DEFAULT_LABELS, bins=DEFAULT_DURATION_BINS)
        self.assertEqual(result["blockCount"], 334)
        self.assertEqual(result["rawCounts"], [1, 6, 15, 13, 47, 45, 90, 68, 37, 11, 1, 0])
        self.assertAlmostEqual(sum(math.exp(value) for value in result["durationLogMass"]), 1.0)
        self.assertAlmostEqual(result["floorMass"], 1.0 / 346.0)

        # The run-level artifact records the stale alternate manifest so a
        # reviewer can see why the plan's old 651-block figure is not used.
        from replay_ad_engine import build_parser, run
        payload = run(build_parser().parse_args([]))
        self.assertEqual(payload["durationHistogram"]["alternateBlockCount"], 651)

    def test_w0_comparison_uses_canonical_content_preservation_field(self) -> None:
        fixture = SCRIPT_DIR.parent / "data" / "analysis" / "ad_engine_w0_replay.json"
        if not fixture.exists():
            self.skipTest("W0 probability replay artifact is unavailable")
        import json
        payload = json.loads(fixture.read_text(encoding="utf-8"))
        if payload["variants"]["w0-hysteresis"]["status"] != "scored":
            self.skipTest("W0 probability replay was not scored")
        comparison = payload["comparisons"]["w0VsV2Union"]
        self.assertAlmostEqual(comparison["cprDelta"], 0.9873 - 0.9947, places=4)


class HysteresisDecodeShapeTests(unittest.TestCase):
    def test_line_runs_can_be_consumed_by_the_frozen_merge_gap(self) -> None:
        lines = [SimpleNamespace(index=i, start=float(i * 10), end=float(i * 10 + 10)) for i in range(5)]
        from replay_ad_engine import _merge_line_indices, decode_hysteresis

        self.assertEqual(_merge_line_indices([0, 1, 4], 1), [(0, 1), (4, 4)])
        blocks = decode_hysteresis(
            lines,
            [0.99, 0.55, 0.10, 0.10, 0.97],
            enter_threshold=0.96,
            stay_threshold=0.50,
            merge_gap=1,
            min_seconds=0,
        )
        self.assertEqual([(block["startLine"], block["endLine"]) for block in blocks], [(0, 1), (4, 4)])


if __name__ == "__main__":
    unittest.main()
