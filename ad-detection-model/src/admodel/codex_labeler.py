"""Parallel lexical-blind labeling by delegating each episode to a codex agent.

Each episode is exported to an isolated working directory containing nothing but
the rendered transcript and the protocol.  The labeling agent is then run there
with a read-only sandbox, so Rule 1 (lexical-blind) is enforced structurally
rather than by instruction: detector output, v1 labels, and the gold answer key
are simply not reachable from the agent's working root.

The agent returns line indices only.  Seconds are derived here from the cited
lines, which is the same rule ``ads.json`` used to build the audio-verified
truth, and removes an entire class of timestamp error before validation.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Mapping

from .schema import SchemaError, Transcript
from .v2 import (
    V2_CATEGORIES,
    episode_by_slug,
    episode_rows,
    labels_by_slug,
    project_root,
    protocol_sha,
    transcript_for_row,
    validate_label_entry,
)

DEFAULT_MODEL = "gpt-5.6-luna"
DEFAULT_EFFORT = "high"
DEFAULT_PARALLEL = 6
DEFAULT_TIMEOUT = 3600
LABELER_ID = "codex-luna-read"

RESULT_SCHEMA: dict[str, Any] = {
    "type": "object",
    "additionalProperties": False,
    "required": ["adFree", "adFreeReason", "passBNotes", "blocks"],
    "properties": {
        "adFree": {"type": "boolean"},
        "adFreeReason": {"type": "string"},
        "passBNotes": {"type": "string"},
        "blocks": {
            "type": "array",
            "items": {
                "type": "object",
                "additionalProperties": False,
                "required": [
                    "startLine", "endLine", "category", "advertisers",
                    "announced", "foundInPass", "confidence", "rationale",
                ],
                "properties": {
                    "startLine": {"type": "integer", "minimum": 0},
                    "endLine": {"type": "integer", "minimum": 0},
                    "category": {"type": "string", "enum": sorted(V2_CATEGORIES)},
                    "advertisers": {"type": "array", "items": {"type": "string"}},
                    "announced": {"type": "boolean"},
                    "foundInPass": {"type": "string", "enum": ["A", "B"]},
                    "confidence": {"type": "number", "minimum": 0.0, "maximum": 1.0},
                    "rationale": {"type": "string", "minLength": 1},
                },
            },
        },
    },
}


def format_timestamp(seconds: float) -> str:
    total = max(0, int(seconds))
    return f"{total // 60:02d}:{total % 60:02d}"


def render_transcript(transcript: Transcript) -> str:
    return "\n".join(
        f"[{line.index}] {format_timestamp(line.start)} {line.text}"
        for line in transcript.lines
    )


def prepare_workdir(root: Path, slug: str, transcript: Transcript, workdir: Path) -> Path:
    """Export one episode into an isolated directory holding only the transcript."""
    if workdir.exists():
        shutil.rmtree(workdir)
    workdir.mkdir(parents=True)
    (workdir / "transcript.txt").write_text(render_transcript(transcript), encoding="utf-8")
    prompt = (root / "configs" / "codex-label-prompt.md").read_text(encoding="utf-8")
    (workdir / "PROTOCOL.md").write_text(prompt, encoding="utf-8")
    (workdir / "schema.json").write_text(json.dumps(RESULT_SCHEMA, indent=2), encoding="utf-8")
    prepare_codex_home(workdir)
    return workdir


def prepare_codex_home(workdir: Path) -> Path:
    """Give this worker its own CODEX_HOME.

    Concurrent ``codex exec`` processes sharing one CODEX_HOME block on the
    SQLite databases it keeps there (state, logs, queue): every worker parks in
    a condvar and the run makes no progress at all.  Each worker therefore gets
    a private home seeded with just the credentials.  ``--ignore-user-config``
    keeps the real config.toml out of it while auth is still read from here.
    """
    home = workdir / ".codex"
    home.mkdir(exist_ok=True)
    source = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex")) / "auth.json"
    if source.exists():
        shutil.copy2(source, home / "auth.json")
    return home


def build_command(workdir: Path, *, model: str, effort: str) -> list[str]:
    return [
        "codex", "exec",
        "--model", model,
        "-c", f"model_reasoning_effort={effort}",
        "-c", "approval_policy=never",
        "-c", "notify=[]",
        "--sandbox", "read-only",
        "--skip-git-repo-check",
        "--ephemeral",
        "--ignore-user-config",
        "--cd", str(workdir),
        "--output-schema", str(workdir / "schema.json"),
        "--output-last-message", str(workdir / "result.json"),
        (
            "Read PROTOCOL.md, then label transcript.txt exactly as it specifies. "
            "Read the whole transcript in order for Pass A, then read it again in "
            "full for Pass B hunting only for unannounced selling. Your final "
            "message must be the JSON result object and nothing else."
        ),
    ]


MERGE_GAP_LINES = 2


def merge_adjacent_blocks(blocks: list[dict[str, Any]], gap: int = MERGE_GAP_LINES) -> list[dict[str, Any]]:
    """Collapse back-to-back spots into one block per ad break.

    ``ads.json`` treats a commercial pod — three spots run together with no
    content between them — as a single block, and the protocol's boundary rule
    ("endLine is the last line before content resumes") means the same thing.
    Labeling each advertiser separately scores as a pile of false positives
    against that convention even when every spot is correctly identified, so
    adjacent blocks are joined here.

    ``announced`` becomes the OR over the pod: if any spot in it carries a URL
    or formulaic opener, a pattern matcher can already find the whole pod, and
    calling it unannounced would overstate the corpus's novelty.
    """
    merged: list[dict[str, Any]] = []
    for block in blocks:
        if merged and block["startLine"] - merged[-1]["endLine"] <= gap:
            previous = merged[-1]
            advertisers = list(dict.fromkeys(previous["advertisers"] + block["advertisers"]))
            longer = block if (
                block["endSec"] - block["startSec"] > previous["endSec"] - previous["startSec"]
            ) else previous
            merged[-1] = {
                **previous,
                "endLine": block["endLine"],
                "endSec": block["endSec"],
                "advertisers": advertisers,
                "announced": previous["announced"] or block["announced"],
                # Pass B credit only where no part of the pod was seen in Pass A.
                "foundInPass": "A" if "A" in (previous["foundInPass"], block["foundInPass"]) else "B",
                "category": longer["category"],
                "confidence": min(previous["confidence"], block["confidence"]),
                "rationale": previous["rationale"],
                "mergedFrom": previous.get("mergedFrom", 1) + block.get("mergedFrom", 1),
            }
        else:
            merged.append(dict(block))
    return merged


def parse_result(payload: Mapping[str, Any], transcript: Transcript, slug: str) -> dict[str, Any]:
    """Turn the agent's line-indexed answer into a validated label entry."""
    blocks: list[dict[str, Any]] = []
    for raw in payload.get("blocks", []):
        start_line = int(raw["startLine"])
        end_line = int(raw["endLine"])
        if not (0 <= start_line <= end_line < len(transcript.lines)):
            raise SchemaError(
                f"{slug}: block line range [{start_line}, {end_line}] outside "
                f"{len(transcript.lines)} lines"
            )
        blocks.append({
            "startLine": start_line,
            "endLine": end_line,
            "startSec": transcript.lines[start_line].start,
            "endSec": transcript.lines[end_line].end,
            "category": str(raw["category"]),
            "advertisers": [str(v) for v in raw.get("advertisers", [])],
            "announced": bool(raw["announced"]),
            "foundInPass": str(raw["foundInPass"]),
            "confidence": float(raw["confidence"]),
            "rationale": str(raw["rationale"]).strip(),
        })
    blocks.sort(key=lambda b: (b["startLine"], b["endLine"]))
    blocks = merge_adjacent_blocks(blocks)
    entry = {
        "slug": slug,
        "labeler": LABELER_ID,
        "protocolSha": "",
        "labeledAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "adFree": bool(payload.get("adFree")),
        "linesRead": len(transcript.lines),
        "passBFindings": sum(1 for b in blocks if b["foundInPass"] == "B"),
        "passBNotes": str(payload.get("passBNotes", "")).strip(),
        "blocks": blocks,
    }
    reason = str(payload.get("adFreeReason", "")).strip()
    if entry["adFree"] and reason:
        entry["adFreeReason"] = reason
    return entry


