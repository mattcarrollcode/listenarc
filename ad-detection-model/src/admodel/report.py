"""Markdown and JSON report helpers."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Mapping

from .provenance import write_sidecar


def _value(value: Any) -> str:
    if value is None:
        return "—"
    if isinstance(value, float):
        return f"{value:.4f}"
    return str(value)


def render_score_table(results: Mapping[str, Mapping[str, Any]]) -> str:
    lines = [
        "| Run | CPR | Ad removal | Block misses | Blocks | False alarms | Boundary p50 start/end |",
        "|---|---:|---:|---:|---:|---:|---:|",
    ]
    for name, value in results.items():
        boundary = f"{_value(value.get('medianStartErrSec'))} / {_value(value.get('medianEndErrSec'))}"
        blocks = f"{value.get('blocksDetected', '—')}/{value.get('gtBlocks', '—')}"
        lines.append(
            f"| {name} | {_value(value.get('contentPreservationRate'))} | "
            f"{_value(value.get('adRemovalRate'))} | {value.get('blockMisses', '—')} | "
            f"{blocks} | {value.get('falseAlarmBlocks', '—')} | {boundary} |"
        )
    return "\n".join(lines)


def render_report(title: str, results: Mapping[str, Mapping[str, Any]], *, notes: str = "") -> str:
    body = [f"# {title}", "", render_score_table(results)]
    if notes:
        body.extend(["", notes.rstrip()])
    body.append("")
    return "\n".join(body)


def write_report(
    path: str | Path,
    title: str,
    results: Mapping[str, Mapping[str, Any]],
    project_root: str | Path,
    *,
    notes: str = "",
    config: Any = None,
    payload: Mapping[str, Any] | None = None,
) -> Path:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(render_report(title, results, notes=notes), encoding="utf-8")
    if payload is not None:
        json_path = path.with_suffix(".json")
        json_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        write_sidecar(json_path, project_root, config)
    write_sidecar(path, project_root, config)
    return path


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", required=True, help="score JSON")
    parser.add_argument("--output", required=True, help="markdown output")
    parser.add_argument("--project-root", default=".")
    args = parser.parse_args()
    payload = json.loads(Path(args.input).read_text(encoding="utf-8"))
    if isinstance(payload, Mapping) and "results" in payload:
        results = payload["results"]
    elif isinstance(payload, Mapping) and "detector" in payload:
        results = {str(payload["detector"]): payload}
    else:
        results = payload
    write_report(args.output, Path(args.output).stem, results, args.project_root, payload=payload)


if __name__ == "__main__":
    main()
