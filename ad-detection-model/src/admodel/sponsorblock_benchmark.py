"""Compare V1/V2/V3/V4 using only held-out YouTube SponsorBlock labels."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Mapping, Sequence

from .provenance import file_sha256, write_sidecar
from .v3_evaluate import (
    FrozenManifest,
    _metadata,
    evaluate_curve,
    evaluate_operating_point,
    load_frozen_manifest,
    load_gold,
    load_prediction_artifact,
)


MODELS = {
    "v1": "data/generated/v3/v1-prediction-artifact.json",
    "v2": "data/generated/v3/v2-prediction-artifact.json",
    "v3": "data/generated/v3/v3-prediction-artifact.json",
    "v4": "data/generated/v3/v4-prediction-artifact.json",
}
THRESHOLDS = (0.50, 0.60, 0.70, 0.80, 0.88, 0.92, 0.96, 0.98, 0.99)


class SponsorBlockBenchmarkError(RuntimeError):
    pass


def sponsorblock_manifest(root: Path) -> tuple[FrozenManifest, dict[str, Any]]:
    original = load_frozen_manifest(root / "data/manifests/splits-v3.json")
    rows = tuple(
        dict(row) for row in original.rows("test")
        if str(row.get("corpusSource", "")).casefold() == "youtube"
        and str(row.get("labelOrigin", "")).casefold() == "sponsorblock"
        and not bool(row.get("audioVerified"))
    )
    if len(rows) != 41:
        raise SponsorBlockBenchmarkError(f"expected 41 SponsorBlock-only test rows, got {len(rows)}")
    if any(row.get("episodePath") is None for row in rows):
        raise SponsorBlockBenchmarkError("SponsorBlock benchmark row is missing its immutable episode source")
    partitions = {name: () for name in original.partitions}
    partitions["test"] = rows
    filtered = FrozenManifest(
        path=original.path,
        payload=original.payload,
        content_sha256=original.content_sha256,
        partitions=partitions,
    )
    ids = {str(row["slug"]) for row in rows}

    v3_training = set(original.slugs("train")) | set(original.slugs("dev")) | set(original.slugs("calibration")) | set(original.slugs("hard_negative"))
    v3_training_shows = {
        str(row.get("show", ""))
        for partition in ("train", "dev", "calibration", "hard_negative")
        for row in original.rows(partition)
    }
    v4_payload = json.loads((root / "data/manifests/v4-episodes.json").read_text(encoding="utf-8"))
    v4_training = {str(row["slug"]) for row in v4_payload["rows"]}
    v4_training_shows = {str(row.get("channel", "")) for row in v4_payload["rows"]}
    v1_splits = json.loads((root / "data/manifests/splits.json").read_text(encoding="utf-8"))
    v2_splits = json.loads((root / "data/manifests/splits-v2.json").read_text(encoding="utf-8"))
    v1_train_shows = set(v1_splits["train"])
    v2_train_shows = set(v2_splits["train"])
    all_episodes = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    v1_training = {
        str(row.get("slug")) for row in all_episodes
        if str(row.get("show", "")) in v1_train_shows
    }
    v2_training = {
        str(row.get("slug")) for row in all_episodes
        if str(row.get("show", "")) in v2_train_shows
    }
    benchmark_shows = {str(row.get("show", "")) for row in rows}
    overlaps = {
        "v1EpisodeIds": sorted(ids & v1_training),
        "v1Shows": sorted(benchmark_shows & v1_train_shows),
        "v2EpisodeIds": sorted(ids & v2_training),
        "v2Shows": sorted(benchmark_shows & v2_train_shows),
        "v3EpisodeIds": sorted(ids & v3_training),
        "v3Shows": sorted(benchmark_shows & v3_training_shows),
        "v4EpisodeIds": sorted(ids & v4_training),
        "v4Shows": sorted(benchmark_shows & v4_training_shows),
    }
    if any(overlaps.values()):
        raise SponsorBlockBenchmarkError(f"benchmark data entered model training: {overlaps}")
    provenance = {
        "episodes": len(rows),
        "hours": sum(float(row["durationSec"]) for row in rows) / 3600.0,
        "shows": sorted(benchmark_shows),
        "labelOrigin": "SponsorBlock sponsor category API response",
        "corpusSource": "YouTube captions",
        "audioVerifiedRowsIncluded": 0,
        "lunaAnnotatedRowsIncluded": 0,
        "trainingOverlap": overlaps,
        "slugs": sorted(ids),
    }
    return filtered, provenance


def _summary(operating: Mapping[str, Any]) -> dict[str, Any]:
    score = operating["score"]
    return {
        "adRecall": score.get("adRecall"),
        "contentLoss": score.get("contentLoss"),
        "earlyContentSeconds": score.get("earlyContentSeconds"),
        "earlyStartRate": score.get("earlyStartRate"),
        "sub60MissRate": operating.get("sub60", {}).get("missRate"),
        "ece": operating.get("lineCalibration", {}).get("ece"),
        "goldBlocks": score.get("gtBlocks"),
        "predictedBlocks": score.get("predictedBlocks"),
    }


def benchmark(project_root: str | Path = ".") -> dict[str, Any]:
    root = Path(project_root).resolve()
    manifest, provenance = sponsorblock_manifest(root)
    metadata, durations = _metadata(manifest, "test")
    gold = load_gold(root / "data/manifests/v3-gold.json", slugs=metadata)
    provenance["goldSponsorBlocks"] = sum(len(gold[slug]) for slug in metadata)
    policy_sha = file_sha256(root / "../app/ListenArc/Resources/AdModel/engine-policy.json")
    results: dict[str, Any] = {}
    for model_version, relative in MODELS.items():
        artifact = load_prediction_artifact(
            root / relative,
            manifest_sha256=manifest.content_sha256,
            policy_sha256=policy_sha,
            required_slugs=metadata,
            durations=durations,
            require_decoded=True,
            expected_model_version=model_version,
        )
        operating = evaluate_operating_point(
            manifest, artifact, partition="test", gold_by_slug=gold, reliability_bins=10,
        )
        curve = evaluate_curve(
            manifest, artifact, partition="test", gold_by_slug=gold, thresholds=THRESHOLDS,
        )
        results[model_version] = {
            "predictionArtifact": str(artifact.path),
            "calibrationSha256": artifact.calibration_sha256,
            "operatingPoint": operating,
            "curve": curve,
            "summary": _summary(operating),
        }
    return {
        "schemaVersion": 1,
        "status": "measured",
        "benchmark": "held-out-youtube-sponsorblock-only",
        "manifestSha256": manifest.content_sha256,
        "decoderPolicySha256": policy_sha,
        "provenance": provenance,
        "models": results,
        "method": "same 41 episodes, SponsorBlock gold, production Swift decoder/policy, operating point, and preregistered curve for V2/V3/V4",
    }


def markdown(payload: Mapping[str, Any]) -> str:
    provenance = payload["provenance"]
    lines = [
        "# SponsorBlock-only model benchmark", "",
        f"This benchmark contains {provenance['episodes']} held-out YouTube podcast episodes ",
        f"({provenance['hours']:.2f} hours) and {provenance['goldSponsorBlocks']} SponsorBlock sponsor blocks. ",
        "It contains zero audio-verified/manual rows and zero Luna-annotated rows. ",
        "Episode and show overlap checks are empty for every model's training data.", "",
        "| Model | Ad recall | Content loss | Early content seconds | Sub-60 miss rate | ECE |", "|---|---:|---:|---:|---:|---:|",
    ]
    for name in ("v1", "v2", "v3", "v4"):
        value = payload["models"][name]["summary"]
        lines.append(
            f"| {name.upper()} | {value['adRecall']:.4f} | {value['contentLoss']:.4f} | "
            f"{value['earlyContentSeconds']:.2f} | {value['sub60MissRate']:.4f} | {value['ece']:.4f} |"
        )
    lines.extend(["", "The JSON report contains every per-episode score and all nine common decoder-threshold operating points.", ""])
    return "\n".join(lines)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--output", default="reports/023-sponsorblock-only-model-benchmark.json")
    args = parser.parse_args(argv)
    root = Path(args.project_root).resolve()
    result = benchmark(root)
    output = root / args.output
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(output, root, {"benchmark": result["benchmark"], "models": sorted(MODELS)})
    markdown_path = output.with_suffix(".md")
    markdown_path.write_text(markdown(result), encoding="utf-8")
    write_sidecar(markdown_path, root, {"benchmark": result["benchmark"], "models": sorted(MODELS)})
    print(json.dumps({name: row["summary"] for name, row in result["models"].items()}, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
    v1_training = {
        str(row.get("slug")) for row in all_episodes
        if str(row.get("show", "")) in v1_train_shows
    }
