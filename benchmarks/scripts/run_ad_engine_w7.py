#!/usr/bin/env python3
"""Compile and score the exact production Swift ad engine on the corpus.

The runner intentionally does not reimplement the engine in Python.  It
compiles the checked-in production sources (with only value-type compatibility
definitions in :mod:`ad_engine_w7_compat.swift`), executes them against all 99
top-100 transcripts and four gold transcripts, and then applies the canonical
Python benchmark scorer to the resulting intervals.

Production v2 has no calibrated model release.  The Swift invocation therefore
passes ``modelProbabilities: nil`` and ``modelIsCalibrated: false``; model-only
intervals remain audit-only and cannot become active output.  Build and module
cache files are placed in a temporary directory under ``/private/tmp`` and
removed when the command exits.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path
from typing import Any, Mapping, Sequence


SCRIPT_DIR = Path(__file__).resolve().parent
REPOSITORY_ROOT = SCRIPT_DIR.parents[1]
MODEL_ROOT = REPOSITORY_ROOT / "ad-detection-model"
DEFAULT_MANIFEST = MODEL_ROOT / "data" / "manifests" / "episodes.json"
DEFAULT_LABELS = MODEL_ROOT / "data" / "manifests" / "labels-v2.json"
DEFAULT_NOVELTY = MODEL_ROOT / "data" / "manifests" / "novelty-v2.json"
DEFAULT_EXPECTED_GOLD = REPOSITORY_ROOT / "benchmarks" / "golden" / "expected.json"
DEFAULT_TOP100_LEXICAL = REPOSITORY_ROOT / "benchmarks" / "data" / "analysis" / "top100_lexical.json"
DEFAULT_GOLD_LEXICAL = REPOSITORY_ROOT / "benchmarks" / "data" / "analysis" / "lexical_baseline.json"
DEFAULT_OUTPUT = REPOSITORY_ROOT / "benchmarks" / "data" / "analysis" / "ad_engine_w7_replay.json"

SWIFT_SOURCES = (
    SCRIPT_DIR / "ad_engine_w7_compat.swift",
    REPOSITORY_ROOT / "app" / "ListenArc" / "Sources" / "AdDetector.swift",
    REPOSITORY_ROOT / "app" / "ListenArc" / "Sources" / "AdModel" / "AdFusion.swift",
    REPOSITORY_ROOT / "app" / "ListenArc" / "Sources" / "AdRules.swift",
    REPOSITORY_ROOT / "app" / "ListenArc" / "Sources" / "AdEnginePolicy.swift",
    REPOSITORY_ROOT / "app" / "ListenArc" / "Sources" / "AdEngine.swift",
    SCRIPT_DIR / "ad_engine_w7_main.swift",
)


def _read_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def _blocks(rows: Any) -> list[dict[str, float]]:
    if not isinstance(rows, list):
        raise ValueError("expected a block list")
    result = []
    for row in rows:
        if not isinstance(row, Mapping):
            continue
        start = float(row.get("startSec", row.get("start")))
        end = float(row.get("endSec", row.get("end")))
        result.append({"startSec": start, "endSec": end})
    return result


def _labels(path: Path) -> dict[str, list[dict[str, float]]]:
    payload = _read_json(path)
    if not isinstance(payload, list):
        raise ValueError(f"{path}: expected labels list")
    result: dict[str, list[dict[str, float]]] = {}
    for row in payload:
        if isinstance(row, Mapping) and row.get("slug"):
            result[str(row["slug"])] = _blocks(row.get("blocks", []))
    return result


def _manifest(path: Path) -> dict[str, dict[str, Any]]:
    payload = _read_json(path)
    if not isinstance(payload, list):
        raise ValueError(f"{path}: expected manifest list")
    result: dict[str, dict[str, Any]] = {}
    for row in payload:
        if isinstance(row, Mapping) and row.get("slug"):
            result[str(row["slug"])] = dict(row)
    return result


def _compile_and_run(
    root: Path,
    raw_output: Path,
    *,
    policy: Path | None = None,
    probabilities: Path | None = None,
    top100_lexical: Path | None = None,
    gold_lexical: Path | None = None,
    split: str | None = None,
    model_calibrated: bool = False,
    emit_model_only: bool = False,
) -> None:
    """Compile exact production files and write the Swift replay output."""

    missing = [str(path) for path in SWIFT_SOURCES if not path.exists()]
    if missing:
        raise FileNotFoundError("missing Swift source(s): " + ", ".join(missing))

    with tempfile.TemporaryDirectory(prefix="dop-ad-engine-w7-", dir="/private/tmp") as build:
        build_dir = Path(build)
        executable = build_dir / "ad-engine-w7"
        module_cache = build_dir / "module-cache"
        module_cache.mkdir()
        command = [
            "swiftc",
            "-O",
            "-module-cache-path",
            str(module_cache),
            *(str(path) for path in SWIFT_SOURCES),
            "-o",
            str(executable),
        ]
        subprocess.run(command, cwd=root, check=True)
        run_command = [str(executable), "--root", str(root)]
        if policy is not None:
            run_command.extend(["--policy", str(policy)])
        if probabilities is not None:
            run_command.extend(["--probabilities", str(probabilities)])
        if top100_lexical is not None:
            run_command.extend(["--top100-lexical", str(top100_lexical)])
        if gold_lexical is not None:
            run_command.extend(["--gold-lexical", str(gold_lexical)])
        if split is not None:
            run_command.extend(["--split", split])
        if model_calibrated:
            run_command.extend(["--model-calibrated", "true"])
        if emit_model_only:
            run_command.extend(["--emit-model-only", "true"])
        run_command.extend(["--output", str(raw_output)])
        subprocess.run(run_command, cwd=root, check=True)


def _overlap(a: Mapping[str, float], b: Mapping[str, float]) -> float:
    return max(
        0.0,
        min(float(a["endSec"]), float(b["endSec"]))
        - max(float(a["startSec"]), float(b["startSec"])),
    )


def _rejection_census(episodes: Sequence[Mapping[str, Any]]) -> dict[str, Any]:
    rows: dict[str, dict[str, Any]] = {}
    for episode in episodes:
        show = str(episode.get("show", ""))
        slug = str(episode.get("slug", ""))
        for rejected in episode.get("rejected", []):
            if not isinstance(rejected, Mapping):
                continue
            reason = str(rejected.get("reason", "unknown"))
            kind, _, name = reason.partition(":")
            row = rows.setdefault(
                reason,
                {"reason": reason, "kind": kind, "count": 0, "shows": set(), "slugs": set()},
            )
            row["count"] += 1
            row["shows"].add(show)
            row["slugs"].add(slug)

    encoded = []
    for row in rows.values():
        encoded.append({
            "reason": row["reason"],
            "kind": row["kind"],
            "count": row["count"],
            "shows": sorted(row["shows"]),
            "slugs": sorted(row["slugs"]),
        })
    encoded.sort(key=lambda row: (row["kind"], row["reason"]))
    rule_gate = [row for row in encoded if row["kind"] in {"rule", "gate"}]
    return {
        "all": encoded,
        "ruleAndGate": rule_gate,
        "ruleAndGateTotal": sum(row["count"] for row in rule_gate),
        "policy": [row for row in encoded if row["kind"] == "policy"],
    }


def _gold_rule_rejections(
    episodes: Sequence[Mapping[str, Any]],
    expected_gold: Mapping[str, Sequence[Mapping[str, float]]],
) -> list[dict[str, Any]]:
    result = []
    for episode in episodes:
        slug = str(episode.get("slug", ""))
        if episode.get("source") != "gold" or slug not in expected_gold:
            continue
        for rejected in episode.get("rejected", []):
            if not isinstance(rejected, Mapping) or not str(rejected.get("reason", "")).startswith("rule:"):
                continue
            for index, gold in enumerate(expected_gold[slug]):
                overlap = _overlap(rejected, gold)
                if overlap > 0:
                    result.append({
                        "slug": slug,
                        "show": episode.get("show", ""),
                        "reason": rejected.get("reason"),
                        "candidateStartSec": rejected.get("startSec"),
                        "candidateEndSec": rejected.get("endSec"),
                        "goldBlockIndex": index,
                        "overlapSec": overlap,
                    })
    return result


def _label_rule_rejections(
    episodes: Sequence[Mapping[str, Any]],
    labels: Mapping[str, Sequence[Mapping[str, float]]],
) -> list[dict[str, Any]]:
    """Find rule-vetoed candidates touching any authoritative label block."""

    result = []
    for episode in episodes:
        slug = str(episode.get("slug", ""))
        if slug not in labels:
            continue
        for rejected in episode.get("rejected", []):
            if not isinstance(rejected, Mapping):
                continue
            reason = str(rejected.get("reason", ""))
            if not reason.startswith("rule:"):
                continue
            for index, gold in enumerate(labels[slug]):
                overlap = _overlap(rejected, gold)
                if overlap > 0:
                    result.append({
                        "slug": slug,
                        "show": episode.get("show", ""),
                        "reason": reason,
                        "candidateStartSec": rejected.get("startSec"),
                        "candidateEndSec": rejected.get("endSec"),
                        "labelBlockIndex": index,
                        "overlapSec": overlap,
                    })
    return result


def _score(
    name: str,
    predictions: Mapping[str, Sequence[Mapping[str, Any]]],
    gold: Mapping[str, Sequence[Mapping[str, Any]]],
    durations: Mapping[str, float],
) -> dict[str, Any]:
    # Keep all benchmark scoring formulas in the canonical W6b scorer.
    if str(SCRIPT_DIR) not in sys.path:
        sys.path.insert(0, str(SCRIPT_DIR))
    from replay_ad_engine import _score_report

    return _score_report(name, predictions, gold, durations)


def _section8_dev_metrics(
    score: Mapping[str, Any],
    novel: Mapping[str, Any],
    duration_band_rows: Sequence[Mapping[str, Any]],
    fragmentation_report: Mapping[str, Any],
) -> dict[str, Any]:
    """Return the explicit 18-episode metrics used by plan section 8.

    Keeping this projection alongside the canonical scorer makes the replay
    artifact easy to audit: the full scorer remains under ``selected`` while
    this compact record names each section-8 gate directly.
    """

    return {
        "episodes": len(score.get("episodesScored", [])),
        "labelBlocks": score.get("gtBlocks", 0),
        "predictedBlocks": score.get("predBlocks", 0),
        "falseAlarmBlocks": score.get("falseAlarmBlocks", 0),
        "contentPreservationRate": score.get("contentPreservationRate", 0.0),
        "precisionSec": score.get("precisionSec", 0.0),
        "recallSec": score.get("recallSec", 0.0),
        "novelBlocks": novel.get("novelBlocks", 0),
        "novelBlocksDetected": novel.get("novelBlocksDetected", 0),
        "novelBlockRecall": novel.get("novelBlockRecall", 0.0),
        "splitBlockCount": fragmentation_report.get("splitBlockCount", 0),
        "adSecondsLostToFragmentation": fragmentation_report.get(
            "adSecondsLostToFragmentation", 0.0
        ),
        "unskippedAdSeconds": fragmentation_report.get("unskippedAdSeconds", 0.0),
        "durationBands": list(duration_band_rows),
        "goldBlocksFound": None,
        "goldContentWronglySkippedSec": None,
    }


def _replay_engine_v1(
    root: Path,
    predictions: Mapping[str, Sequence[Mapping[str, Any]]],
    novelty_predictions: Mapping[str, Sequence[Mapping[str, Any]]],
) -> dict[str, Any]:
    """Feed exact Swift predictions into the committed W6b engine-v1 column."""

    if str(SCRIPT_DIR) not in sys.path:
        sys.path.insert(0, str(SCRIPT_DIR))
    from replay_ad_engine import build_parser, run as replay_run

    with tempfile.TemporaryDirectory(prefix="dop-ad-engine-w5-preds-", dir="/private/tmp") as temp:
        prediction_path = Path(temp) / "engine-v1-predictions.json"
        novelty_path = Path(temp) / "engine-v1-model-only-predictions.json"
        prediction_path.write_text(
            json.dumps({slug: list(values) for slug, values in predictions.items()},
                       sort_keys=True),
            encoding="utf-8",
        )
        novelty_path.write_text(
            json.dumps({slug: list(values) for slug, values in novelty_predictions.items()},
                       sort_keys=True),
            encoding="utf-8",
        )
        replay_args = build_parser().parse_args([
            "--project-root", str(root),
            "--w5-predictions", str(prediction_path),
            "--w5-novelty-predictions", str(novelty_path),
        ])
        replay_payload = replay_run(replay_args)

    variant = replay_payload["variants"].get("engine-v1", {})
    baseline = replay_payload["variants"].get("v2-union", {})
    baseline_fragmentation = baseline.get("fragmentation", {})
    variant_fragmentation = variant.get("fragmentation", {})
    baseline_lost = float(baseline_fragmentation.get("adSecondsLostToFragmentation", 0.0))
    variant_lost = float(variant_fragmentation.get("adSecondsLostToFragmentation", 0.0))
    return {
        "source": "benchmarks/scripts/replay_ad_engine.py",
        "variant": variant,
        "v2Baseline": baseline,
        "comparison": {
            "recoveredAdSeconds": baseline_lost - variant_lost,
            "baselineFragmentationLossSeconds": baseline_lost,
            "engineV1FragmentationLossSeconds": variant_lost,
            "splitBlockDelta": int(variant_fragmentation.get("splitBlockCount", 0))
            - int(baseline_fragmentation.get("splitBlockCount", 0)),
            "falseAlarmBlockDelta": int(variant.get("score", {}).get("falseAlarmBlocks", 0))
            - int(baseline.get("score", {}).get("falseAlarmBlocks", 0)),
            "cprDelta": float(variant.get("score", {}).get("contentPreservationRate", 0.0))
            - float(baseline.get("score", {}).get("contentPreservationRate", 0.0)),
            "novelRecallDelta": float(variant.get("novel", {}).get("novelBlockRecall", 0.0))
            - float(baseline.get("novel", {}).get("novelBlockRecall", 0.0)),
        },
    }


def run(args: argparse.Namespace) -> dict[str, Any]:
    root = Path(args.project_root).resolve()
    manifest_path = (root / args.manifest).resolve() if not Path(args.manifest).is_absolute() else Path(args.manifest)
    labels_path = (root / args.labels).resolve() if not Path(args.labels).is_absolute() else Path(args.labels)
    novelty_path = (root / args.novelty).resolve() if not Path(args.novelty).is_absolute() else Path(args.novelty)
    expected_path = (root / args.expected_gold).resolve() if not Path(args.expected_gold).is_absolute() else Path(args.expected_gold)
    top100_lexical_path = (
        (root / args.top100_lexical).resolve()
        if not Path(args.top100_lexical).is_absolute() else Path(args.top100_lexical)
    )
    gold_lexical_path = (
        (root / args.gold_lexical).resolve()
        if not Path(args.gold_lexical).is_absolute() else Path(args.gold_lexical)
    )

    probability_arg = args.probabilities
    split = args.split
    if args.w5_dev:
        split = split or "dev"
        probability_arg = probability_arg or "/private/tmp/w0_probs.json"
        if not Path(probability_arg).exists():
            raise FileNotFoundError(
                f"W5 dev replay needs per-line probabilities at {probability_arg}; "
                "pass --probabilities explicitly if the cache is elsewhere")
    if probability_arg is not None and split is None:
        split = "dev"
    experimental = args.w5_dev or probability_arg is not None or split is not None
    output_value = args.output or (
        "benchmarks/data/analysis/ad_engine_w5_replay.json" if experimental
        else "benchmarks/data/analysis/ad_engine_w7_replay.json"
    )
    output_path = (root / output_value).resolve() if not Path(output_value).is_absolute() else Path(output_value)
    probabilities_path = None
    if probability_arg is not None:
        probabilities_path = (
            (root / probability_arg).resolve()
            if not Path(probability_arg).is_absolute() else Path(probability_arg)
        )
    policy_path = None
    if args.policy is not None:
        policy_path = (
            (root / args.policy).resolve()
            if not Path(args.policy).is_absolute() else Path(args.policy)
        )
        if not policy_path.exists():
            raise FileNotFoundError(f"policy does not exist: {policy_path}")
    model_calibrated = bool(probabilities_path) or args.model_calibrated
    emit_model_only = bool(probabilities_path) or args.emit_model_only

    manifest = _manifest(manifest_path)
    labels = _labels(labels_path)
    if not experimental and (len(manifest) != 103 or len(labels) != 103):
        raise ValueError(
            f"W7 expects 103 manifest/label episodes (99 top100 + 4 gold), "
            f"got manifest={len(manifest)} labels={len(labels)}")
    expected_gold_map: dict[str, list[dict[str, float]]] = {}
    if not experimental:
        expected_payload = _read_json(expected_path)
        if not isinstance(expected_payload, Mapping):
            raise ValueError(f"{expected_path}: expected slug -> block list")
        expected_gold_map = {
            str(slug): _blocks(rows) for slug, rows in expected_payload.items()
        }

    raw_path: Path
    with tempfile.TemporaryDirectory(prefix="dop-ad-engine-w7-run-", dir="/private/tmp") as run_dir:
        raw_path = Path(run_dir) / "swift.json"
        _compile_and_run(
            root,
            raw_path,
            policy=policy_path,
            probabilities=probabilities_path,
            top100_lexical=top100_lexical_path,
            gold_lexical=gold_lexical_path,
            split=split,
            model_calibrated=model_calibrated,
            emit_model_only=emit_model_only,
        )
        raw = _read_json(raw_path)

    episodes = raw.get("episodes") if isinstance(raw, Mapping) else None
    selected_manifest = {
        slug: row for slug, row in manifest.items()
        if split is None or row.get("split") == split
    }
    expected_count = len(selected_manifest)
    if not isinstance(episodes, list) or len(episodes) != expected_count:
        raise ValueError(
            f"Swift runner returned {len(episodes) if isinstance(episodes, list) else 'non-list'} "
            f"episodes; expected {expected_count}")
    by_slug = {str(row["slug"]): row for row in episodes if isinstance(row, Mapping) and row.get("slug")}
    if set(by_slug) != set(selected_manifest) or any(slug not in labels for slug in by_slug):
        raise ValueError("Swift/manifest/labels slug sets differ")

    predictions = {
        slug: _blocks(row.get("blocks", [])) for slug, row in by_slug.items()
    }
    # Match the frozen v2/W0 definition: novelty measures model-only finds,
    # not lexical blocks that happen to overlap a novelty-labelled interval.
    model_only_predictions = {
        slug: _blocks([
            block for block in row.get("blocks", [])
            if isinstance(block, Mapping) and block.get("source") == "model"
        ])
        for slug, row in by_slug.items()
    }
    durations = {
        slug: float(manifest[slug]["durationSec"]) for slug in by_slug
    }
    selected_labels = {slug: labels[slug] for slug in sorted(by_slug)}
    selected_predictions = {slug: predictions[slug] for slug in sorted(by_slug)}
    top100_slugs = sorted(
        slug for slug in by_slug if selected_manifest[slug].get("source") == "top100")
    gold_slugs = sorted(
        slug for slug in by_slug if selected_manifest[slug].get("source") == "gold")
    if not experimental and (len(top100_slugs) != 99 or len(gold_slugs) != 4):
        raise ValueError(f"unexpected corpus split: top100={len(top100_slugs)} gold={len(gold_slugs)}")

    top100_gold = {slug: labels[slug] for slug in top100_slugs}
    top100_predictions = {slug: predictions[slug] for slug in top100_slugs}

    # The novelty manifest is defined over the top-100 episodes.  It is also
    # harmless for a custom split: unlisted blocks simply are not novel.
    if str(SCRIPT_DIR) not in sys.path:
        sys.path.insert(0, str(SCRIPT_DIR))
    from replay_ad_engine import _novel_flags, duration_bands, fragmentation, novel_recall

    novelty = _novel_flags(novelty_path)
    census = _rejection_census(episodes)
    label_rule_rejections = _label_rule_rejections(episodes, selected_labels)
    gold_rule_rejections = _gold_rule_rejections(
        episodes,
        {slug: expected_gold_map[slug] for slug in gold_slugs if slug in expected_gold_map},
    )
    per_episode_rejections = []
    for slug in sorted(by_slug):
        row = by_slug[slug]
        rule_gate = [
            rejection for rejection in row.get("rejected", [])
            if isinstance(rejection, Mapping)
            and str(rejection.get("reason", "")).split(":", 1)[0] in {"rule", "gate"}
        ]
        per_episode_rejections.append({
            "slug": slug,
            "show": row.get("show", ""),
            "source": row.get("source", ""),
            "predictedBlocks": len(predictions[slug]),
            "rejectedCandidates": len(row.get("rejected", [])),
            "ruleAndGateRejections": len(rule_gate),
        })

    if experimental:
        selected_score = _score(
            "engine-v1-semiCRF-dev" if split == "dev" else "engine-v1-experimental",
            selected_predictions,
            selected_labels,
            {slug: durations[slug] for slug in selected_predictions},
        )
        selected_novel = novel_recall(
            selected_labels,
            {slug: model_only_predictions[slug] for slug in selected_predictions},
            novelty,
        )
        selected_bands = duration_bands(selected_labels, selected_predictions)
        selected_fragmentation = fragmentation(selected_labels, selected_predictions)
        replay_engine = (
            _replay_engine_v1(
                root,
                selected_predictions,
                {slug: model_only_predictions[slug] for slug in selected_predictions},
            )
            if split == "dev" and probabilities_path is not None else None
        )
        metrics: dict[str, Any] = {
            "selected": selected_score,
            "novel": selected_novel,
            "durationBands": selected_bands,
            "fragmentation": selected_fragmentation,
            "section8Dev18": _section8_dev_metrics(
                selected_score,
                selected_novel,
                selected_bands,
                selected_fragmentation,
            ) if split == "dev" else None,
            "goldExpected13": {"status": "not-run", "reason": "experimental split"},
        }
        if replay_engine is not None:
            metrics["replayEngineV1"] = replay_engine["variant"].get("score", {})
            metrics["replayEngineV1Novel"] = replay_engine["variant"].get("novel", {})
            metrics["replayEngineV1DurationBands"] = replay_engine["variant"].get("durationBands", [])
            metrics["replayEngineV1Fragmentation"] = replay_engine["variant"].get("fragmentation", {})
            metrics["replayEngineV1Comparison"] = replay_engine["comparison"]
    else:
        all_gold = {slug: labels[slug] for slug in sorted(labels)}
        all_predictions = {slug: predictions[slug] for slug in sorted(predictions)}
        gold_predictions = {slug: predictions[slug] for slug in gold_slugs}
        expected_gold = {
            slug: expected_gold_map[slug] for slug in gold_slugs if slug in expected_gold_map
        }
        top100_score = _score("engine-v1-top100", top100_predictions, top100_gold,
                              {slug: durations[slug] for slug in top100_slugs})
        all_labels_score = _score("engine-v1-all-labels-v2", all_predictions, all_gold, durations)
        gold_score = _score("engine-v1-gold-expected-13", gold_predictions, expected_gold,
                            {slug: durations[slug] for slug in expected_gold})
        novel = novel_recall(
            top100_gold,
            {slug: model_only_predictions[slug] for slug in top100_slugs},
            novelty,
        )
        top100_bands = duration_bands(top100_gold, top100_predictions)
        top100_fragmentation = fragmentation(top100_gold, top100_predictions)
        dev_slugs = sorted(
            slug for slug in top100_slugs if manifest[slug].get("split") == "dev"
        )
        dev_gold = {slug: labels[slug] for slug in dev_slugs}
        dev_predictions = {slug: predictions[slug] for slug in dev_slugs}
        dev_durations = {slug: durations[slug] for slug in dev_slugs}
        dev_score = _score("engine-v1-dev18", dev_predictions, dev_gold, dev_durations)
        dev_novel = novel_recall(
            dev_gold,
            {slug: model_only_predictions[slug] for slug in dev_slugs},
            novelty,
        )
        dev_bands = duration_bands(dev_gold, dev_predictions)
        dev_fragmentation = fragmentation(dev_gold, dev_predictions)
        section8_dev = _section8_dev_metrics(
            dev_score, dev_novel, dev_bands, dev_fragmentation)
        section8_dev["goldBlocksFound"] = gold_score["blocksDetected"]
        section8_dev["goldContentWronglySkippedSec"] = gold_score[
            "contentWronglySkippedSec"]
        metrics = {
            "top100": top100_score,
            "allLabelsV2": all_labels_score,
            "goldExpected13": {
                "score": gold_score,
                "goldBlocksFound": gold_score["blocksDetected"],
                "goldBlocksTotal": gold_score["gtBlocks"],
                "goldContentWronglySkippedSec": gold_score["contentWronglySkippedSec"],
            },
            "novelTop100": novel,
            "top100DurationBands": top100_bands,
            "top100Fragmentation": top100_fragmentation,
            "section8Dev18": section8_dev,
        }

    payload = {
        "schemaVersion": 1,
        "stage": (
            "AD-DETECTION-ENGINE W5 experimental semiCRF Swift replay"
            if experimental else "AD-DETECTION-ENGINE W7 exact Swift production replay"
        ),
        "definition": {
            "engine": "AdEngine.detect compiled from checked-in production sources",
            "model": (
                "provided per-line probabilities; experimental calibrated/model-only semiCRF path"
                if probabilities_path is not None else
                "nil probabilities; modelIsCalibrated=false; model-only output disabled"
            ),
            "score": "canonical admodel.score mask/block scorer (0.1 s mask, 50% block rule)",
            "gold": "benchmarks/golden/expected.json (13 blocks; excludes the labelled selfPromo-only p1 block)",
            "labels": "ad-detection-model/data/manifests/labels-v2.json (334 blocks across 103 episodes)",
        },
        "inputs": {
            "manifest": str(manifest_path),
            "labels": str(labels_path),
            "novelty": str(novelty_path),
            "expectedGold": str(expected_path),
            "top100Lexical": str(top100_lexical_path),
            "goldLexical": str(gold_lexical_path),
            "policy": str(policy_path) if policy_path is not None else str(
                root / "app/ListenArc/Resources/AdModel/engine-policy.json"),
            "episodes": len(by_slug),
            "top100Episodes": len(top100_slugs),
            "goldEpisodes": len(gold_slugs),
            "selectedSplit": split,
            "top100LabelBlocks": sum(len(value) for value in top100_gold.values()),
            "allLabelBlocks": sum(len(value) for value in selected_labels.values()),
        },
        "engine": {
            "sources": [
                "app/ListenArc/Sources/AdDetector.swift",
                "app/ListenArc/Sources/AdModel/AdFusion.swift",
                "app/ListenArc/Sources/AdRules.swift",
                "app/ListenArc/Sources/AdEnginePolicy.swift",
                "app/ListenArc/Sources/AdEngine.swift",
            ],
            "compatSource": "benchmarks/scripts/ad_engine_w7_compat.swift",
            "runnerSource": "benchmarks/scripts/ad_engine_w7_main.swift",
            "policyVersion": raw.get("policyVersion"),
            "modelProbabilities": raw.get("modelProbabilities"),
            "modelIsCalibrated": raw.get("modelIsCalibrated"),
            "emitModelOnly": raw.get("emitModelOnly"),
        },
        "metrics": metrics,
        "rejectionCensus": census,
        "labelRuleRejections": label_rule_rejections,
        "goldRuleRejections": gold_rule_rejections,
        "perEpisodeRejections": per_episode_rejections,
        "episodes": episodes,
    }
    if experimental and split == "dev" and probabilities_path is not None:
        payload["replayAdEngine"] = replay_engine
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return payload


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=str(REPOSITORY_ROOT))
    parser.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    parser.add_argument("--labels", default=str(DEFAULT_LABELS))
    parser.add_argument("--novelty", default=str(DEFAULT_NOVELTY))
    parser.add_argument("--expected-gold", default=str(DEFAULT_EXPECTED_GOLD))
    parser.add_argument("--top100-lexical", default=str(DEFAULT_TOP100_LEXICAL),
                        help="Top-100 lexical detector output consumed by the Swift engine")
    parser.add_argument("--gold-lexical", default=str(DEFAULT_GOLD_LEXICAL),
                        help="Gold-corpus lexical detector output consumed by the Swift engine")
    parser.add_argument("--policy", default=None,
                        help="Override engine policy JSON (benchmark/tuning only)")
    parser.add_argument("--output", default=None)
    parser.add_argument(
        "--w5-dev", action="store_true",
        help="Run the semiCRF experiment on dev using /private/tmp/w0_probs.json",
    )
    parser.add_argument("--probabilities", default=None,
                        help="Slug -> per-line probabilities JSON for an experimental replay")
    parser.add_argument("--split", default=None,
                        help="Only run manifest rows from this split (for example dev)")
    parser.add_argument("--model-calibrated", action="store_true",
                        help="Allow model-only output in an explicit experimental run")
    parser.add_argument("--emit-model-only", action="store_true",
                        help="Emit model-only candidates in an explicit experimental run")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parsed = build_parser().parse_args(argv)
    payload = run(parsed)
    metrics = payload["metrics"]
    if "top100" in metrics:
        top100 = metrics["top100"]
        gold = metrics["goldExpected13"]
        print(
            "engine-v1 Swift exact: "
            f"top100 P={top100['precisionSec']} R={top100['recallSec']} "
            f"CPR={top100['contentPreservationRate']} FA={top100['falseAlarmBlocks']} "
            f"gold={gold['goldBlocksFound']}/{gold['goldBlocksTotal']} "
            f"goldWrongContent={gold['goldContentWronglySkippedSec']}s"
        )
    else:
        selected = metrics["selected"]
        print(
            "engine-v1 Swift semiCRF experiment: "
            f"P={selected['precisionSec']} R={selected['recallSec']} "
            f"CPR={selected['contentPreservationRate']} FA={selected['falseAlarmBlocks']}"
        )
    print(payload["inputs"]["allLabelBlocks"], "label blocks; output", payload["stage"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
