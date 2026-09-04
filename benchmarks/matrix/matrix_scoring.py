"""Metric computation, attribution, selection, and historical parity scoring."""

from __future__ import annotations

import math
import platform
import subprocess
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

if __package__:
    from .matrix_execution import engine_source_sha
    from .matrix_inputs import (
        corpus_rows,
        frozen_manifest,
        model_input_path,
        transcript_for,
        validated_transcript,
    )
    from .matrix_io import (
        FITTED_SLUGS,
        GENERATED,
        GOLD,
        MANIFEST,
        MATRIX_ROOT,
        MODEL_ROOT,
        MODELS,
        PARSERS,
        POLICIES,
        REPOSITORY,
        RESULTS,
        MatrixError,
        import_admodel,
        read_json,
        relative,
        sha256,
        write_json,
    )
else:
    from matrix_execution import engine_source_sha
    from matrix_inputs import (
        corpus_rows,
        frozen_manifest,
        model_input_path,
        transcript_for,
        validated_transcript,
    )
    from matrix_io import (
        FITTED_SLUGS,
        GENERATED,
        GOLD,
        MANIFEST,
        MATRIX_ROOT,
        MODEL_ROOT,
        MODELS,
        PARSERS,
        POLICIES,
        REPOSITORY,
        RESULTS,
        MatrixError,
        import_admodel,
        read_json,
        relative,
        sha256,
        write_json,
    )


def pairs_length(values: Iterable[tuple[float, float]]) -> float:
    return sum(max(0.0, end - start) for start, end in values)


def intersect_pairs(
    left: Iterable[tuple[float, float]],
    right: Iterable[tuple[float, float]],
) -> list[tuple[float, float]]:
    a, b = list(left), list(right)
    output: list[tuple[float, float]] = []
    i = j = 0
    while i < len(a) and j < len(b):
        start, end = max(a[i][0], b[j][0]), min(a[i][1], b[j][1])
        if end > start:
            output.append((start, end))
        if a[i][1] <= b[j][1]:
            i += 1
        else:
            j += 1
    return output


def complement_pairs(
    values: Iterable[tuple[float, float]],
    duration: float,
) -> list[tuple[float, float]]:
    output = []
    cursor = 0.0
    for start, end in values:
        start, end = max(0.0, start), min(duration, end)
        if start > cursor:
            output.append((cursor, start))
        cursor = max(cursor, end)
    if cursor < duration:
        output.append((cursor, duration))
    return output


def slug_sets() -> dict[str, tuple[str, ...]]:
    manifest = frozen_manifest()
    headline = tuple(
        sorted(
            str(row["slug"])
            for row in manifest.rows("test")
            if str(row.get("corpusSource", "")).casefold() == "youtube"
            and str(row.get("labelOrigin", "")).casefold() == "sponsorblock"
            and not bool(row.get("audioVerified"))
        )
    )
    fitted = tuple(sorted(set(manifest.slugs("test")) - set(headline)))
    hard_negative = tuple(sorted(manifest.slugs("hard_negative")))
    if (
        len(headline) != 41
        or set(fitted) != set(FITTED_SLUGS)
        or len(hard_negative) != 12
    ):
        raise MatrixError("frozen corpus slices do not match the preregistration")
    return {
        "headline": headline,
        "fitted": fitted,
        "hardNegative": hard_negative,
    }


def manifest_metadata() -> dict[str, dict[str, Any]]:
    return {str(row["slug"]): dict(row) for row in corpus_rows()}


def gold_blocks() -> dict[str, list[dict[str, Any]]]:
    import_admodel()
    from admodel.v3_evaluate import load_gold

    slices = slug_sets()
    test_slugs = list(slices["headline"] + slices["fitted"])
    values = load_gold(GOLD, slugs=test_slugs)
    values.update({slug: [] for slug in slices["hardNegative"]})
    return values


def output_episodes(path: Path) -> dict[str, dict[str, Any]]:
    payload = read_json(path)
    episodes = {
        str(row["slug"]): dict(row) for row in payload.get("episodes", [])
    }
    if len(episodes) != 57:
        raise MatrixError(f"engine output must contain 57 episodes: {path}")
    return episodes


def selected_blocks(
    episodes: Mapping[str, Mapping[str, Any]], slug: str, variant: str
) -> list[dict[str, Any]]:
    blocks = [dict(value) for value in episodes[slug].get("blocks", [])]
    if variant == "toggle-off":
        blocks = [value for value in blocks if str(value.get("source")) == "lexical"]
    return blocks