def label_episode(
    root: Path,
    slug: str,
    *,
    workroot: Path,
    model: str = DEFAULT_MODEL,
    effort: str = DEFAULT_EFFORT,
    timeout: int = DEFAULT_TIMEOUT,
) -> dict[str, Any]:
    row = episode_by_slug(root, slug)
    transcript = transcript_for_row(root, row)
    workdir = prepare_workdir(root, slug, transcript, workroot / slug)
    started = time.monotonic()
    process = subprocess.run(
        build_command(workdir, model=model, effort=effort),
        capture_output=True, text=True, timeout=timeout,
        # codex exec appends piped stdin to the prompt, so an inherited open
        # pipe (any detached/background parent) makes every worker block on EOF
        # before it opens a connection. DEVNULL gives it immediate EOF.
        stdin=subprocess.DEVNULL,
        env={**os.environ, "RUST_LOG": "error", "CODEX_HOME": str(workdir / ".codex")},
    )
    elapsed = time.monotonic() - started
    result_path = workdir / "result.json"
    if not result_path.exists():
        raise RuntimeError(
            f"{slug}: codex produced no result "
            f"(exit {process.returncode}): {process.stderr[-600:]}"
        )
    text = result_path.read_text(encoding="utf-8").strip()
    if text.startswith("```"):
        text = text.split("```", 2)[1].lstrip("json").strip()
    entry = parse_result(json.loads(text), transcript, slug)
    entry["protocolSha"] = protocol_sha(root)
    entry["labelSeconds"] = round(elapsed, 1)
    validate_label_entry(
        entry, transcript, expected_slug=slug, expected_protocol=protocol_sha(root) or None
    )
    return entry


