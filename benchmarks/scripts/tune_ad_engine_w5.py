#!/usr/bin/env python3
"""Bounded policy search for the exact Swift W5 semi-CRF decoder.

This tool is deliberately a benchmark harness, not a second implementation of
the engine.  It compiles the checked-in ``AdEngine`` sources once, invokes that
executable with temporary policy JSONs, and scores every candidate with the
canonical Python scorer.  Candidate policies are written only below
``/private/tmp``; the selected policy/result can be copied to
``benchmarks/data/analysis`` with ``--output-policy``/``--output-results``.

The search is conservative by construction.  A candidate is feasible only if
it meets the lexical content-preservation floor, preserves the frozen v2
coverage in both <60 s and 60--120 s bands, and does not lose any of the 13
gold blocks.  Among feasible candidates the objective is recall, then
fragmentation loss, then novel recall, with fewer false alarms as a tie-break.
"""

from __future__ import annotations

import argparse
import copy
import json
import math
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Mapping, Sequence


SCRIPT_DIR = Path(__file__).resolve().parent
ROOT = SCRIPT_DIR.parents[1]
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from replay_ad_engine import (  # noqa: E402
    DEFAULT_MANIFEST,
    DEFAULT_NOVELTY,
    DEFAULT_REPORT,
    _novel_flags,
    _read_json,
    _score_report,
    duration_bands,
    fragmentation,
    load_dev_inputs,
    novel_recall,
)
from run_ad_engine_w7 import DEFAULT_EXPECTED_GOLD, SWIFT_SOURCES  # noqa: E402


CONTENT_FLOOR = 0.9959
GOLD_BLOCK_COUNT = 13
SHORT_BANDS = ("under60s", "60to120s")


def _compile(root: Path, executable: Path, module_cache: Path) -> None:
    command = [
        "swiftc", "-O", "-module-cache-path", str(module_cache),
        *(str(path) for path in SWIFT_SOURCES), "-o", str(executable),
    ]
    subprocess.run(command, cwd=root, check=True)


