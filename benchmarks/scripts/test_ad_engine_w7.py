#!/usr/bin/env python3
"""Fast contract tests for the W7 Swift replay orchestration."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from run_ad_engine_w7 import (  # noqa: E402
    DEFAULT_EXPECTED_GOLD,
    ENGINE_PACKAGE_INPUTS,
    _blocks,
    _gold_rule_rejections,
    _label_rule_rejections,
    _rejection_census,
)
from tune_ad_engine_w5 import _candidate_grid, _feasible  # noqa: E402


class W7SourceContractTests(unittest.TestCase):
    def test_compilation_uses_shared_engine_package_without_app_data_layer(self) -> None:
        names = {path.name for path in ENGINE_PACKAGE_INPUTS}
        self.assertIn("Package.swift", names)
        self.assertIn("AdDetector.swift", names)
        self.assertIn("AdRules.swift", names)
        self.assertIn("AdEnginePolicy.swift", names)
        self.assertIn("AdEngine.swift", names)
        self.assertIn("main.swift", names)
        self.assertNotIn("Models.swift", names)
        self.assertNotIn("Pipeline.swift", names)
        self.assertNotIn("AdModelDetector.swift", names)
        self.assertTrue(all(path.is_file() for path in ENGINE_PACKAGE_INPUTS))

    def test_replay_explicitly_collects_diagnostic_trace(self) -> None:
        runner = (SCRIPT_DIR.parents[1] / "app/Packages/AdDetectionCore/Sources/AdEngineReplay/main.swift").read_text()
        self.assertIn("collectTrace: true", runner)

    def test_expected_gold_fixture_is_the_13_block_gate(self) -> None:
        expected = __import__("json").loads(DEFAULT_EXPECTED_GOLD.read_text())
        self.assertEqual(sum(len(value) for value in expected.values()), 13)
        self.assertEqual(len(expected), 4)


class W7CensusTests(unittest.TestCase):
    def test_rejection_census_keeps_reason_and_show_names(self) -> None:
        census = _rejection_census([
            {
                "slug": "one",
                "show": "Show One",
                "rejected": [{"reason": "rule:counterfactualVeto"}],
            },
            {
                "slug": "two",
                "show": "Show Two",
                "rejected": [
                    {"reason": "gate:score"},
                    {"reason": "rule:counterfactualVeto"},
                ],
            },
        ])
        rows = {row["reason"]: row for row in census["all"]}
        self.assertEqual(rows["rule:counterfactualVeto"]["count"], 2)
        self.assertEqual(rows["rule:counterfactualVeto"]["shows"], ["Show One", "Show Two"])
        self.assertEqual(census["ruleAndGateTotal"], 3)

    def test_gold_rule_overlap_is_reported(self) -> None:
        overlaps = _gold_rule_rejections(
            [{
                "slug": "gold",
                "show": "Gold Show",
                "source": "gold",
                "rejected": [{
                    "startSec": 10.0,
                    "endSec": 20.0,
                    "reason": "rule:interrogativeVeto",
                }],
            }],
            {"gold": _blocks([{"startSec": 15.0, "endSec": 30.0}])},
        )
        self.assertEqual(len(overlaps), 1)
        self.assertEqual(overlaps[0]["reason"], "rule:interrogativeVeto")
        self.assertEqual(overlaps[0]["overlapSec"], 5.0)


class W5TuningContractTests(unittest.TestCase):
    def test_bounded_grid_and_precision_gate(self) -> None:
        policy = __import__("json").loads(
            (SCRIPT_DIR.parents[1] / "app" / "ListenArc" / "Resources" / "AdModel" /
             "engine-policy.json").read_text()
        )
        candidates = _candidate_grid(policy)
        self.assertGreater(len(candidates), 1)
        self.assertEqual(len(candidates), len({
            __import__("json").dumps(row, sort_keys=True) for row in candidates
        }))

        feasible, reasons = _feasible(
            {
                "score": {"contentPreservationRate": 0.99},
                "durationBands": [
                    {"band": "under60s", "coverage": 1.0},
                    {"band": "60to120s", "coverage": 1.0},
                ],
            },
            {
                "under60s": {"coverage": 0.5},
                "60to120s": {"coverage": 0.5},
            },
        )
        self.assertFalse(feasible)
        self.assertIn("content-preservation-floor", reasons)

    def test_label_rule_overlap_scans_the_full_authoritative_corpus(self) -> None:
        overlaps = _label_rule_rejections(
            [{
                "slug": "r001",
                "show": "Top 100 Show",
                "rejected": [{
                    "startSec": 100.0,
                    "endSec": 120.0,
                    "reason": "rule:counterfactualVeto",
                }],
            }],
            {"r001": _blocks([{"startSec": 105.0, "endSec": 130.0}])},
        )
        self.assertEqual(overlaps[0]["labelBlockIndex"], 0)
        self.assertEqual(overlaps[0]["overlapSec"], 15.0)


if __name__ == "__main__":
    unittest.main()
