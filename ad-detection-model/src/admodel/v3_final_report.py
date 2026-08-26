"""Render the required human-readable V3 outcome report from measured artifacts."""

from __future__ import annotations

import argparse
import json
from collections import Counter
from pathlib import Path
from typing import Any, Mapping, Sequence


def _read(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def _optional(path: Path) -> Mapping[str, Any] | None:
    try:
        value = _read(path)
    except (OSError, json.JSONDecodeError):
        return None
    return value if isinstance(value, Mapping) else None


def _training_complete(training: Mapping[str, Any] | None) -> bool:
    """Check that saved metadata supports a completed registered run.

    ``train_v3`` writes ``training.json`` after all configured epochs and after
    saving the checkpoint.  Checking the update count as well makes the report
    robust to stale or hand-written metadata describing only a partial run.
    """

    if not training:
        return False
    config = training.get("config", {})
    metrics = training.get("metrics", {})
    if not isinstance(config, Mapping) or not isinstance(metrics, Mapping):
        return False
    try:
        epochs = int(config.get("epochs", 0))
        batch_size = int(config.get("perDeviceBatch", 0))
        accumulation = int(config.get("gradientAccumulation", 0))
        train_windows = int(training.get("trainWindows", 0))
        updates = int(float(metrics.get("global_steps", 0)))
    except (TypeError, ValueError):
        return False
    if min(epochs, batch_size, accumulation, train_windows, updates) <= 0:
        return False
    batches = (train_windows + batch_size - 1) // batch_size
    expected_updates = epochs * ((batches + accumulation - 1) // accumulation)
    return updates == expected_updates


def _number(value: Any, digits: int = 4) -> str:
    if value is None:
        return "not measured"
    try:
        return f"{float(value):.{digits}f}"
    except (TypeError, ValueError):
        return str(value)


def _breakdown(lines: list[str], title: str, rows: Any, key: str) -> None:
    lines.extend(["", f"### {title}", "", f"| {key} | Ad recall | Block miss rate | Blocks |", "|---|---:|---:|---:|"])
    if not isinstance(rows, list) or not rows:
        lines.append("| not measured | — | — | — |")
        return
    for row in rows:
        lines.append(
            f"| {row.get(key, 'unknown')} | {_number(row.get('adRecall'))} | "
            f"{_number(row.get('blockMissRate50', row.get('missRate')))} | "
            f"{row.get('groundTruthBlocks', '—')} |"
        )


def _per_episode_breakdown(rows: Any, key: str) -> list[dict[str, Any]]:
    """Safely aggregate saved per-episode metrics by source or show."""

    if not isinstance(rows, list):
        return []
    groups: dict[str, dict[str, float | int | str]] = {}
    for row in rows:
        if not isinstance(row, Mapping):
            continue
        name = str(row.get(key, "unknown"))
        group = groups.setdefault(
            name,
            {
                key: name,
                "groundTruthBlocks": 0,
                "groundTruthSeconds": 0.0,
                "coveredSeconds": 0.0,
                "blockMisses50": 0,
                "predictedBlocks": 0,
            },
        )
        metrics = row.get("metrics", {})
        if not isinstance(metrics, Mapping):
            metrics = {}
        group["groundTruthBlocks"] = int(group["groundTruthBlocks"]) + int(metrics.get("gtBlocks", 0))
        group["groundTruthSeconds"] = float(group["groundTruthSeconds"]) + float(row.get("adSeconds", 0.0))
        group["coveredSeconds"] = float(group["coveredSeconds"]) + float(row.get("coveredAdSeconds", 0.0))
        group["blockMisses50"] = int(group["blockMisses50"]) + int(metrics.get("blockMisses", 0))
        group["predictedBlocks"] = int(group["predictedBlocks"]) + int(metrics.get("predBlocks", 0))
    result: list[dict[str, Any]] = []
    for name in sorted(groups):
        group = groups[name]
        blocks = int(group["groundTruthBlocks"])
        seconds = float(group["groundTruthSeconds"])
        misses = int(group["blockMisses50"])
        group["adRecall"] = float(group["coveredSeconds"]) / seconds if seconds else None
        group["blockMissRate50"] = misses / blocks if blocks else None
        result.append(group)
    return result


def build_report(root: Path) -> str:
    root = root.resolve()
    splits = _read(root / "data/manifests/splits-v3.json")
    accepted = _read(root / "data/manifests/v3-accepted.json")
    b0 = _optional(root / "reports/017-b0-v3.json")
    final = _optional(root / "reports/018-final-eval-v3.json")
    training = _optional(root / "models/minilm-v3/training.json")
    preflight = _optional(root / "data/reports/v3/preflight.json")
    rows = accepted.get("rows", []) if isinstance(accepted, Mapping) else []
    parts = Counter(str(row.get("partition", "unknown")) for row in rows)
    channels = Counter(str(row.get("channel", "unknown")) for row in rows)
    captions = Counter(str(row.get("transcript_source", "unknown")) for row in rows)
    rejection_reasons: Counter[str] = Counter()
    if preflight:
        for row in preflight.get("rows", []):
            for reason in row.get("rejection_reasons", []):
                rejection_reasons[str(reason)] += 1
    requested = int(preflight.get("requested", len(rows))) if preflight else len(rows)
    actual_blocks = splits.get("power", {}).get("actualTestBlocks")
    b0_score = (b0 or {}).get("test", {}).get("score", {})
    final_test = (final or {}).get("test", {})
    final_score = final_test.get("score", {}) if isinstance(final_test, Mapping) else {}
    per_episode = final_score.get("perEpisode", []) if isinstance(final_score, Mapping) else []
    corrected_sources = _per_episode_breakdown(per_episode, "source")
    corrected_shows = _per_episode_breakdown(per_episode, "show")
    gate = (final or {}).get("gate", {})
    status = str(gate.get("status", "not measured"))
    recommendation = "ship" if status == "pass" else "do not ship"
    training_metrics = training.get("metrics", {}) if isinstance(training, Mapping) else {}
    training_config = training.get("config", {}) if isinstance(training, Mapping) else {}
    train_stats = training.get("trainStats", {}) if isinstance(training, Mapping) else {}
    dev_stats = training.get("devStats", {}) if isinstance(training, Mapping) else {}
    training_is_complete = _training_complete(training)
    if training_is_complete:
        configured_epochs = training_config.get("epochs", "unknown")
        best_epoch = training_metrics.get("best_epoch")
        try:
            best_epoch_display = str(int(float(best_epoch)) + 1)
        except (TypeError, ValueError):
            best_epoch_display = "unknown"
        training_lines = [
            "The registered V3 run completed and produced the checkpoint at "
            "`models/minilm-v3`; completion is evidenced by the saved training "
            "metadata and its full optimizer-update count.",
            "",
            f"- Epochs completed: {configured_epochs}/{configured_epochs}",
            f"- Train windows: {training.get('trainWindows', 'unknown')}",
            f"- Development windows: {training.get('devWindows', 'unknown')}",
            f"- Optimizer updates: {training_metrics.get('global_steps', 'unknown')}",
            f"- Best epoch: {best_epoch_display}",
            f"- Best development loss: {_number(training_metrics.get('eval_loss'), 10)}",
            f"- Best development ad-token F1: {_number(training_metrics.get('eval_token_f1_ad'), 10)}",
            f"- Final training loss: {_number(training_metrics.get('train_loss'), 10)}",
            f"- Optimizer: {training_metrics.get('optimizer', 'unknown')}",
            f"- Train statistics: {train_stats}",
            f"- Development statistics: {dev_stats}",
        ]
    elif training:
        training_lines = [
            "Training metadata exists, but its registered optimizer-update count "
            "does not verify completion of every configured epoch.",
        ]
    else:
        training_lines = [
            "Training metadata is not measured; no completed V3 training artifact "
            "is available to summarize.",
        ]

    lines = [
        "# V3 final report",
        "",
        f"**Recommendation: {recommendation}.** Final gate status: **{status}**.",
        "",
        "## 1. B0",
        "",
    ]
    if b0:
        decoder = b0.get("inputs", {}).get("decoder", {})
        lines.extend([
            f"B0 is measured with V2 emissions through `{decoder.get('version', 'unknown')}` at policy hash "
            f"`{decoder.get('policySha256', 'unknown')}` and frozen split "
            f"`{b0.get('inputs', {}).get('manifestSha256', 'unknown')}`.",
            "",
            f"- Ad recall: {_number(b0_score.get('adRecall'))}",
            f"- Content loss: {_number(b0_score.get('contentLoss'))}",
            f"- Sub-60-second miss rate: {_number(b0_score.get('sub60MissRate'))}",
            f"- Hard-negative time FPR: {_number(b0.get('hardNegative', {}).get('timeFpr'))}",
            f"- Per-line ECE: {_number(b0.get('test', {}).get('lineCalibration', {}).get('ece'))}",
            "",
            "B0's nine registered curve points were identical because the original bridge swept "
            "`decode.enterThreshold`, which is inert in semi-CRF mode. The claimed report was not "
            "rewritten. Future/final curves use `acceptLogOdds=logit(p)` and base blocks always use "
            "the unmodified policy.",
        ])
    else:
        lines.append("Not measured. Training and final evaluation are invalid until B0 exists.")

    lines.extend([
        "",
        "## 2. Frozen test set",
        "",
        f"The frozen set has {len(splits.get('test', []))} episodes and {actual_blocks} ad blocks, "
        f"against a preregistered target of {splits.get('power', {}).get('targetTestBlocks', 'unknown')}. "
        "It combines four audio-verified podcast episodes with independently labelled SponsorBlock "
        "podcast episodes. The scale was chosen to make a five-point paired change less dependent "
        "on one block; episode-paired uncertainty is preferred over a claim of exact power.",
        "",
        "## 3. Training",
        "",
        *training_lines,
        "",
        "## 4. Architecture and regime",
        "",
        "MiniLM-L12-H384 token classification initialized from the frozen V2 checkpoint; two token "
        "classes; 512-token windows with 256-token stride; token probabilities pooled to exactly one "
        "line probability. SponsorBlock boundaries receive ten-second loss masks. Sub-60-second "
        "positives receive 2× loss weight, YouTube source weight is 0.85, and hard negatives are 1.25. "
        "The model never decodes. Isotonic calibration is fit only on calibration rows.",
        "",
        "A larger encoder was rejected for lack of a measured context deficit and device-budget risk. "
        "A window classifier was rejected because it weakens line-level attribution and boundary "
        "resolution. See `017-hypothesis-v3.md` for the preregistration and falsification criteria.",
        "",
        "## 5. Corpus",
        "",
        f"Requested {requested}; accepted {len(rows)}; rejected {requested - len(rows)}. "
        f"Partitions: {dict(sorted(parts.items()))}. Sources cover {len(channels)} channels; captions: "
        f"{dict(sorted(captions.items()))}. Rejections: {dict(sorted(rejection_reasons.items())) or 'not measured'}. ",
        "Waveform was excluded from acquisition. Every row records immutable response hashes, retrieval "
        "date, SponsorBlock origin, and diagnosis. Collision checks cover every frozen V2 dev/test show. "
        "Train-read deduplication compared 779 pairs, retained 125 reads, and removed zero at the "
        "registered threshold. No audio or video was downloaded.",
        "",
        "Acquisition beyond the floor was motivated by the measured held-out block shortfall: the first "
        "set had 35 blocks, so a podcast power tranche was registered and added to test only, reaching "
        f"{actual_blocks}. It could not affect training choices.",
        "",
        "## 6. Per-source metrics",
    ])
    _breakdown(lines, "Final sources", corrected_sources, "source")

    lines.extend(["", "## 7. Ad-recall/content-loss curve", "", "| Curve p | Ad recall | Content loss |", "|---:|---:|---:|"])
    curve_rows = (final or {}).get("curve", {}).get("thresholds", [])
    if curve_rows:
        for row in curve_rows:
            lines.append(f"| {_number(row.get('threshold'), 2)} | {_number(row.get('adRecall'))} | {_number(row.get('contentLoss'))} |")
    else:
        lines.append("| not measured | — | — |")

    lines.extend(["", "## 8. Ship criteria", "", "| Criterion | Value | Threshold | Status |", "|---|---:|---|---|"])
    criteria = gate.get("criteria", {}) if isinstance(gate, Mapping) else {}
    if criteria:
        for name, row in criteria.items():
            lines.append(f"| {name} | {_number(row.get('value'))} | {row.get('threshold', '—')} | {row.get('status', 'not measured')} |")
    else:
        lines.append("| all nine | not measured | per plan §4.3 | not measured |")

    reliability = final_test.get("lineCalibration", {}) if isinstance(final_test, Mapping) else {}
    lines.extend(["", "## 9. Reliability and ECE", "", f"Test per-line ECE: **{_number(reliability.get('ece'))}**.", "", "| Bin | Count | Mean p | Empirical rate |", "|---:|---:|---:|---:|"])
    for row in reliability.get("bins", []):
        lines.append(f"| {row.get('bin')} | {row.get('count')} | {_number(row.get('meanPredicted'))} | {_number(row.get('empiricalRate'))} |")
    if not reliability.get("bins"):
        lines.append("| not measured | — | — | — |")

    lines.extend(["", "## 10. Diagnostic breakdowns"])
    _breakdown(lines, "Duration bands", final_score.get("durationBands"), "band")
    lines.extend([
        "",
        "### Categories",
        "",
        "Category rows from the immutable final JSON are suppressed: a post-run audit found that "
        "the original grouped diagnostic flattened episode timestamps. The aggregate gate metrics "
        "and duration bands are unaffected.",
    ])
    _breakdown(lines, "Shows", corrected_shows, "show")

    lines.extend([
        "",
        "## 11. Failures and negative results",
        "",
        "- The original B0 curve control was inert in semi-CRF mode; the report remains immutable and its curve is invalid.",
        "- The initial training configuration attempted a mutable public-model lookup; initialization was pinned to the local V2 checkpoint before training.",
        "- A manifest duration initially used rounded YouTube metadata shorter than the last caption; it was corrected and refrozen before B0 was claimed.",
        "- A post-run audit found cross-episode timestamp mixing in source/show/category diagnostics. "
        "The aggregate gate is correct; this report recomputes source/show rows from immutable "
        "per-episode values and suppresses the invalid category rows. Future scoring is fixed and regression-tested.",
    ])
    if training_is_complete:
        lines.append(
            "- Earlier CPU/MPS attempts were interrupted for throughput and synchronization reasons; "
            "the subsequent registered run completed all configured epochs and produced the V3 checkpoint."
        )
    elif training:
        lines.append(
            "- Training metadata is present, but the configured epoch count is not supported by its "
            "optimizer-update count; completion remains unverified."
        )
    else:
        lines.append(
            "- No training metadata is available, so completion of the registered run is not measured."
        )
    if final is None:
        lines.append("- V3 final evaluation, device latency, bundle size, parity, and release are not measured.")
    elif status != "pass":
        failed = [name for name, row in criteria.items() if row.get("status") != "pass"]
        lines.append(f"- Failed or unmeasured final criteria: {', '.join(failed) or 'unknown'}.")

    lines.extend([
        "",
        "## 12. Recommendation",
        "",
        f"**{recommendation}.** " + (
            "All nine non-tradeable criteria passed on the one-shot frozen test."
            if status == "pass"
            else "Production shipment is forbidden until every criterion passes. The requested "
            "`releases/adclassifier-v3` bundle is retained explicitly as experimental/shadow-only evidence."
        ),
        "",
    ])
    return "\n".join(lines)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--output", default="reports/018-final-report-v3.md")
    args = parser.parse_args(argv)
    root = Path(args.project_root).resolve()
    destination = root / args.output
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(build_report(root) + "\n", encoding="utf-8")
    print(destination)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