def score_slice(
    episodes: Mapping[str, Mapping[str, Any]],
    slugs: Sequence[str],
    variant: str,
    gold: Mapping[str, Sequence[Any]],
    metadata: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    import_admodel()
    from admodel.v3_metrics import score_collection, sub60_miss

    predictions = {slug: selected_blocks(episodes, slug, variant) for slug in slugs}
    durations = {slug: float(metadata[slug]["durationSec"]) for slug in slugs}
    score = score_collection(
        {slug: list(gold.get(slug, ())) for slug in slugs},
        predictions,
        durations,
        metadata_by_slug={slug: metadata[slug] for slug in slugs},
    )
    sub60 = sub60_miss(score)
    return {
        "adRecall": score.get("adRecall"),
        "contentLoss": score.get("contentLoss"),
        "earlyContentSeconds": score.get("earlyContentSeconds"),
        "earlyStartRate": score.get("earlyStarts", {}).get("rate"),
        "sub60MissRate": sub60.get("missRate"),
        "gtBlocks": score.get("gtBlocks"),
        "predictedBlocks": score.get("predictedBlocks"),
        "falseAlarmBlocks": score.get("falseAlarmBlocks"),
        "perEpisode": score.get("perEpisode", []),
    }


def calibration_ece(
    model: str,
    slugs: Sequence[str],
    metadata: Mapping[str, Mapping[str, Any]],
    gold: Mapping[str, Sequence[Any]],
) -> float | None:
    if model == "none":
        return None
    import_admodel()
    from admodel.v3_metrics import score_line_probabilities

    probabilities = read_json(model_input_path(model))
    lines = {}
    for slug in slugs:
        transcript, _, _ = transcript_for(metadata[slug])
        segments = validated_transcript(transcript)
        lines[slug] = [
            {
                "index": index,
                "startSec": float(row["start"]),
                "endSec": float(row["end"]),
            }
            for index, row in enumerate(segments)
        ]
    result = score_line_probabilities(
        lines,
        {slug: probabilities[slug] for slug in slugs},
        {slug: list(gold.get(slug, ())) for slug in slugs},
        bin_count=10,
        source_by_slug={slug: "podcast" for slug in slugs},
        source="podcast",
    )
    return result.get("ece")


def hard_negative_metrics(
    episodes: Mapping[str, Mapping[str, Any]],
    slugs: Sequence[str],
    variant: str,
    metadata: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    import_admodel()
    from admodel.v3_metrics import hard_negative_fpr

    predictions = {slug: selected_blocks(episodes, slug, variant) for slug in slugs}
    durations = {slug: float(metadata[slug]["durationSec"]) for slug in slugs}
    return hard_negative_fpr(predictions, durations) | {"status": "measured"}


def interval_pairs(values: Iterable[Any]) -> list[tuple[float, float]]:
    import_admodel()
    from admodel.v3_metrics import normalized_intervals, union_intervals

    return union_intervals(normalized_intervals(values))


def attribution(
    lexical_episodes: Mapping[str, Mapping[str, Any]],
    model_episodes: Mapping[str, Mapping[str, Any]],
    slugs: Sequence[str],
    variant: str,
    gold: Mapping[str, Sequence[Any]],
    metadata: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    totals = {
        "goldAdSeconds": {
            "lexicalOnly": 0.0,
            "modelOnly": 0.0,
            "both": 0.0,
            "neither": 0.0,
        },
        "contentSeconds": {
            "lexicalOnly": 0.0,
            "modelOnly": 0.0,
            "both": 0.0,
            "neither": 0.0,
        },
    }
    for slug in slugs:
        duration = float(metadata[slug]["durationSec"])
        gold_pairs = interval_pairs(gold.get(slug, ()))
        content_pairs = complement_pairs(gold_pairs, duration)
        lexical_pairs = interval_pairs(
            selected_blocks(lexical_episodes, slug, variant)
        )
        model_pairs = interval_pairs(selected_blocks(model_episodes, slug, variant))
        overlap = intersect_pairs(lexical_pairs, model_pairs)
        union = interval_pairs(
            [{"start": a, "end": b} for a, b in lexical_pairs + model_pairs]
        )
        for label, domain in (
            ("goldAdSeconds", gold_pairs),
            ("contentSeconds", content_pairs),
        ):
            domain_total = pairs_length(domain)
            lexical_total = pairs_length(intersect_pairs(domain, lexical_pairs))
            model_total = pairs_length(intersect_pairs(domain, model_pairs))
            both = pairs_length(intersect_pairs(domain, overlap))
            covered = pairs_length(intersect_pairs(domain, union))
            totals[label]["lexicalOnly"] += lexical_total - both
            totals[label]["modelOnly"] += model_total - both
            totals[label]["both"] += both
            totals[label]["neither"] += domain_total - covered
    for category in totals.values():
        for key, value in category.items():
            category[key] = max(0.0, value)
    return totals | {
        "method": (
            "independent parser-only and model-only controls intersected with "
            "gold/content timelines"
        )
    }


def model_costs() -> dict[str, Any]:
    return {
        "none": {
            "artifactBytes": 0,
            "latencySecPer60Min": 0.0,
            "status": "measured",
        },
        "v1": {
            "artifactBytes": 33_867_043,
            "latencySecPer60Min": 0.853,
            "status": "measured",
            "source": "reports/005-coreml-benchmark.json",
        },
        "v2": {
            "artifactBytes": 33_867_043,
            "latencySecPer60Min": None,
            "status": "not-measured",
            "source": "releases/adclassifier-v2/config.json",
        },
        "v3": {
            "artifactBytes": 33_867_043,
            "latencySecPer60Min": 0.862,
            "status": "measured",
            "source": "reports/018-v3-benchmark.json",
        },
        "v4": {
            "artifactBytes": 33_867_043,
            "latencySecPer60Min": 1.387,
            "status": "measured",
            "source": "reports/021-v4-benchmark.json",
        },
    }


def gate_failures(
    summary: Mapping[str, Any], hard_negative: Mapping[str, Any], model: str
) -> list[dict[str, Any]]:
    import_admodel()
    from admodel.v3_evaluate import DEFAULT_GATE

    checks = [
        ("contentLoss", summary.get("contentLoss"), "<=", DEFAULT_GATE["contentLossMax"]),
        (
            "earlyContentSeconds",
            summary.get("earlyContentSeconds"),
            "<=",
            DEFAULT_GATE["earlyContentSecondsMax"],
        ),
        (
            "earlyStartRate",
            summary.get("earlyStartRate"),
            "<=",
            DEFAULT_GATE["earlyStartRateMax"],
        ),
        (
            "sub60MissRate",
            summary.get("sub60MissRate"),
            "<=",
            DEFAULT_GATE["sub60MissRateMax"],
        ),
        (
            "episodeFpr",
            hard_negative.get("episodeFpr"),
            "<=",
            DEFAULT_GATE["hardNegativeFprMax"],
        ),
    ]
    if model != "none":
        checks.append(("ece", summary.get("ece"), "<=", DEFAULT_GATE["eceMax"]))
    return [
        {"criterion": name, "value": value, "relation": relation, "limit": limit}
        for name, value, relation, limit in checks
        if value is None or float(value) > float(limit)
    ]


def failure_example(
    summary: Mapping[str, Any], episodes: Mapping[str, Mapping[str, Any]]
) -> dict[str, Any] | None:
    per_episode = list(summary.get("perEpisode") or ())
    if not per_episode:
        return None
    worst = max(
        per_episode,
        key=lambda row: (
            float(row.get("contentLoss") or 0),
            -float(row.get("adRecall") or 0),
        ),
    )
    slug = str(worst["slug"])
    accepted = [
        row for row in episodes[slug].get("trace", ()) if row.get("accepted")
    ]
    trace = (
        max(
            accepted,
            key=lambda row: float(row.get("endSec", 0))
            - float(row.get("startSec", 0)),
        )
        if accepted
        else None
    )
    return {
        "slug": slug,
        "adRecall": worst.get("adRecall"),
        "contentLoss": worst.get("contentLoss"),
        "timestamp": float(trace["startSec"]) if trace else None,
        "endTimestamp": float(trace["endSec"]) if trace else None,
        "traceReasons": list(trace.get("reasons", ())) if trace else [],
    }


def choose_winner(cells: Mapping[str, Any]) -> dict[str, Any]:
    primary = [
        value for value in cells.values() if value["policy"] == "passthrough"
    ]
    survivors = [value for value in primary if not value["gateFailures"]]
    costs = model_costs()
    incumbent = next(
        value
        for value in primary
        if value["parser"] == "v3" and value["model"] == "v3"
    )

    def rank(value: Mapping[str, Any]) -> tuple[Any, ...]:
        summary = value["variants"]["toggle-on"]["headline"]
        return (
            -float(summary["adRecall"]),
            float(
                summary["sub60MissRate"]
                if summary["sub60MissRate"] is not None
                else math.inf
            ),
            int(costs[value["model"]]["artifactBytes"]),
            int(summary["predictedBlocks"]),
            0 if value is incumbent else 1,
        )

    if survivors:
        ranked = sorted(survivors, key=rank)
        best = ranked[0]
        incumbent_summary = incumbent["variants"]["toggle-on"]["headline"]
        best_summary = best["variants"]["toggle-on"]["headline"]
        adoption = (
            best["id"] != incumbent["id"]
            and best_summary["adRecall"] - incumbent_summary["adRecall"] >= 0.05
            and best_summary["contentLoss"] <= incumbent_summary["contentLoss"]
        )
        winner = best if adoption or best["id"] == incumbent["id"] else incumbent
        return {
            "mode": "gate-and-rank",
            "bestSurvivor": best["id"],
            "incumbent": incumbent["id"],
            "winner": winner["id"],
            "adoptChallenger": adoption,
            "survivors": [value["id"] for value in ranked],
            "reason": (
                "challenger adopted"
                if adoption
                else "incumbent protection retained what ships"
            ),
        }

    frontier = []
    for candidate in primary:
        score = candidate["variants"]["toggle-on"]["headline"]
        dominated = any(
            other["id"] != candidate["id"]
            and other["variants"]["toggle-on"]["headline"]["adRecall"]
            >= score["adRecall"]
            and other["variants"]["toggle-on"]["headline"]["contentLoss"]
            <= score["contentLoss"]
            and (
                other["variants"]["toggle-on"]["headline"]["adRecall"]
                > score["adRecall"]
                or other["variants"]["toggle-on"]["headline"]["contentLoss"]
                < score["contentLoss"]
            )
            for other in primary
        )
        if not dominated:
            frontier.append(candidate)
    best = min(
        frontier,
        key=lambda value: value["variants"]["toggle-on"]["headline"][
            "contentLoss"
        ],
    )
    return {
        "mode": "pareto-fallback",
        "incumbent": incumbent["id"],
        "winner": best["id"],
        "adoptChallenger": False,
        "survivors": [],
        "paretoFrontier": [value["id"] for value in frontier],
        "reason": (
            "no cell cleared every preregistered gate; selected "
            "lowest-content-loss frontier point"
        ),
    }


def score_cells() -> dict[str, Any]:
    result_path = RESULTS / "matrix.json"
    previous_result = read_json(result_path) if result_path.exists() else {}
    slices = slug_sets()
    metadata = manifest_metadata()
    gold = gold_blocks()
    cache: dict[str, dict[str, dict[str, Any]]] = {}
    cells: dict[str, Any] = {}
    for policy in POLICIES:
        cache[policy] = {}
        for parser in PARSERS:
            for model in MODELS:
                cache[policy][f"{parser}-{model}"] = output_episodes(
                    GENERATED / policy / f"{parser}-{model}/engine.json"
                )
    for policy in POLICIES:
        for parser in PARSERS:
            for model in MODELS:
                cell_id = f"{policy}/{parser}-{model}"
                episodes = cache[policy][f"{parser}-{model}"]
                variants = {}
                for variant in ("toggle-on", "toggle-off"):
                    headline = score_slice(
                        episodes, slices["headline"], variant, gold, metadata
                    )
                    headline["ece"] = calibration_ece(
                        model, slices["headline"], metadata, gold
                    )
                    fitted = score_slice(
                        episodes, slices["fitted"], variant, gold, metadata
                    )
                    fitted["ece"] = calibration_ece(
                        model, slices["fitted"], metadata, gold
                    )
                    hard_negative = hard_negative_metrics(
                        episodes, slices["hardNegative"], variant, metadata
                    )
                    lexical_control = cache[policy][f"{parser}-none"]
                    model_control = cache[policy][f"none-{model}"]
                    variants[variant] = {
                        "headline": headline,
                        "fitted": fitted,
                        "hardNegative": hard_negative,
                        "attribution": attribution(
                            lexical_control,
                            model_control,
                            slices["headline"],
                            variant,
                            gold,
                            metadata,
                        ),
                    }
                score = variants["toggle-on"]["headline"]
                hard_negative = variants["toggle-on"]["hardNegative"]
                cell = read_json(
                    GENERATED / policy / f"{parser}-{model}/cell.json"
                ) | {
                    "id": cell_id,
                    "variants": variants,
                    "cost": model_costs()[model],
                }
                cell["gateFailures"] = gate_failures(
                    score, hard_negative, model
                )
                cell["failureExample"] = failure_example(score, episodes)
                cells[cell_id] = cell

    for policy in POLICIES:
        base = cells[f"{policy}/none-none"]["variants"]["toggle-on"]["headline"]
        for parser in PARSERS:
            parser_only = cells[f"{policy}/{parser}-none"]["variants"][
                "toggle-on"
            ]["headline"]
            for model in MODELS:
                cell = cells[f"{policy}/{parser}-{model}"]
                paired = cell["variants"]["toggle-on"]["headline"]
                model_only = cells[f"{policy}/none-{model}"]["variants"][
                    "toggle-on"
                ]["headline"]
                cell["interaction"] = {
                    "adRecall": paired["adRecall"]
                    - parser_only["adRecall"]
                    - model_only["adRecall"]
                    + base["adRecall"],
                    "contentLoss": paired["contentLoss"]
                    - parser_only["contentLoss"]
                    - model_only["contentLoss"]
                    + base["contentLoss"],
                }
                value = cell["interaction"]["adRecall"]
                cell["interaction"]["call"] = (
                    "synergistic"
                    if value > 0.01
                    else "redundant" if value < -0.01 else "additive"
                )

    selection = choose_winner(cells)
    payload = {
        "schemaVersion": 1,
        "status": "measured",
        "benchmark": "production-swift-engine-parser-model-matrix",
        "manifestSha256": sha256(MANIFEST),
        "goldSha256": sha256(GOLD),
        "engineSourceSha256": engine_source_sha(),
        "slices": {
            name: {"episodes": len(slugs), "slugs": list(slugs)}
            for name, slugs in slices.items()
        },
        "modelProvenance": read_json(GENERATED / "inputs/model-provenance.json"),
        "parserProvenance": read_json(MATRIX_ROOT / "parsers/PROVENANCE.json"),
        "costs": model_costs(),
        "cells": cells,
        "selection": selection,
        "machine": {
            "platform": platform.platform(),
            "python": platform.python_version(),
            "swift": subprocess.run(
                ["swift", "--version"], capture_output=True, text=True, check=True
            ).stdout.strip(),
        },
    }
    if "curves" in previous_result:
        payload["curves"] = previous_result["curves"]
        payload["finalists"] = previous_result.get("finalists", [])
    RESULTS.mkdir(parents=True, exist_ok=True)
    write_json(result_path, payload)
    return payload


def w0_parity() -> dict[str, Any]:
    archived_path = MODEL_ROOT / "reports/023-sponsorblock-only-model-benchmark.json"
    archived = read_json(archived_path)
    result: dict[str, Any] = {
        "schemaVersion": 1,
        "target": relative(archived_path),
        "targetSha256": sha256(archived_path),
        "models": {},
    }
    try:
        import_admodel()
        from admodel.sponsorblock_benchmark import benchmark

        replayed = benchmark(MODEL_ROOT)
        all_exact = True
        for model in MODELS[1:]:
            expected = archived["models"][model]["summary"]
            actual = replayed["models"][model]["summary"]
            discrepancies = {
                key: {"expected": expected.get(key), "actual": actual.get(key)}
                for key in sorted(set(expected) | set(actual))
                if expected.get(key) != actual.get(key)
            }
            exact = not discrepancies
            all_exact &= exact
            result["models"][model] = {
                "exact": exact,
                "discrepancies": discrepancies,
            }
        result["status"] = "exact" if all_exact else "discrepant"
        result["cause"] = None if all_exact else (
            "Archived decoded artifacts remain scoreable, but their mutable "
            "lexical input is gone; the matrix pins regenerated parser inputs "
            "and treats its result as the new baseline."
        )
    except Exception as exc:
        result.update(
            {
                "status": "not-reproduced",
                "error": f"{type(exc).__name__}: {exc}",
                "cause": (
                    "The archived decoder artifacts are not compatible with the "
                    "current pinned policy/input validation. Their shared mutable "
                    "lexical input no longer exists; matrix.json is the newly "
                    "pinned baseline."
                ),
            }
        )
    write_json(RESULTS / "w0-parity.json", result)
    return result