def _write_policy(base: Mapping[str, Any], path: Path, changes: Mapping[str, Any]) -> None:
    policy = copy.deepcopy(base)
    for key, value in changes.items():
        if "." in key:
            section, field = key.split(".", 1)
            policy[section][field] = value
        else:
            policy[key] = value
    path.write_text(json.dumps(policy, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def _run_exact(
    executable: Path,
    root: Path,
    policy_path: Path,
    probabilities: Path,
    output_path: Path,
) -> dict[str, Any]:
    subprocess.run([
        str(executable), "--root", str(root), "--policy", str(policy_path),
        "--probabilities", str(probabilities), "--split", "dev",
        "--model-calibrated", "true", "--emit-model-only", "true",
        "--output", str(output_path),
    ], cwd=root, check=True, stdout=subprocess.DEVNULL)
    value = _read_json(output_path)
    if not isinstance(value, Mapping) or not isinstance(value.get("episodes"), list):
        raise ValueError("Swift replay did not return an episode list")
    return dict(value)


def _blocks(raw: Any) -> list[dict[str, float]]:
    if not isinstance(raw, list):
        raise ValueError("expected block list")
    result = []
    for row in raw:
        if isinstance(row, Mapping):
            result.append({
                "startSec": float(row["startSec"]),
                "endSec": float(row["endSec"]),
            })
    return result


def _metrics(
    raw: Mapping[str, Any],
    gold: Mapping[str, Sequence[Mapping[str, Any]]],
    durations: Mapping[str, float],
    novelty: Mapping[tuple[str, int], bool],
) -> dict[str, Any]:
    predictions = {
        str(row["slug"]): _blocks(row.get("blocks", []))
        for row in raw["episodes"] if isinstance(row, Mapping) and row.get("slug")
    }
    model_only_predictions = {
        str(row["slug"]): _blocks([
            block for block in row.get("blocks", [])
            if isinstance(block, Mapping) and block.get("source") == "model"
        ])
        for row in raw["episodes"] if isinstance(row, Mapping) and row.get("slug")
    }
    score = _score_report("w5-policy-candidate", predictions, gold, durations)
    bands = duration_bands(gold, predictions)
    frag = fragmentation(gold, predictions)
    novel = novel_recall(gold, model_only_predictions, novelty)
    return {
        "score": score,
        "durationBands": bands,
        "fragmentation": frag,
        "novel": novel,
        "predictions": predictions,
    }


def _band_map(rows: Sequence[Mapping[str, Any]]) -> dict[str, Mapping[str, Any]]:
    return {str(row["band"]): row for row in rows}


def _feasible(
    metrics: Mapping[str, Any],
    baseline_bands: Mapping[str, Mapping[str, Any]],
) -> tuple[bool, list[str]]:
    score = metrics["score"]
    reasons = []
    if float(score["contentPreservationRate"]) < CONTENT_FLOOR:
        reasons.append("content-preservation-floor")
    bands = _band_map(metrics["durationBands"])
    for band in SHORT_BANDS:
        if float(bands[band]["coverage"]) + 1e-12 < float(baseline_bands[band]["coverage"]):
            reasons.append(f"coverage-{band}")
    return not reasons, reasons


def _objective(metrics: Mapping[str, Any]) -> tuple[float, float, float, float, float]:
    score = metrics["score"]
    frag = metrics["fragmentation"]
    novel = metrics["novel"]
    return (
        float(score["recallSec"]),
        -float(frag["adSecondsLostToFragmentation"]),
        float(novel["novelBlockRecall"]),
        -float(score["falseAlarmBlocks"]),
        -float(score["contentWronglySkippedSec"]),
    )


def _candidate_grid(base: Mapping[str, Any]) -> list[dict[str, Any]]:
    """Return a deterministic, bounded grid over semi-CRF knobs.

    The first axis suppresses spurious model segments; the remaining axes
    selectively restore recall.  Duration masses are scaled as a whole to
    avoid hand-coding transcript-specific behaviour.
    """

    candidates: list[dict[str, Any]] = []
    # Start with the conservative frontier: lowering the leave cost is the
    # important anti-persistence knob, while this 3x3x3 grid is small enough
    # to run repeatedly against the exact Swift decoder.  The optional
    # duration-shape extension below broadens this bounded search only after
    # this frontier has been evaluated.
    enter_costs = (2.5, 4.0, 6.0)
    leave_costs = (0.0, 0.25, 0.5)
    acceptance = (1.0, 2.0, 3.0)
    mass_scales = (1.0,)
    base_mass = list(base["decode"]["durationLogMass"])
    # SemiCRF does not use enter/stay thresholds, but retain them in candidate
    # JSON unchanged so all changes are explicitly decode-policy knobs.
    for enter_cost in enter_costs:
        for leave_cost in leave_costs:
            for accept in acceptance:
                for mass_scale in mass_scales:
                    candidates.append({
                        "decode.enterAdCost": enter_cost,
                        "decode.leaveAdCost": leave_cost,
                        "acceptLogOdds": accept,
                        "decode.durationLogMass": [value * mass_scale for value in base_mass],
                    })
    # Add a few duration-shape variants: a long-duration penalty/bonus often
    # controls the 2--5 minute fragmentation without changing short bands.
    for enter_cost in (2.5, 4.0, 6.0):
        for leave_cost in (0.0, 0.25, 0.5):
            for accept in (1.0, 2.0, 3.0):
                for long_scale in (0.65, 0.80, 1.20, 1.40):
                    mass = [value * (long_scale if index >= 7 else 1.0)
                            for index, value in enumerate(base_mass)]
                    candidates.append({
                        "decode.enterAdCost": enter_cost,
                        "decode.leaveAdCost": leave_cost,
                        "acceptLogOdds": accept,
                        "decode.durationLogMass": mass,
                    })
    # Stable de-duplication keeps the run deterministic and bounds accidental
    # duplicate combinations from overlapping grids.
    unique: dict[str, dict[str, Any]] = {}
    for candidate in candidates:
        key = json.dumps(candidate, sort_keys=True, separators=(",", ":"))
        unique.setdefault(key, candidate)
    return list(unique.values())


def _gold_check(
    executable: Path,
    root: Path,
    policy_path: Path,
    output_path: Path,
    expected_path: Path,
) -> dict[str, Any]:
    """Run the winner against the four gold transcripts with nil model input."""

    subprocess.run([
        str(executable), "--root", str(root), "--policy", str(policy_path),
        "--split", "test", "--output", str(output_path),
    ], cwd=root, check=True, stdout=subprocess.DEVNULL)
    raw = _read_json(output_path)
    manifest = _read_json(DEFAULT_MANIFEST)
    durations = {
        str(row["slug"]): float(row["durationSec"])
        for row in manifest if isinstance(row, Mapping) and row.get("source") == "gold"
    }
    expected_payload = _read_json(expected_path)
    expected = {
        str(slug): _blocks(rows) for slug, rows in expected_payload.items()
    }
    predictions = {
        str(row["slug"]): _blocks(row.get("blocks", []))
        for row in raw.get("episodes", []) if isinstance(row, Mapping) and row.get("slug")
    }
    score = _score_report("w5-policy-gold-check", predictions, expected, durations)
    return {
        "score": score,
        "goldBlocksFound": score["blocksDetected"],
        "goldBlocksTotal": score["gtBlocks"],
        "goldContentWronglySkippedSec": score["contentWronglySkippedSec"],
    }


def run(args: argparse.Namespace) -> dict[str, Any]:
    root = Path(args.project_root).resolve()
    probability_path = Path(args.probabilities).resolve()
    if not probability_path.exists():
        raise FileNotFoundError(probability_path)
    base_policy_path = Path(args.base_policy).resolve()
    base_policy = _read_json(base_policy_path)
    if not isinstance(base_policy, Mapping):
        raise ValueError("base policy must be a JSON object")

    slugs, gold, durations = load_dev_inputs()
    report = _read_json(DEFAULT_REPORT)
    baseline_fused = report["chosen"]["fusedBlocks"]
    baseline_predictions = {
        slug: baseline_fused.get(slug, []) for slug in slugs
    }
    baseline = {
        slug: _blocks(rows) for slug, rows in baseline_predictions.items()
    }
    baseline_bands = _band_map(duration_bands(gold, baseline))
    novelty = _novel_flags(DEFAULT_NOVELTY)

    candidates = _candidate_grid(base_policy)
    if args.max_candidates is not None:
        candidates = candidates[:args.max_candidates]

    with tempfile.TemporaryDirectory(prefix="dop-ad-engine-w5-tune-", dir="/private/tmp") as temp:
        temp_dir = Path(temp)
        executable = temp_dir / "ad-engine-w7"
        module_cache = temp_dir / "module-cache"
        module_cache.mkdir()
        _compile(root, executable, module_cache)
        best: tuple[tuple[float, ...], int, dict[str, Any], dict[str, Any]] | None = None
        feasible_count = 0
        records: list[dict[str, Any]] = []
        for index, changes in enumerate(candidates):
            policy_path = temp_dir / f"policy-{index:05d}.json"
            raw_path = temp_dir / f"raw-{index:05d}.json"
            _write_policy(base_policy, policy_path, changes)
            raw = _run_exact(executable, root, policy_path, probability_path, raw_path)
            metrics = _metrics(raw, gold, durations, novelty)
            feasible, reasons = _feasible(metrics, baseline_bands)
            record = {
                "index": index,
                "changes": changes,
                "feasible": feasible,
                "rejectionReasons": reasons,
                "score": metrics["score"],
                "novel": metrics["novel"],
                "durationBands": metrics["durationBands"],
                "fragmentation": metrics["fragmentation"],
                "blocks": metrics["predictions"],
            }
            records.append(record)
            if feasible:
                feasible_count += 1
                objective = _objective(metrics)
                if best is None or objective > best[0]:
                    best = (objective, index, changes, record)
            if args.progress and ((index + 1) % args.progress == 0 or index + 1 == len(candidates)):
                print(f"searched {index + 1}/{len(candidates)}; feasible={feasible_count}",
                      file=sys.stderr)

        if best is None:
            # Keep the full census so failure is diagnosable without rerunning
            # Swift.  The caller receives a non-zero error below.
            result = {
                "status": "no-feasible-policy",
                "candidateCount": len(candidates),
                "feasibleCount": 0,
                "baselineShortBands": baseline_bands,
                "candidates": records,
            }
            if args.output_results:
                output = Path(args.output_results).resolve()
                output.parent.mkdir(parents=True, exist_ok=True)
                output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n",
                                  encoding="utf-8")
            raise RuntimeError("no policy candidate met CPR/short-band gates")

        objective, best_index, best_changes, best_record = best
        winner_path = temp_dir / "winner-policy.json"
        _write_policy(base_policy, winner_path, best_changes)
        gold_check = _gold_check(
            executable, root, winner_path, temp_dir / "gold.json", DEFAULT_EXPECTED_GOLD)
        gold_ok = (
            gold_check["goldBlocksFound"] == GOLD_BLOCK_COUNT
            and float(gold_check["goldContentWronglySkippedSec"]) <= 0.0
        )
        result = {
            "status": "ok" if gold_ok else "gold-gate-failed",
            "objective": list(objective),
            "candidateCount": len(candidates),
            "feasibleCount": feasible_count,
            "basePolicy": str(base_policy_path),
            "probabilities": str(probability_path),
            "constraints": {
                "contentPreservationFloor": CONTENT_FLOOR,
                "shortBandsNotBelowV2": list(SHORT_BANDS),
                "goldBlocksRequired": GOLD_BLOCK_COUNT,
                "goldContentWronglySkippedSecMaximum": 0.0,
            },
            "baselineShortBands": baseline_bands,
            "winner": best_record,
            "winnerIndex": best_index,
            "winnerChanges": best_changes,
            "goldCheck": gold_check,
            "goldGatePassed": gold_ok,
            "candidateRecords": records if args.keep_records else [],
        }
        if args.output_policy:
            output_policy = Path(args.output_policy).resolve()
            output_policy.parent.mkdir(parents=True, exist_ok=True)
            selected_policy = copy.deepcopy(base_policy)
            for key, value in best_changes.items():
                if "." in key:
                    section, field = key.split(".", 1)
                    selected_policy[section][field] = value
                else:
                    selected_policy[key] = value
            output_policy.write_text(
                json.dumps(selected_policy, indent=2, sort_keys=True) + "\n",
                encoding="utf-8")
            result["outputPolicy"] = str(output_policy)
        if args.output_results:
            output_results = Path(args.output_results).resolve()
            output_results.parent.mkdir(parents=True, exist_ok=True)
            output_results.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n",
                                     encoding="utf-8")
            result["outputResults"] = str(output_results)
        print(json.dumps({
            "status": result["status"],
            "candidateCount": len(candidates),
            "feasibleCount": feasible_count,
            "winnerIndex": best_index,
            "winnerChanges": best_changes,
            "cpr": best_record["score"]["contentPreservationRate"],
            "recall": best_record["score"]["recallSec"],
            "falseAlarmBlocks": best_record["score"]["falseAlarmBlocks"],
            "splitBlockCount": best_record["fragmentation"]["splitBlockCount"],
            "fragmentationLossSec": best_record["fragmentation"][
                "adSecondsLostToFragmentation"],
            "gold": gold_check,
        }, indent=2, sort_keys=True))
        if not gold_ok:
            raise RuntimeError("winner failed gold gate")
        return result


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=str(ROOT))
    parser.add_argument("--base-policy", default=str(
        ROOT / "app/ListenArc/Resources/AdModel/engine-policy.json"))
    parser.add_argument("--probabilities", default="/private/tmp/w0_probs.json")
    parser.add_argument("--output-policy", default=str(
        ROOT / "benchmarks/data/analysis/ad_engine_w5_tuned_policy.json"))
    parser.add_argument("--output-results", default=str(
        ROOT / "benchmarks/data/analysis/ad_engine_w5_tuning.json"))
    parser.add_argument("--max-candidates", type=int, default=None)
    parser.add_argument("--progress", type=int, default=100)
    parser.add_argument("--keep-records", action="store_true")
    return parser


if __name__ == "__main__":
    raise SystemExit(0 if run(build_parser().parse_args()) else 1)
