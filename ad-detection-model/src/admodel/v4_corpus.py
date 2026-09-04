"""Build the clean-room V4 corpus from the user's curated YouTube URL list."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import tempfile
from pathlib import Path
from typing import Any, Mapping, Sequence

from .v3_corpus import canonical_json_bytes, sha256_file

SCHEMA_VERSION = 4
DATASET_VERSION = "v4-youtube-sponsorblock-1"
YOUTUBE_URL_RE = re.compile(
    r"^https?://(?:www\.)?youtube\.com/watch\?(?:[^#]*&)?v=([A-Za-z0-9_-]{11})(?:[&#].*)?$"
)


class V4CorpusError(ValueError):
    """Raised when the curated V4-only corpus is incomplete or inconsistent."""


def _atomic_json(path: Path, payload: Any) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=f".{path.name}.", dir=str(path.parent), text=True
    )
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)
    return path


def curated_urls(path: str | Path) -> tuple[list[str], list[str]]:
    """Return stable unique IDs and explicitly recorded duplicate IDs."""

    source = Path(path)
    if not source.is_file():
        raise V4CorpusError(
            f"curated V4 source list is missing at {source}; "
            "restore data/source-lists/v4-curated-youtube.txt"
        )
    ids: list[str] = []
    duplicates: list[str] = []
    seen: set[str] = set()
    for line_number, raw in enumerate(source.read_text(encoding="utf-8").splitlines(), 1):
        value = raw.strip()
        if not value:
            continue
        match = YOUTUBE_URL_RE.fullmatch(value)
        if match is None:
            raise V4CorpusError(f"{source}:{line_number}: invalid YouTube watch URL")
        video_id = match.group(1)
        if video_id in seen:
            duplicates.append(video_id)
            continue
        seen.add(video_id)
        ids.append(video_id)
    if not ids:
        raise V4CorpusError("curated V4 list is empty")
    return ids, duplicates


def prepare(project_root: str | Path, source_list: str | Path) -> dict[str, Any]:
    root = Path(project_root).resolve()
    source = Path(source_list)
    if not source.is_absolute():
        source = root / source
    source = source.resolve()
    ids, duplicates = curated_urls(source)
    manifest = {
        "schemaVersion": SCHEMA_VERSION,
        "datasetVersion": DATASET_VERSION,
        "sourceList": str(source),
        "sourceListSha256": sha256_file(source),
        "requestedLines": len(ids) + len(duplicates),
        "uniqueVideos": len(ids),
        "duplicates": duplicates,
        "videos": [
            {
                "youtube_id": video_id,
                # Acquisition replaces this sentinel with yt-dlp's immutable
                # metadata channel before emitting V4 episode manifests.
                "channel": f"metadata-pending-{video_id}",
                "partition": "train",
                "expected_sponsorblock": True,
                "enabled": True,
                "diagnosis": "user-curated YouTube podcast with SponsorBlock sponsor annotation",
            }
            for video_id in ids
        ],
    }
    manifest["contentSha256"] = hashlib.sha256(
        canonical_json_bytes(manifest["videos"])
    ).hexdigest()
    _atomic_json(root / "data/manifests/v4-candidates.json", manifest)
    _atomic_json(root / "data/manifests/v4-empty-splits.json", {
        "schemaVersion": SCHEMA_VERSION, "train": [], "dev": [], "calibration": [], "test": []
    })
    _atomic_json(root / "data/manifests/v4-empty-episodes.json", [])
    _atomic_json(root / "data/manifests/v4-empty-labels.json", [])
    return manifest


def _preflight(root: Path) -> Mapping[str, Any]:
    path = root / "data/reports/v4/preflight.json"
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V4CorpusError(f"missing or invalid V4 preflight report: {path}") from exc
    if not isinstance(value, Mapping):
        raise V4CorpusError("V4 preflight report must be an object")
    return value


def finalize(project_root: str | Path) -> dict[str, Any]:
    """Freeze train-only V4 manifests, refusing to silently drop any video."""

    root = Path(project_root).resolve()
    candidate_path = root / "data/manifests/v4-candidates.json"
    candidates = json.loads(candidate_path.read_text(encoding="utf-8"))
    expected_ids = [str(row["youtube_id"]) for row in candidates["videos"]]
    preflight = _preflight(root)
    rows = preflight.get("rows", [])
    accepted = {
        str(row.get("youtube_id")): row
        for row in rows
        if isinstance(row, Mapping) and bool(row.get("accepted"))
    }
    missing = [video_id for video_id in expected_ids if video_id not in accepted]
    if missing:
        reasons = {
            str(row.get("youtube_id")): row.get("rejection_reasons", row.get("rejection_reason"))
            for row in rows if isinstance(row, Mapping) and str(row.get("youtube_id")) in missing
        }
        raise V4CorpusError(
            f"V4 requires every curated video; {len(missing)} are unavailable: {reasons}"
        )

    episode_rows: list[dict[str, Any]] = []
    label_rows: list[dict[str, Any]] = []
    split_rows: list[dict[str, Any]] = []
    for video_id in expected_ids:
        episode_path = root / f"data/normalized/v4/episodes/{video_id}.json"
        try:
            episode = json.loads(episode_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise V4CorpusError(f"missing normalized V4 episode {video_id}") from exc
        transcript = episode.get("transcript", [])
        blocks = episode.get("sponsor_ranges", [])
        metadata_path = root / f"data/raw/v4/metadata/{video_id}.json"
        try:
            metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            raise V4CorpusError(f"missing immutable V4 metadata {video_id}") from exc
        if not isinstance(metadata, Mapping):
            raise V4CorpusError(f"{video_id}: immutable metadata must be an object")
        if not isinstance(transcript, list) or not transcript:
            raise V4CorpusError(f"{video_id}: transcript is empty")
        if not isinstance(blocks, list) or not blocks:
            raise V4CorpusError(f"{video_id}: SponsorBlock sponsor ranges are empty")
        last_end = max(float(row.get("end", row.get("endSec", 0.0))) for row in transcript)
        duration = max(
            float(metadata.get("duration") or episode.get("duration_seconds") or 0.0),
            last_end,
        )
        channel = str(
            metadata.get("channel")
            or metadata.get("uploader")
            or episode.get("source_channel")
            or episode.get("channel")
            or "unknown"
        )
        episode["channel"] = channel
        episode["source_channel"] = channel
        episode["title"] = metadata.get("title") or episode.get("title")
        episode["duration_seconds"] = duration
        _atomic_json(episode_path, episode)
        provenance = accepted[video_id]
        row = {
            "slug": video_id,
            "youtube_id": video_id,
            "partition": "train",
            "source": "youtube",
            "channel": channel,
            "source_channel": channel,
            "title": metadata.get("title") or episode.get("title"),
            "durationSec": duration,
            "duration_seconds": duration,
            "lineCount": len(transcript),
            "episodePath": f"data/normalized/v4/episodes/{video_id}.json",
            "label_origin": "sponsorblock",
            "label_source": "sponsorblock",
            "sponsor_ranges": blocks,
            "sponsor_segment_count": len(blocks),
            "sponsor_duration_seconds": sum(float(item["end"]) - float(item["start"]) for item in blocks),
            "transcript_source": "youtube_auto" if episode.get("transcript_source") == "youtube_auto" else "youtube_manual",
            "transcript_raw_sha256": provenance.get("transcript_raw_sha256"),
            "sponsorblock_raw_sha256": provenance.get("sponsorblock_raw_sha256"),
            "metadata_raw_sha256": provenance.get("metadata_raw_sha256"),
            "retrieved_at": provenance.get("retrieved_at"),
            "audioVerified": False,
        }
        episode_rows.append(row)
        label_rows.append({
            "slug": video_id, "blocks": blocks, "labelOrigin": "sponsorblock"
        })
        split_rows.append({
            "slug": video_id,
            "source": "youtube",
            "corpusSource": "youtube",
            "show": channel,
            "durationSec": duration,
            "lineCount": len(transcript),
            "episodePath": row["episodePath"],
            "labelOrigin": "sponsorblock",
            "audioVerified": False,
        })

    corpus_hash = hashlib.sha256(canonical_json_bytes(episode_rows)).hexdigest()
    episodes_payload = {
        "schemaVersion": SCHEMA_VERSION,
        "datasetVersion": DATASET_VERSION,
        "sourceListSha256": candidates["sourceListSha256"],
        "corpusSha256": corpus_hash,
        "rows": episode_rows,
    }
    labels_payload = {
        "schemaVersion": SCHEMA_VERSION,
        "datasetVersion": DATASET_VERSION,
        "episodes": label_rows,
    }
    split_payload: dict[str, Any] = {
        "schemaVersion": SCHEMA_VERSION,
        "status": "training-only",
        "name": "v4-clean-room-all-curated-training",
        "datasetVersion": DATASET_VERSION,
        "sourceListSha256": candidates["sourceListSha256"],
        "corpusSha256": corpus_hash,
        "episodesManifest": "v4-episodes.json",
        "labelsManifest": "v4-labels.json",
        "train": split_rows,
        "dev": [],
        "calibration": [],
        "test": [],
        "qualityEvaluationAvailable": False,
        "qualityEvaluationReason": "all curated videos were assigned to final training by user request",
    }
    split_payload["contentSha256"] = hashlib.sha256(
        canonical_json_bytes(split_payload)
    ).hexdigest()
    _atomic_json(root / "data/manifests/v4-episodes.json", episodes_payload)
    _atomic_json(root / "data/manifests/v4-labels.json", labels_payload)
    _atomic_json(root / "data/manifests/splits-v4.json", split_payload)
    report = {
        "schemaVersion": SCHEMA_VERSION,
        "datasetVersion": DATASET_VERSION,
        "requestedLines": candidates["requestedLines"],
        "uniqueVideos": len(expected_ids),
        "duplicateIds": candidates["duplicates"],
        "acceptedVideos": len(episode_rows),
        "channels": len({row["channel"] for row in episode_rows}),
        "transcriptLines": sum(int(row["lineCount"]) for row in episode_rows),
        "sponsorBlocks": sum(int(row["sponsor_segment_count"]) for row in episode_rows),
        "sponsorSeconds": sum(float(row["sponsor_duration_seconds"]) for row in episode_rows),
        "corpusSha256": corpus_hash,
        "previousCorpusRowsUsed": 0,
    }
    _atomic_json(root / "reports/019-corpus-v4.json", report)
    return report


def validate(project_root: str | Path) -> dict[str, Any]:
    root = Path(project_root).resolve()
    candidates = json.loads((root / "data/manifests/v4-candidates.json").read_text())
    episodes = json.loads((root / "data/manifests/v4-episodes.json").read_text())
    expected = {str(row["youtube_id"]) for row in candidates["videos"]}
    actual = {str(row["youtube_id"]) for row in episodes["rows"]}
    errors: list[str] = []
    if expected != actual:
        errors.append(f"curated/episode mismatch: missing={sorted(expected-actual)} extra={sorted(actual-expected)}")
    if any(str(row.get("partition")) != "train" for row in episodes["rows"]):
        errors.append("every V4 episode must be assigned to train")
    if any(str(row.get("source")) != "youtube" for row in episodes["rows"]):
        errors.append("every V4 episode must use source=youtube")
    if any(not row.get("sponsor_ranges") for row in episodes["rows"]):
        errors.append("every V4 episode must have SponsorBlock sponsor ranges")
    result = {
        "schemaVersion": SCHEMA_VERSION,
        "valid": not errors,
        "errors": errors,
        "videos": len(actual),
        "previousCorpusRowsUsed": 0,
    }
    if errors:
        raise V4CorpusError("; ".join(errors))
    return result


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("prepare", "finalize", "validate"))
    parser.add_argument("--project-root", default=".")
    parser.add_argument(
        "--source-list",
        default="data/source-lists/v4-curated-youtube.txt",
        help="curated URL list relative to --project-root (default: %(default)s)",
    )
    args = parser.parse_args(argv)
    if args.command == "prepare":
        result = prepare(args.project_root, args.source_list)
    elif args.command == "finalize":
        result = finalize(args.project_root)
    else:
        result = validate(args.project_root)
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
