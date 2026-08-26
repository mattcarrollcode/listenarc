"""Read-only adapter around the benchmark lexical detector."""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any, Iterable, Mapping

from .schema import AdBlock, TranscriptLine, read_lexical_output


def _benchmark_scripts(project_root: str | Path) -> Path:
    return Path(project_root) / ".." / "benchmarks" / "scripts"


def detector(project_root: str | Path):
    """Import the frozen detector without copying or editing it."""
    script_dir = _benchmark_scripts(project_root).resolve()
    if str(script_dir) not in sys.path:
        sys.path.insert(0, str(script_dir))
    import lexical_detector  # type: ignore

    return lexical_detector


def detect(
    lines: Iterable[TranscriptLine | Mapping[str, Any]],
    *,
    project_root: str | Path,
    metadata: Mapping[str, Any] | None = None,
) -> list[AdBlock]:
    module = detector(project_root)
    raw_lines = [
        line
        if isinstance(line, Mapping)
        else {"index": line.index, "start": line.start, "end": line.end, "text": line.text}
        for line in lines
    ]
    output = module.detect(raw_lines, metadata=metadata)
    return [
        AdBlock(
            start=float(value["startSec"]),
            end=float(value["endSec"]),
            start_line=int(value.get("startLine")) if value.get("startLine") is not None else None,
            end_line=int(value.get("endLine")) if value.get("endLine") is not None else None,
            category=str(value.get("category", "lexical")),
            confidence=(float(value["confidence"]) / 100.0 if value.get("confidence") is not None else 1.0),
            rationale="; ".join(str(item) for item in value.get("evidence", [])),
        )
        for value in output
    ]


def load_stored(path: str | Path) -> dict[str, list[AdBlock]]:
    return read_lexical_output(path)


def stored_for_episode(
    path: str | Path,
    slug: str,
) -> list[AdBlock]:
    return load_stored(path).get(slug, [])


def lexical_predictions_for_manifest(
    project_root: str | Path,
    manifest: Mapping[str, Any],
) -> dict[str, list[AdBlock]]:
    """Load stored outputs when present, otherwise run the frozen detector."""
    root = Path(project_root)
    # ``data/analysis`` is a read-only symlink into the frozen benchmark tree.
    # Generated aggregates belong under the model project's ignored data area.
    generated = root / "data" / "generated" / "top100_lexical.json"
    frozen = root / "data" / "analysis" / "top100_lexical.json"
    aggregate = generated if generated.exists() else frozen
    stored = load_stored(aggregate) if aggregate.exists() else {}
    predictions: dict[str, list[AdBlock]] = {}
    for episode in manifest.get("episodes", []):
        slug = str(episode.get("slug", ""))
        if not slug:
            continue
        if slug in stored:
            predictions[slug] = stored[slug]
            continue
        transcript_path = resolve_project_path(root, episode.get("transcript", ""))
        if transcript_path.exists():
            from .schema import read_transcript

            transcript = read_transcript(transcript_path, slug)
            predictions[slug] = detect(transcript.lines, project_root=root, metadata=episode)
    return predictions


def resolve_project_path(project_root: str | Path, value: str | Path) -> Path:
    path = Path(value)
    return path if path.is_absolute() else Path(project_root) / path


def interval_overlap(a: AdBlock, b: AdBlock) -> float:
    return max(0.0, min(a.end, b.end) - max(a.start, b.start))


def lexical_miss_flags(
    lexical: Mapping[str, Iterable[AdBlock]],
    labels: Mapping[str, Iterable[AdBlock]],
    threshold: float = 0.5,
) -> dict[str, list[AdBlock]]:
    """Return lexical blocks with less than half their duration labeled."""
    flags: dict[str, list[AdBlock]] = {}
    for slug, lexical_blocks in lexical.items():
        label_blocks = list(labels.get(slug, []))
        for block in lexical_blocks:
            covered = sum(interval_overlap(block, label) for label in label_blocks)
            if covered < threshold * block.duration:
                flags.setdefault(slug, []).append(block)
    return flags