def pending_slugs(root: Path, *, labels: str | None = None, limit: int | None = None) -> list[str]:
    done = set(labels_by_slug(root, labels))
    remaining = [
        str(row["slug"]) for row in episode_rows(root, source="top100")
        if str(row["slug"]) not in done
    ]
    return remaining[:limit] if limit is not None else remaining


def run(
    root: Path,
    slugs: list[str],
    *,
    workroot: Path,
    output_dir: Path,
    model: str = DEFAULT_MODEL,
    effort: str = DEFAULT_EFFORT,
    parallel: int = DEFAULT_PARALLEL,
    timeout: int = DEFAULT_TIMEOUT,
) -> dict[str, Any]:
    """Label many episodes concurrently, writing each result as its own file.

    Results are written per episode rather than appended to the shared manifest
    so that a killed run loses at most the episodes still in flight.
    """
    output_dir.mkdir(parents=True, exist_ok=True)
    succeeded: list[str] = []
    failed: dict[str, str] = {}
    with ThreadPoolExecutor(max_workers=parallel) as pool:
        futures = {
            pool.submit(
                label_episode, root, slug, workroot=workroot,
                model=model, effort=effort, timeout=timeout,
            ): slug
            for slug in slugs
        }
        for future in as_completed(futures):
            slug = futures[future]
            try:
                entry = future.result()
            except Exception as error:  # noqa: BLE001 - recorded, run continues
                failed[slug] = f"{type(error).__name__}: {error}"
                print(f"FAIL {slug}: {failed[slug]}", file=sys.stderr, flush=True)
                continue
            (output_dir / f"{slug}.json").write_text(
                json.dumps(entry, indent=2, sort_keys=True), encoding="utf-8"
            )
            succeeded.append(slug)
            print(
                f"ok   {slug}  blocks={len(entry['blocks'])} "
                f"passB={entry['passBFindings']} "
                f"unannounced={sum(1 for b in entry['blocks'] if not b['announced'])} "
                f"{entry['labelSeconds']}s",
                flush=True,
            )
    return {"succeeded": sorted(succeeded), "failed": failed}


