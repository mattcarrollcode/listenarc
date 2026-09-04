from __future__ import annotations

import argparse
import csv
import hashlib
import html
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict, deque
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Protocol, Sequence

from .v3_corpus_acquisition import ImmutableRawCache, YTDlpProvider, fetch_candidates
from .v3_corpus_common import (
    DEFAULT_MIN_ACCEPTED, PreflightResult, ReferenceRead, V3Error, V3_VERSION,
    VideoCandidate, _write_json, canonical_json_bytes, config_hash, load_candidates,
    load_config, manifest_hash, resolve_path, sha256_bytes, validate_candidates,
)
from .v3_corpus_manifest import (
    build_episode_artifacts, collect_sponsor_reads, deduplicate_sponsor_reads,
    freeze_json_manifest, read_preflight_report, validate_dataset,
    write_accepted_manifest, write_dataset_report, write_dedup_report,
    write_preflight_report,
)
from .v3_corpus_validation import build_reference_index, preflight_candidate, reference_test_names

def discover(config_path: str | os.PathLike[str], *, root: Path) -> list[VideoCandidate]:
    config = load_config(resolve_path(root, config_path))
    manifest_path = resolve_path(root, str(config["manifest"]))
    rows = load_candidates(manifest_path)
    errors = validate_candidates(rows)
    if errors:
        raise V3Error("candidate manifest invalid: " + "; ".join(errors))
    return rows


def _config_reference(root: Path, config: Mapping[str, Any]) -> tuple[list[str], list[ReferenceRead], list[str]]:
    splits_path = str(config.get("splits", "data/manifests/splits-v2.json"))
    episodes_path = str(config.get("episodes", "data/manifests/episodes.json"))
    names, reads = build_reference_index(
        root,
        splits_path=splits_path,
        episodes_path=episodes_path,
        labels_path=str(config.get("labels", "data/manifests/labels-v2.json")),
    )
    return names, reads, reference_test_names(root, splits_path=splits_path, episodes_path=episodes_path)


