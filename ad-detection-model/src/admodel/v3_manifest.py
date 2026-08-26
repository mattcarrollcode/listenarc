"""Build the single frozen manifest contract shared by every V3 stage.

This is the irreversible boundary in the V3 workflow.  It combines the
reviewed podcast corpus with accepted SponsorBlock rows, writes train/dev
inputs separately from held-out labels, and freezes a schemaVersion=3 split
manifest that the trainer and evaluator both verify.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
from typing import Any, Mapping, Sequence

from .schema import read_transcript
from .v3_evaluate import manifest_content_sha256


class V3ManifestError(RuntimeError):
    pass


def _read(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise V3ManifestError(f"invalid JSON {path}: {exc}") from exc


def _write_once(path: Path, payload: Any) -> None:
    encoded = json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    if path.exists():
        if path.read_text(encoding="utf-8") == encoded:
            return
        raise V3ManifestError(f"refusing to change frozen artifact {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(encoded, encoding="utf-8")


def canonical_sha256(payload: Any) -> str:
    encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()


def _blocks(row: Mapping[str, Any]) -> list[dict[str, Any]]:
    values = row.get("blocks", row.get("ads", row.get("sponsor_ranges", [])))
    return [dict(value) for value in values or [] if isinstance(value, Mapping)]


def _podcast_labels(path: Path) -> dict[str, dict[str, Any]]:
    payload = _read(path)
    if not isinstance(payload, list):
        raise V3ManifestError("podcast labels must be a list")
    return {str(row["slug"]): dict(row) for row in payload if isinstance(row, Mapping)}


def _gold_labels(path: Path) -> dict[str, dict[str, Any]]:
    payload = _read(path)
    rows = payload.get("episodes", []) if isinstance(payload, Mapping) else []
    return {str(row["slug"]): dict(row) for row in rows if isinstance(row, Mapping)}


def _youtube_episode(root: Path, accepted: Mapping[str, Any]) -> dict[str, Any]:
    video_id = str(accepted["youtube_id"])
    path = root / "data" / "normalized" / "v3" / "episodes" / f"{video_id}.json"
    payload = _read(path)
    if not isinstance(payload, Mapping):
        raise V3ManifestError(f"normalized episode is not an object: {path}")
    transcript = payload.get("transcript", [])
    ranges = _blocks(payload)
    partition = str(accepted["partition"])
    source = "hard_negative" if partition == "hard_negative" else "youtube"
    duration = float(accepted.get("duration_seconds") or payload.get("duration_seconds") or 0.0)
    if transcript:
        # YouTube metadata is commonly rounded to a whole second while the
        # last caption extends fractionally beyond it.  The engine and metric
        # validators share this duration, so it must cover every source line.
        duration = max(
            duration,
            max(float(row.get("end", 0.0)) for row in transcript if isinstance(row, Mapping)),
        )
    return {
        **dict(accepted),
        "slug": video_id,
        "youtube_id": video_id,
        "partition": partition,
        "source": source,
        "label_source": "sponsorblock",
        "audioVerified": False,
        "durationSec": duration,
        "lineCount": len(transcript),
        "episodePath": str(path.relative_to(root)),
        "sponsor_ranges": ranges,
    }


def build_manifests(
    root: Path,
    *,
    accepted_path: str = "data/manifests/v3-accepted.json",
    output_dir: str = "data/manifests",
    min_accepted: int = 100,
    min_test_blocks: int = 75,
) -> dict[str, Path]:
    root = root.resolve()
    accepted_payload = _read(root / accepted_path)
    accepted_rows = accepted_payload.get("rows", []) if isinstance(accepted_payload, Mapping) else []
    if len(accepted_rows) < min_accepted:
        raise V3ManifestError(f"accepted corpus below floor: {len(accepted_rows)} < {min_accepted}")
    youtube = [_youtube_episode(root, row) for row in accepted_rows if isinstance(row, Mapping)]

    episodes_v2 = _read(root / "data/manifests/episodes.json")
    splits_v2 = _read(root / "data/manifests/splits-v2.json")
    labels_v2 = _podcast_labels(root / "data/manifests/labels-v2.json")
    gold_v2 = _gold_labels(root / "data/ground_truth/ads.json")
    train_shows = set(splits_v2.get("train", []))
    dev_shows = set(splits_v2.get("dev", []))

    model_episodes: list[dict[str, Any]] = []
    model_labels: list[dict[str, Any]] = []
    split_rows: dict[str, list[dict[str, Any]]] = {
        "train": [], "dev": [], "calibration": [], "test": [], "hard_negative": []
    }
    for row in episodes_v2:
        if not isinstance(row, Mapping):
            continue
        slug = str(row.get("slug", ""))
        show = str(row.get("show", ""))
        if row.get("tier") == "silver" and (show in train_shows or show in dev_shows):
            partition = "train" if show in train_shows else "dev"
            transcript_path = Path(str(row["transcript"]))
            if not transcript_path.is_absolute():
                transcript_path = root / transcript_path
            transcript = read_transcript(transcript_path, slug)
            episode = {
                **dict(row), "partition": partition, "source": "podcast",
                "transcript": str(transcript_path), "lineCount": len(transcript.lines),
            }
            model_episodes.append(episode)
            label = labels_v2.get(slug)
            if label is None:
                raise V3ManifestError(f"missing reviewed podcast labels for {slug}")
            model_labels.append({"slug": slug, "blocks": _blocks(label), "labelOrigin": "codex-reviewed"})
            split_rows[partition].append({
                "slug": slug, "durationSec": transcript.duration, "lineCount": len(transcript.lines),
                "show": show, "source": "podcast", "audioVerified": False,
                "labelOrigin": "codex-reviewed",
            })
        elif row.get("tier") == "gold":
            transcript_path = Path(str(row["transcript"]))
            if not transcript_path.is_absolute():
                transcript_path = root / transcript_path
            transcript = read_transcript(transcript_path, slug)
            split_rows["test"].append({
                "slug": slug, "durationSec": transcript.duration, "lineCount": len(transcript.lines),
                "show": show, "source": "podcast", "audioVerified": True,
                "labelOrigin": "audio-verified",
            })

    youtube_gold: list[dict[str, Any]] = []
    for episode in youtube:
        partition = str(episode["partition"])
        split_rows[partition].append({
            "slug": episode["slug"], "durationSec": episode["durationSec"],
            "lineCount": episode["lineCount"], "show": episode.get("channel", ""),
            "source": "podcast" if partition == "test" else episode["source"],
            "corpusSource": "youtube", "audioVerified": False,
            "labelOrigin": "sponsorblock", "episodePath": episode["episodePath"],
        })
        if partition in {"train", "calibration", "hard_negative"}:
            # Calibration rows need transcripts and labels for the post-training
            # calibrator, but the trainer selects only train/dev/hard-negative
            # partitions.  Keeping them in the data manifests makes that
            # separation explicit and auditable instead of hiding a second
            # calibration-only input format.
            model_episodes.append(episode)
            model_labels.append({
                "slug": episode["slug"], "blocks": episode["sponsor_ranges"],
                "labelOrigin": "sponsorblock",
            })
        if partition == "test":
            youtube_gold.append({"slug": episode["slug"], "ads": episode["sponsor_ranges"]})

    test_block_count = sum(len(_blocks(row)) for row in gold_v2.values()) + sum(
        len(row["ads"]) for row in youtube_gold
    )
    if test_block_count < min_test_blocks:
        raise V3ManifestError(
            f"held-out test below registered block target: {test_block_count} < {min_test_blocks}"
        )
    output = root / output_dir
    episodes_path = output / "v3-episodes.json"
    labels_path = output / "v3-labels.json"
    gold_path = output / "v3-gold.json"
    split_path = output / "splits-v3.json"
    episodes_payload = {
        "schemaVersion": 3, "rows": sorted(model_episodes, key=lambda row: str(row["slug"])),
        "acceptedCorpusSha256": str(accepted_payload.get("manifest_sha256", "")),
    }
    labels_payload = {
        "schemaVersion": 3, "episodes": sorted(model_labels, key=lambda row: str(row["slug"])),
    }
    gold_payload = {
        "schemaVersion": 3,
        "episodes": sorted(
            [{"slug": slug, "ads": _blocks(row)} for slug, row in gold_v2.items()] + youtube_gold,
            key=lambda row: str(row["slug"]),
        ),
    }
    _write_once(episodes_path, episodes_payload)
    _write_once(labels_path, labels_payload)
    _write_once(gold_path, gold_payload)
    split_payload: dict[str, Any] = {
        "schemaVersion": 3,
        "status": "frozen",
        "name": "ad-detection-v3",
        "power": {
            "targetTestBlocks": min_test_blocks,
            "actualTestBlocks": test_block_count,
            "reasoning": (
                "Expanded from 13 to at least 75 independently labelled podcast blocks; "
                "paired episode bootstrap will report uncertainty for the B0-v3 time-recall delta."
            ),
        },
        "episodesManifest": str(episodes_path.relative_to(output)),
        "labelsManifest": str(labels_path.relative_to(output)),
        "goldManifest": str(gold_path.relative_to(output)),
        "goldSha256": canonical_sha256(gold_payload),
        "acceptedCorpusSha256": str(accepted_payload.get("manifest_sha256", "")),
        **{key: sorted(values, key=lambda row: str(row["slug"])) for key, values in split_rows.items()},
    }
    split_payload["contentSha256"] = manifest_content_sha256(split_payload)
    _write_once(split_path, split_payload)
    return {"episodes": episodes_path, "labels": labels_path, "gold": gold_path, "splits": split_path}


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--accepted", default="data/manifests/v3-accepted.json")
    parser.add_argument("--min-accepted", type=int, default=100)
    parser.add_argument("--min-test-blocks", type=int, default=75)
    args = parser.parse_args(argv)
    result = build_manifests(
        Path(args.project_root), accepted_path=args.accepted,
        min_accepted=args.min_accepted, min_test_blocks=args.min_test_blocks,
    )
    print(json.dumps({key: str(value) for key, value in result.items()}, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