def assemble(root: Path, results_dir: Path, *, output: str | None = None) -> dict[str, Any]:
    """Merge per-episode result files into the shared labels manifest.

    Every entry is re-validated against its transcript here, so a partially
    written or hand-edited result file cannot enter the corpus.
    """
    entries: list[dict[str, Any]] = []
    rejected: dict[str, str] = {}
    order = {
        str(row["slug"]): index
        for index, row in enumerate(
            episode_rows(root, source="all", include_gold=True)
            or episode_rows(root, source="top100")
        )
    }
    for path in sorted(results_dir.glob("*.json")):
        slug = path.stem
        try:
            entry = json.loads(path.read_text(encoding="utf-8"))
            transcript = transcript_for_row(root, episode_by_slug(root, slug))
            validate_label_entry(
                entry, transcript, expected_slug=slug,
                expected_protocol=protocol_sha(root) or None,
            )
            entries.append(entry)
        except Exception as error:  # noqa: BLE001 - reported, not fatal
            rejected[slug] = f"{type(error).__name__}: {error}"
    entries.sort(key=lambda row: order.get(str(row["slug"]), 10**9))
    destination = Path(output) if output else (root / "data" / "manifests" / "labels-v2.json")
    if not destination.is_absolute():
        destination = root / destination
    destination.write_text(json.dumps(entries, indent=2, sort_keys=True), encoding="utf-8")
    blocks = [b for e in entries for b in e["blocks"]]
    return {
        "episodes": len(entries),
        "blocks": len(blocks),
        "unannounced": sum(1 for b in blocks if not b["announced"]),
        "passB": sum(1 for b in blocks if b["foundInPass"] == "B"),
        "adFree": sum(1 for e in entries if e["adFree"]),
        "rejected": rejected,
        "output": str(destination),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--assemble", action="store_true", help="merge results into labels-v2.json and exit")
    parser.add_argument("--output")
    parser.add_argument("--workroot", help="scratch dir for isolated exports")
    parser.add_argument("--output-dir", required=True, help="where per-episode results land")
    parser.add_argument("--retry", action="store_true", help="only label slugs with no result file yet")
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--effort", default=DEFAULT_EFFORT)
    parser.add_argument("--parallel", type=int, default=DEFAULT_PARALLEL)
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT)
    parser.add_argument("--limit", type=int)
    parser.add_argument("--slugs", nargs="*", help="explicit slugs; default is all unlabeled")
    args = parser.parse_args(argv)
    root = project_root(args.project_root)
    output_dir = Path(args.output_dir)
    if args.assemble:
        summary = assemble(root, output_dir, output=args.output)
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0 if not summary["rejected"] else 1
    if not args.workroot:
        parser.error("--workroot is required unless --assemble is given")
    slugs = args.slugs or pending_slugs(root, limit=args.limit)
    if args.retry:
        slugs = [slug for slug in slugs if not (output_dir / f"{slug}.json").exists()]
    if not slugs:
        print("nothing to label")
        return 0
    print(f"labeling {len(slugs)} episodes with {args.model} effort={args.effort} "
          f"parallel={args.parallel}", flush=True)
    result = run(
        root, slugs,
        workroot=Path(args.workroot), output_dir=Path(args.output_dir),
        model=args.model, effort=args.effort,
        parallel=args.parallel, timeout=args.timeout,
    )
    print(json.dumps({"ok": len(result["succeeded"]), "failed": result["failed"]}, indent=2))
    return 0 if not result["failed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