def command_main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--config", default="configs/v3-corpus.yaml")
    parser.add_argument("--manifest")
    parser.add_argument("--video-id")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--min-accepted", type=int)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("discover", "fetch", "preflight", "build", "freeze", "validate", "report", "all"):
        child = sub.add_parser(name)
        # Accept the documented ``discover --config ...`` form as well as the
        # global ``--config ... discover`` form.  Suppressed defaults ensure a
        # child parser does not erase a value parsed by the parent parser.
        child.add_argument("--project-root", default=argparse.SUPPRESS)
        child.add_argument("--config", default=argparse.SUPPRESS)
        child.add_argument("--manifest", default=argparse.SUPPRESS)
        child.add_argument("--video-id", default=argparse.SUPPRESS)
        child.add_argument("--force", action="store_true", default=argparse.SUPPRESS)
        child.add_argument("--offline", action="store_true", default=argparse.SUPPRESS)
        child.add_argument("--min-accepted", type=int, default=argparse.SUPPRESS)
    args = parser.parse_args(list(argv) if argv is not None else None)
    root = Path(args.project_root).resolve()
    config = load_config(resolve_path(root, args.config))
    manifest_path = resolve_path(root, args.manifest or str(config["manifest"]))
    candidates = load_candidates(manifest_path)
    if args.video_id:
        candidates = [row for row in candidates if row.youtube_id == args.video_id]
        if not candidates:
            raise V3Error(f"unknown video id: {args.video_id}")
    errors = validate_candidates(candidates)
    if errors:
        raise V3Error("candidate manifest invalid: " + "; ".join(errors))
    reports_root = resolve_path(root, str(config.get("reports_dir", "data/reports/v3")))
    cache = ImmutableRawCache(resolve_path(root, str(config.get("raw_dir", "data/raw/v3"))))
    if args.command == "discover":
        output = resolve_path(root, str(config.get("discovered_manifest", "data/manifests/v3-discovered.json")))
        _write_json(output, {"dataset_version": V3_VERSION, "rows": [row.as_dict() for row in candidates], "manifest_sha256": sha256_bytes(canonical_json_bytes([row.as_dict() for row in candidates]))})
        print(output)
        return 0
    if args.command in {"fetch", "all"}:
        if args.offline:
            raise V3Error("fetch requires network; omit --offline")
        reference_names, reference_reads, test_names = _config_reference(root, config)
        results = fetch_candidates(
            candidates,
            cache=cache,
            provider=YTDlpProvider(),
            force=args.force,
            reference_names=reference_names,
            reference_reads=reference_reads,
            test_reference_names=test_names,
            coverage_tolerance=float(config.get("coverage_tolerance_seconds", DEFAULT_COVERAGE_TOLERANCE_SECONDS)),
            similarity_threshold=float(config.get("sponsor_similarity_threshold", SPONSOR_SIMILARITY_THRESHOLD)),
            sleep_seconds=float(config.get("request_sleep_seconds", 0.15)),
        )
        write_preflight_report(results, reports_root / "preflight")
        if args.command == "fetch":
            return 0
    else:
        report_path = reports_root / "preflight.json"
        if not report_path.exists():
            raise V3Error(f"preflight report missing: {report_path}; run fetch or provide cached fixtures")
        results = read_preflight_report(report_path)
    reference_names, reference_reads, test_names = _config_reference(root, config)
    if args.command == "preflight":
        refreshed: list[PreflightResult] = []
        for result in results:
            candidate = result.candidate
            caption = cache.read("captions", candidate.youtube_id, result.transcript_raw_sha256)
            sponsor = cache.read("sponsorblock", candidate.youtube_id, result.sponsorblock_raw_sha256)
            refreshed.append(preflight_candidate(
                candidate,
                transcript_payload=caption[0] if caption else None,
                sponsor_payload=sponsor[0] if sponsor else None,
                transcript_raw_sha256=result.transcript_raw_sha256,
                sponsorblock_raw_sha256=result.sponsorblock_raw_sha256,
                metadata_raw_sha256=result.metadata_raw_sha256,
                transcript_language=result.transcript_language,
                transcript_generated=result.transcript_generated,
                retrieved_at=result.retrieved_at,
                reference_names=reference_names,
                reference_reads=reference_reads,
                test_reference_names=test_names,
                coverage_tolerance=float(config.get("coverage_tolerance_seconds", DEFAULT_COVERAGE_TOLERANCE_SECONDS)),
                similarity_threshold=float(config.get("sponsor_similarity_threshold", SPONSOR_SIMILARITY_THRESHOLD)),
            ))
        results = refreshed
        write_preflight_report(results, reports_root / "preflight")
        return 0
    if args.command in {"build", "all"}:
        results = build_episode_artifacts(results, cache=cache, root=root, config=config, reference_names=reference_names, reference_reads=reference_reads, test_reference_names=test_names)
        write_preflight_report(results, reports_root / "preflight")
        accepted_path = resolve_path(root, str(config.get("accepted_manifest", "data/manifests/v3-accepted.json")))
        write_accepted_manifest(
            results,
            accepted_path,
            source_manifest_sha256=manifest_hash(manifest_path),
            config_sha256=config_hash(resolve_path(root, args.config)),
        )
        dedup = deduplicate_sponsor_reads(collect_sponsor_reads(results, cache=cache, root=root, config=config), threshold=float(config.get("sponsor_similarity_threshold", SPONSOR_SIMILARITY_THRESHOLD)))
        write_dedup_report(dedup, reports_root / "sponsor_duplicates.csv")
        write_dataset_report(results, reports_root / "dataset_report.md", dedup=dedup)
        if args.command == "build":
            return 0
    if args.command == "freeze":
        accepted_path = resolve_path(root, str(config.get("accepted_manifest", "data/manifests/v3-accepted.json")))
        destination = resolve_path(root, str(config.get("frozen_manifest", "data/manifests/v3-frozen.json")))
        freeze_json_manifest(accepted_path, destination)
        print(destination)
        return 0
    if args.command == "report":
        write_dataset_report(results, reports_root / "dataset_report.md")
        return 0
    if args.command == "validate":
        summary = validate_dataset(
            results, root=root, config=config,
            min_accepted=args.min_accepted if args.min_accepted is not None else int(config.get("min_accepted_videos", DEFAULT_MIN_ACCEPTED)),
        )
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0 if summary["valid"] else 1
    if args.command == "all":
        accepted_path = resolve_path(root, str(config.get("accepted_manifest", "data/manifests/v3-accepted.json")))
        write_accepted_manifest(
            results,
            accepted_path,
            source_manifest_sha256=manifest_hash(manifest_path),
            config_sha256=config_hash(resolve_path(root, args.config)),
        )
        destination = resolve_path(root, str(config.get("frozen_manifest", "data/manifests/v3-frozen.json")))
        summary = validate_dataset(
            results, root=root, config=config,
            min_accepted=args.min_accepted if args.min_accepted is not None else int(config.get("min_accepted_videos", DEFAULT_MIN_ACCEPTED)),
        )
        if not summary["valid"]:
            print(json.dumps(summary, indent=2, sort_keys=True))
            return 1
        freeze_json_manifest(accepted_path, destination)
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0 if summary["valid"] else 1
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    try:
        return command_main(argv)
    except V3Error as exc:
        print(f"v3-corpus: {exc}", file=sys.stderr)
        return 2
