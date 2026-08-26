"""Lexical-blind, resumable manual labeling CLI for the v2 corpus.

This command intentionally imports only the transcript/schema and v2 contract
helpers.  The annotation screen cannot accidentally print detector output or
legacy labels because neither is a dependency of this module.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any, Mapping

from .schema import SchemaError
from .v2 import (
    CHUNK_LINES,
    append_label_atomically,
    episode_by_slug,
    episode_rows,
    label_stats,
    labels_by_slug,
    project_root,
    protocol_sha,
    transcript_for_row,
    validate_label_entry,
)


def format_timestamp(seconds: float) -> str:
    total = max(0, int(seconds))
    return f"{total // 60:02d}:{total % 60:02d}"


def render_lines(lines: list[Any]) -> str:
    return "\n".join(f"[{line.index}] {format_timestamp(line.start)} {line.text}" for line in lines)


def _catalog(root: Path, source: str) -> list[dict[str, Any]]:
    if source == "all":
        return episode_rows(root, source="all", include_gold=True)
    return episode_rows(root, source=source)


def command_next(root: Path, *, source: str = "top100", chunk: int = 0) -> int:
    rows = _catalog(root, source)
    labeled = labels_by_slug(root)
    remaining = [row for row in rows if str(row.get("slug")) not in labeled]
    if not remaining:
        print("all episodes in the selected catalog are labeled")
        return 0
    row = remaining[0]
    transcript = transcript_for_row(root, row)
    if chunk < 0:
        raise SchemaError("chunk must be non-negative")
    start = chunk * CHUNK_LINES
    if start >= len(transcript.lines):
        raise SchemaError(
            f"chunk {chunk} is outside {row['slug']} ({len(transcript.lines)} lines; "
            f"last chunk {(len(transcript.lines) - 1) // CHUNK_LINES})"
        )
    selected = list(transcript.lines[start : start + CHUNK_LINES])
    total_chunks = (len(transcript.lines) + CHUNK_LINES - 1) // CHUNK_LINES
    print(f"slug: {row['slug']}")
    print(f"source: {row.get('source', '')}")
    print(f"lines: {len(transcript.lines)}")
    print(f"duration: {format_timestamp(transcript.duration)}")
    print(f"chunk: {chunk}/{max(0, total_chunks - 1)}")
    print(render_lines(selected))
    return 0


def _read_annotation(path: str) -> Mapping[str, Any]:
    if path == "-":
        text = sys.stdin.read()
    else:
        source = Path(path)
        if not source.is_absolute():
            source = Path.cwd() / source
        text = source.read_text(encoding="utf-8")
    payload = json.loads(text)
    if isinstance(payload, list):
        if len(payload) != 1 or not isinstance(payload[0], Mapping):
            raise SchemaError("annotation JSON must be one object or a one-item list")
        payload = payload[0]
    if not isinstance(payload, Mapping):
        raise SchemaError("annotation JSON must be an object")
    return payload


def command_save(root: Path, slug: str, annotation_path: str) -> int:
    row = episode_by_slug(root, slug)
    transcript = transcript_for_row(root, row)
    payload = dict(_read_annotation(annotation_path))
    normalized = validate_label_entry(
        payload,
        transcript,
        expected_slug=slug,
        expected_protocol=protocol_sha(root) or None,
    )
    output = append_label_atomically(root, normalized)
    print(f"saved {slug} ({len(normalized['blocks'])} blocks) -> {output}")
    return 0


def command_status(root: Path, *, source: str = "top100", as_json: bool = False) -> int:
    rows = _catalog(root, source)
    labeled = labels_by_slug(root)
    selected = [labeled[str(row["slug"])] for row in rows if str(row["slug"]) in labeled]
    stats = label_stats(selected)
    payload = {
        "labeledEpisodes": len(selected),
        "totalEpisodes": len(rows),
        "remainingEpisodes": len(rows) - len(selected),
        "blockCount": stats["blocks"],
        "adFreeEpisodes": stats["adFreeEpisodes"],
        "adFreeRate": stats["adFreeRate"],
        "passBFindings": stats["passBFindings"],
        "foundInPass": stats["foundInPass"],
        "announced": stats["announced"],
    }
    if as_json:
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 0
    rate = payload["adFreeRate"] * 100.0
    print(f"episodes labeled: {payload['labeledEpisodes']}/{payload['totalEpisodes']}")
    print(f"remaining: {payload['remainingEpisodes']}")
    print(f"blocks: {payload['blockCount']}")
    print(f"ad-free: {payload['adFreeEpisodes']}/{payload['labeledEpisodes']} ({rate:.1f}%)")
    print(f"Pass B findings: {payload['passBFindings']}")
    print(
        "found in pass: "
        f"A={payload['foundInPass'].get('A', 0)} "
        f"B={payload['foundInPass'].get('B', 0)}"
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--source", choices=("top100", "gold", "all"), default="top100")
    sub = parser.add_subparsers(dest="command", required=True)
    next_parser = sub.add_parser("next", help="show the next unlabeled transcript chunk")
    next_parser.add_argument("--chunk", type=int, default=0)
    next_parser.add_argument("--project-root", default=argparse.SUPPRESS)
    next_parser.add_argument("--source", choices=("top100", "gold", "all"), default=argparse.SUPPRESS)
    save_parser = sub.add_parser("save", help="validate and atomically append one annotation")
    save_parser.add_argument("slug")
    save_parser.add_argument("annotation")
    save_parser.add_argument("--project-root", default=argparse.SUPPRESS)
    save_parser.add_argument("--source", choices=("top100", "gold", "all"), default=argparse.SUPPRESS)
    status_parser = sub.add_parser("status", help="show corpus labeling progress")
    status_parser.add_argument("--json", action="store_true", dest="as_json")
    status_parser.add_argument("--project-root", default=argparse.SUPPRESS)
    status_parser.add_argument("--source", choices=("top100", "gold", "all"), default=argparse.SUPPRESS)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    root = project_root(args.project_root)
    if args.command == "next":
        return command_next(root, source=args.source, chunk=args.chunk)
    if args.command == "save":
        return command_save(root, args.slug, args.annotation)
    if args.command == "status":
        return command_status(root, source=args.source, as_json=args.as_json)
    raise AssertionError(args.command)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (SchemaError, FileNotFoundError, json.JSONDecodeError) as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(2)
