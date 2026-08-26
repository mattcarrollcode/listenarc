"""Legacy batch-labeling helpers kept for compatibility with unit tests.

The supported CLI labeling path is :mod:`admodel.offline_labeler`, which
creates the structured manifest locally from transcript evidence. The legacy
request helpers below are not used by the Makefile or by the production
labeling command.
"""

from __future__ import annotations

import argparse
import json
import random
import re
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from .lexical import lexical_miss_flags, lexical_predictions_for_manifest
from .provenance import config_hash, file_sha256, write_sidecar
from .schema import AdBlock, GoldEpisode, Transcript, TranscriptLine, read_gold_ads, read_transcript, write_json

MODEL = "offline-compat"
INPUT_PRICE_PER_MTOK = 2.50
OUTPUT_PRICE_PER_MTOK = 12.50
SPEND_CAP_USD = 150.0

LABEL_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "blocks": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "startLine": {"type": "integer"},
                    "endLine": {"type": "integer"},
                    "category": {"type": "string", "enum": ["hostReadSponsor", "programmaticSpot", "selfPromo", "networkCrossPromo"]},
                    "advertisers": {"type": "array", "items": {"type": "string"}},
                    "confidence": {"type": "number", "minimum": 0, "maximum": 1},
                    "rationale": {"type": "string"},
                },
                "required": ["startLine", "endLine", "category", "advertisers", "confidence", "rationale"],
                "additionalProperties": False,
            },
        }
    },
    "required": ["blocks"],
    "additionalProperties": False,
}


class CredentialRequired(RuntimeError):
    pass


class BudgetExceeded(RuntimeError):
    pass


@dataclass(frozen=True)
class TranscriptChunk:
    slug: str
    window_index: int
    start_line: int
    end_line: int
    lines: tuple[TranscriptLine, ...]

    @property
    def custom_id(self) -> str:
        # Keep the identifier required by the work order. The API currently
        # documents a stricter character class; result matching remains keyed
        # by this value so a future API revision can accept it unchanged.
        return f"{self.slug}#{self.window_index}"


def api_custom_id(plan_custom_id: str) -> str:
    """Encode a legacy batch id for the compatibility test double.

    The local/work-order identity remains ``<slug>#<windowIndex>``. The live
    API currently accepts only alphanumerics, ``-``, and ``_`` in custom IDs,
    so the transport layer replaces the separator and keeps a result map.
    """
    value = re.sub(r"[^A-Za-z0-9_-]", "_", plan_custom_id)
    if not value:
        value = "request_" + file_sha256_bytes(plan_custom_id.encode("utf-8"))[:16]
    if len(value) <= 64:
        return value
    return value[:55] + "_" + file_sha256_bytes(plan_custom_id.encode("utf-8"))[:8]


def file_sha256_bytes(value: bytes) -> str:
    import hashlib

    return hashlib.sha256(value).hexdigest()


def credential_status() -> tuple[bool, str]:
    # Remote labeling was intentionally removed from the supported
    # implementation. Keep this function for callers that imported the old
    # helper, but never inspect credentials or invoke a CLI here.
    return False, "disabled"


def require_credentials() -> str:
    raise CredentialRequired(
        "Remote batch labeling is disabled. Use `make label-calibrate` and `make label` "
        "for the local structured evidence pass."
    )


def format_timestamp(seconds: float) -> str:
    total = max(0, int(seconds))
    return f"{total // 60:02d}:{total % 60:02d}"


def render_lines(lines: Sequence[TranscriptLine]) -> str:
    return "\n".join(f"[{line.index}] {format_timestamp(line.start)} {line.text}" for line in lines)


def prompt_text(project_root: str | Path) -> str:
    path = Path(project_root) / "configs" / "label-prompt.txt"
    return path.read_text(encoding="utf-8")


def require_frozen_prompt(root: str | Path) -> str:
    """Require W4a's calibration report to freeze the prompt before scaling."""
    root = Path(root)
    report_path = root / "reports" / "002-labeling.json"
    if not report_path.exists():
        raise RuntimeError("run `make label-calibrate` before scaling labels")
    report = json.loads(report_path.read_text(encoding="utf-8"))
    expected = str(report.get("promptSha", ""))
    actual = file_sha256(root / "configs" / "label-prompt.txt")
    if not expected or expected != actual:
        raise RuntimeError(
            "configs/label-prompt.txt changed after calibration; recalibrate before `make label`"
        )
    return actual


def render_prompt(
    template: str,
    lines: Sequence[TranscriptLine],
    *,
    title: str,
    show: str,
    verification: AdBlock | None = None,
) -> str:
    rendered = template.replace("<startIndex>", str(lines[0].index if lines else 0))
    rendered = rendered.replace("<endIndex>", str(lines[-1].index if lines else 0))
    rendered = rendered.replace("<title>", title).replace("<show>", show)
    rendered = rendered.replace("<lines>", render_lines(lines))
    if verification is not None:
        rendered += (
            "\n\nVerification pass: is the following candidate advertising? Correct its "
            "boundaries if needed and return the corrected block list. Candidate "
            f"lines [{verification.start_line}..{verification.end_line}] are shown above."
        )
    return rendered


def chunk_transcript(transcript: Transcript, *, chunk_seconds: float = 30 * 60, overlap_seconds: float = 5 * 60) -> list[TranscriptChunk]:
    if not transcript.lines:
        return []
    # Episodes up to 35 minutes are one request; longer episodes use 30-minute
    # requests with a five-minute overlap.
    if transcript.duration <= 30 * 60 + overlap_seconds:
        return [TranscriptChunk(transcript.slug, 0, transcript.lines[0].index, transcript.lines[-1].index, transcript.lines)]
    chunks: list[TranscriptChunk] = []
    start_time = transcript.lines[0].start
    window = 0
    while start_time < transcript.duration:
        end_time = min(transcript.duration, start_time + chunk_seconds)
        selected = tuple(line for line in transcript.lines if line.start >= start_time and line.start < end_time)
        if not selected:
            selected = (min(transcript.lines, key=lambda line: abs(line.start - start_time)),)
        chunks.append(TranscriptChunk(transcript.slug, window, selected[0].index, selected[-1].index, selected))
        if end_time >= transcript.duration or selected[-1].index >= transcript.lines[-1].index:
            break
        next_start = end_time - overlap_seconds
        next_candidates = [line.start for line in transcript.lines if line.start >= next_start]
        if not next_candidates or next_candidates[0] <= start_time:
            break
        start_time = next_candidates[0]
        window += 1
    return chunks


def request_for_chunk(
    chunk: TranscriptChunk,
    template: str,
    *,
    title: str,
    show: str,
    model: str = MODEL,
    verification: AdBlock | None = None,
) -> dict[str, Any]:
    return {
        "custom_id": chunk.custom_id if verification is None else f"{chunk.slug}#verify#{chunk.window_index}",
        "params": {
            "model": model,
            "max_tokens": 2048,
            "messages": [{"role": "user", "content": render_prompt(template, chunk.lines, title=title, show=show, verification=verification)}],
            "output_config": {"format": {"type": "json_schema", "schema": LABEL_SCHEMA}},
        },
    }


def _estimate_tokens(requests: Iterable[Mapping[str, Any]]) -> tuple[int, int]:
    input_tokens = 0
    for request in requests:
        params = request.get("params", {})
        messages = params.get("messages", [])
        input_tokens += sum(len(str(message.get("content", ""))) for message in messages) // 4
    # Use the requested maximum as the conservative output projection for the
    # spend gate. Actual usage is recorded separately after completion.
    output_tokens = sum(int(request.get("params", {}).get("max_tokens", 0)) for request in requests)
    return input_tokens, output_tokens


def estimate_cost(input_tokens: int, output_tokens: int) -> float:
    return input_tokens / 1_000_000 * INPUT_PRICE_PER_MTOK + output_tokens / 1_000_000 * OUTPUT_PRICE_PER_MTOK


def _spend_ledger_path(root: str | Path) -> Path:
    return Path(root) / "reports" / "002-labeling-spend.json"


def labeling_spend(root: str | Path) -> float:
    path = _spend_ledger_path(root)
    if not path.exists():
        return 0.0
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError:
        return 0.0
    return sum(float(event.get("costUsd", 0.0)) for event in payload.get("events", []))


def record_spend(root: str | Path, stage: str, spend: Mapping[str, Any]) -> None:
    """Persist actual batch usage so the $150 cap spans separate commands."""
    if not spend or float(spend.get("costUsd", 0.0)) <= 0.0:
        return
    root = Path(root)
    path = _spend_ledger_path(root)
    payload: dict[str, Any] = {"capUsd": SPEND_CAP_USD, "events": []}
    if path.exists():
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(loaded, Mapping):
                payload.update(loaded)
        except json.JSONDecodeError:
            pass
    payload.setdefault("events", []).append({
        "stage": stage,
        "inputTokens": int(spend.get("inputTokens", 0)),
        "outputTokens": int(spend.get("outputTokens", 0)),
        "costUsd": float(spend.get("costUsd", 0.0)),
        "batchId": spend.get("batchId"),
        "recordedAt": datetime.now(timezone.utc).isoformat(),
    })
    write_json(path, payload)
    write_sidecar(path, root, {"stage": stage, "capUsd": SPEND_CAP_USD})


def _as_dict(value: Any) -> Any:
    if isinstance(value, Mapping):
        return dict(value)
    if hasattr(value, "model_dump"):
        return value.model_dump()
    if hasattr(value, "__dict__"):
        return vars(value)
    return value


def parse_response_payload(result: Any) -> dict[str, Any]:
    result = _as_dict(result)
    if isinstance(result, Mapping) and "result" in result:
        result = _as_dict(result["result"])
    if isinstance(result, Mapping) and "message" in result:
        result = _as_dict(result["message"])
    if isinstance(result, Mapping) and "content" in result:
        texts = []
        for block in result["content"]:
            block = _as_dict(block)
            if isinstance(block, Mapping) and block.get("type") == "text":
                texts.append(str(block.get("text", "")))
        result = "".join(texts)
    if isinstance(result, str):
        value = result.strip()
        try:
            parsed = json.loads(value)
        except json.JSONDecodeError:
            match = re.search(r"\{.*\}", value, re.DOTALL)
            if not match:
                raise ValueError("structured response did not contain a JSON object")
            parsed = json.loads(match.group(0))
        result = parsed
    if not isinstance(result, Mapping) or not isinstance(result.get("blocks"), list):
        raise ValueError("structured label response must be {blocks: [...]}")
    return dict(result)


def blocks_from_response(payload: Mapping[str, Any], transcript: Transcript, *, line_floor: int | None = None, line_ceiling: int | None = None) -> list[AdBlock]:
    by_index = {line.index: line for line in transcript.lines}
    result: list[AdBlock] = []
    allowed_categories = {"hostReadSponsor", "programmaticSpot", "selfPromo", "networkCrossPromo"}
    for number, raw in enumerate(payload.get("blocks", [])):
        if not isinstance(raw, Mapping):
            raise ValueError(f"block {number}: expected object")
        start_line, end_line = int(raw["startLine"]), int(raw["endLine"])
        if line_floor is not None and start_line < line_floor:
            raise ValueError(f"block {number}: starts outside requested window")
        if line_ceiling is not None and end_line > line_ceiling:
            raise ValueError(f"block {number}: ends outside requested window")
        if start_line > end_line or start_line not in by_index or end_line not in by_index:
            raise ValueError(f"block {number}: invalid line range {start_line}..{end_line}")
        category = str(raw["category"])
        if category not in allowed_categories:
            raise ValueError(f"block {number}: invalid category {category!r}")
        advertisers = raw["advertisers"]
        if not isinstance(advertisers, list) or not all(isinstance(item, str) for item in advertisers):
            raise ValueError(f"block {number}: advertisers must be a string list")
        rationale = str(raw["rationale"]).strip()
        if not rationale:
            raise ValueError(f"block {number}: rationale is required")
        confidence = float(raw["confidence"])
        if not 0 <= confidence <= 1:
            raise ValueError(f"block {number}: confidence must be in [0,1]")
        result.append(AdBlock(
            start=by_index[start_line].start,
            end=by_index[end_line].end,
            start_line=start_line,
            end_line=end_line,
            category=category,
            advertisers=tuple(advertisers),
            confidence=confidence,
            verified=False,
            rationale=rationale,
        ))
    return result


def _overlap(a: AdBlock, b: AdBlock) -> float:
    return max(0.0, min(a.end, b.end) - max(a.start, b.start))


def _iou(a: AdBlock, b: AdBlock) -> float:
    intersection = _overlap(a, b)
    union = a.duration + b.duration - intersection
    return intersection / union if union else 0.0


def stitch_blocks(blocks: Iterable[AdBlock]) -> list[AdBlock]:
    ordered = sorted(blocks, key=lambda block: (block.start, block.end))
    result: list[AdBlock] = []
    for current in ordered:
        if result and current.start <= result[-1].end:
            previous = result.pop()
            result.append(AdBlock(
                start=min(previous.start, current.start), end=max(previous.end, current.end),
                start_line=min(value for value in (previous.start_line, current.start_line) if value is not None),
                end_line=max(value for value in (previous.end_line, current.end_line) if value is not None),
                category=previous.category or current.category,
                advertisers=tuple(dict.fromkeys(previous.advertisers + current.advertisers)),
                confidence=max(value for value in (previous.confidence, current.confidence) if value is not None) if previous.confidence is not None or current.confidence is not None else None,
                verified=previous.verified if previous.verified is not None else current.verified,
                rationale=previous.rationale or current.rationale,
            ))
        else:
            result.append(current)
    return result


def calibration_metrics(predicted: Mapping[str, Sequence[AdBlock]], gold: Mapping[str, GoldEpisode]) -> dict[str, Any]:
    true_positive = false_positive = false_negative = 0
    boundary_errors: list[float] = []
    per_episode: list[dict[str, Any]] = []
    for slug, gold_episode in gold.items():
        candidates = list(predicted.get(slug, []))
        matched: set[int] = set()
        tp = 0
        for actual in gold_episode.blocks:
            available = [(index, _iou(actual, candidate)) for index, candidate in enumerate(candidates) if index not in matched]
            if available:
                index, iou = max(available, key=lambda value: value[1])
                if iou >= 0.5:
                    matched.add(index)
                    tp += 1
                    boundary_errors.extend([abs(candidates[index].start - actual.start), abs(candidates[index].end - actual.end)])
        fp = len(candidates) - len(matched)
        fn = len(gold_episode.blocks) - tp
        true_positive += tp
        false_positive += fp
        false_negative += fn
        per_episode.append({"slug": slug, "tp": tp, "fp": fp, "fn": fn})
    precision = true_positive / (true_positive + false_positive) if true_positive + false_positive else 0.0
    recall = true_positive / (true_positive + false_negative) if true_positive + false_negative else 0.0
    f1 = 2 * precision * recall / (precision + recall) if precision + recall else 0.0
    ordered = sorted(boundary_errors)
    p50 = ordered[len(ordered) // 2] if ordered else None
    return {"precision": precision, "recall": recall, "f1": f1, "boundaryP50Sec": p50, "matched": true_positive, "falsePositives": false_positive, "misses": false_negative, "perEpisode": per_episode}


def _client():
    raise CredentialRequired(
        "Remote batch labeling is disabled; pass only a test double to legacy batch helpers "
        "or use admodel.offline_labeler."
    )


def create_batch(requests: Sequence[Mapping[str, Any]], *, client: Any | None = None, remaining_budget: float = SPEND_CAP_USD) -> tuple[Any, dict[str, Any]]:
    input_tokens, output_tokens = _estimate_tokens(requests)
    projected = estimate_cost(input_tokens, output_tokens)
    if projected > remaining_budget:
        raise BudgetExceeded(f"projected batch cost ${projected:.2f} exceeds remaining cap ${remaining_budget:.2f}")
    transport_requests = []
    custom_id_map: dict[str, str] = {}
    for request in requests:
        copied = dict(request)
        original = str(request["custom_id"])
        transport = api_custom_id(original)
        if transport in custom_id_map and custom_id_map[transport] != original:
            raise ValueError(f"transport custom_id collision: {original!r} and {custom_id_map[transport]!r}")
        copied["custom_id"] = transport
        custom_id_map[transport] = original
        transport_requests.append(copied)
    batch = (client or _client()).messages.batches.create(requests=transport_requests)
    return batch, {"estimatedInputTokens": input_tokens, "estimatedOutputTokens": output_tokens, "projectedCostUsd": projected, "customIdMap": custom_id_map}


def wait_for_batch(batch_id: str, *, client: Any | None = None, poll_seconds: float = 15.0, timeout_seconds: float = 24 * 60 * 60) -> Any:
    client = client or _client()
    started = time.monotonic()
    while True:
        batch = client.messages.batches.retrieve(batch_id)
        status = getattr(batch, "processing_status", None) or _as_dict(batch).get("processing_status")
        if status == "ended":
            return batch
        if time.monotonic() - started > timeout_seconds:
            raise TimeoutError(f"batch {batch_id} did not finish within {timeout_seconds}s")
        time.sleep(min(60.0, poll_seconds))


def batch_results(batch_id: str, *, client: Any | None = None) -> list[Any]:
    stream = (client or _client()).messages.batches.results(batch_id)
    return list(stream)


def usage_cost(results: Iterable[Any]) -> dict[str, Any]:
    input_tokens = output_tokens = 0
    for entry in results:
        entry_dict = _as_dict(entry)
        result = _as_dict(entry_dict.get("result", {})) if isinstance(entry_dict, Mapping) else {}
        message = _as_dict(result.get("message", {})) if isinstance(result, Mapping) else {}
        usage = _as_dict(message.get("usage", {})) if isinstance(message, Mapping) else {}
        input_tokens += int(usage.get("input_tokens", usage.get("inputTokens", 0)) or 0)
        output_tokens += int(usage.get("output_tokens", usage.get("outputTokens", 0)) or 0)
    return {"inputTokens": input_tokens, "outputTokens": output_tokens, "costUsd": estimate_cost(input_tokens, output_tokens)}


def _result_payload(entry: Any) -> tuple[str, dict[str, Any]]:
    data = _as_dict(entry)
    custom_id = str(data.get("custom_id", ""))
    result = _as_dict(data.get("result", {}))
    if result.get("type") != "succeeded":
        raise RuntimeError(f"batch result {custom_id} did not succeed: {result.get('type')}")
    return custom_id, parse_response_payload(result.get("message", result))


def run_label_batch(
    chunks: Sequence[TranscriptChunk],
    *,
    template: str,
    titles: Mapping[str, str],
    shows: Mapping[str, str],
    client: Any | None = None,
    remaining_budget: float = SPEND_CAP_USD,
) -> tuple[dict[str, list[AdBlock]], dict[str, Any]]:
    requests = [request_for_chunk(chunk, template, title=titles.get(chunk.slug, chunk.slug), show=shows.get(chunk.slug, "")) for chunk in chunks]
    batch, estimate = create_batch(requests, client=client, remaining_budget=remaining_budget)
    batch_id = getattr(batch, "id", None) or _as_dict(batch).get("id")
    if not batch_id:
        raise RuntimeError("batch backend did not return a batch id")
    wait_for_batch(str(batch_id), client=client)
    results = batch_results(str(batch_id), client=client)
    by_id = {chunk.custom_id: chunk for chunk in chunks}
    custom_id_map = estimate.get("customIdMap", {})
    # Preserve empty responses so an episode with no ads still receives a
    # labels-v1 entry and the scale accept criterion remains 99/99 episodes.
    labeled: dict[str, list[AdBlock]] = {chunk.slug: [] for chunk in chunks}
    for entry in results:
        custom_id, payload = _result_payload(entry)
        custom_id = custom_id_map.get(custom_id, custom_id)
        chunk = by_id[custom_id]
        # Build a transcript containing the full episode range so line indices
        # in a response retain their global meaning.
        episode = Transcript(chunk.slug, chunk.lines, chunk.lines[-1].end, source="batch")
        labeled.setdefault(chunk.slug, []).extend(blocks_from_response(payload, episode, line_floor=chunk.start_line, line_ceiling=chunk.end_line))
    actual = usage_cost(results)
    actual.update(estimate)
    actual["batchId"] = str(batch_id)
    return {slug: stitch_blocks(values) for slug, values in labeled.items()}, actual


def verify_labeled_blocks(
    root: Path,
    labeled: Mapping[str, Sequence[AdBlock]],
    rows: Sequence[Mapping[str, Any]],
    *,
    client: Any | None = None,
    remaining_budget: float = SPEND_CAP_USD,
) -> tuple[dict[str, list[AdBlock]], dict[str, Any]]:
    """Re-ask Opus about every found block with ±60 seconds of context."""
    template = prompt_text(root)
    requests: list[dict[str, Any]] = []
    contexts: dict[str, tuple[Transcript, TranscriptChunk, AdBlock]] = {}
    row_by_slug = {str(row["slug"]): row for row in rows}
    ordinal = 0
    for slug, blocks in labeled.items():
        transcript = read_transcript(row_by_slug[slug]["transcript"], slug)
        for block in blocks:
            context_lines = tuple(line for line in transcript.lines if line.end >= block.start - 60 and line.start <= block.end + 60)
            if not context_lines:
                continue
            chunk = TranscriptChunk(slug, ordinal, context_lines[0].index, context_lines[-1].index, context_lines)
            request = request_for_chunk(
                chunk, template, title=str(row_by_slug[slug].get("episodeTitle", slug)),
                show=str(row_by_slug[slug].get("show", "")), verification=block,
            )
            requests.append(request)
            contexts[str(request["custom_id"])] = (transcript, chunk, block)
            ordinal += 1
    if not requests:
        return {slug: list(values) for slug, values in labeled.items()}, {"inputTokens": 0, "outputTokens": 0, "costUsd": 0.0}
    batch, estimate = create_batch(requests, client=client, remaining_budget=remaining_budget)
    batch_id = getattr(batch, "id", None) or _as_dict(batch).get("id")
    wait_for_batch(str(batch_id), client=client)
    results = batch_results(str(batch_id), client=client)
    corrected: dict[str, list[AdBlock]] = {}
    custom_id_map = estimate.get("customIdMap", {})
    for entry in results:
        custom_id, payload = _result_payload(entry)
        custom_id = custom_id_map.get(custom_id, custom_id)
        transcript, chunk, _candidate = contexts[custom_id]
        corrected.setdefault(chunk.slug, []).extend(
            AdBlock(
                start=block.start, end=block.end, start_line=block.start_line, end_line=block.end_line,
                category=block.category, advertisers=block.advertisers, confidence=block.confidence,
                verified=True, rationale=block.rationale,
            )
            for block in blocks_from_response(payload, transcript, line_floor=chunk.start_line, line_ceiling=chunk.end_line)
        )
    actual = usage_cost(results)
    actual.update(estimate)
    actual["batchId"] = str(batch_id)
    # An empty structured response is an explicit verification rejection; do
    # not silently re-add the first-pass candidate.
    return {slug: stitch_blocks(corrected.get(slug, [])) for slug in labeled}, actual


def _episode_rows(root: Path, split: str) -> list[dict[str, Any]]:
    episodes = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    rows = []
    for row in episodes:
        if row.get("split") != split:
            continue
        copied = dict(row)
        copied["transcript"] = str((root / row["transcript"]).resolve())
        rows.append(copied)
    return rows


def label_episodes(root: Path, rows: Sequence[Mapping[str, Any]], *, client: Any | None = None, remaining_budget: float = SPEND_CAP_USD) -> tuple[dict[str, list[AdBlock]], dict[str, Any]]:
    if not rows:
        return {}, {"inputTokens": 0, "outputTokens": 0, "costUsd": 0.0}
    template = prompt_text(root)
    chunks: list[TranscriptChunk] = []
    titles: dict[str, str] = {}
    shows: dict[str, str] = {}
    for row in rows:
        slug = str(row["slug"])
        transcript = read_transcript(row["transcript"], slug)
        chunks.extend(chunk_transcript(transcript))
        titles[slug] = str(row.get("episodeTitle", slug))
        shows[slug] = str(row.get("show", ""))
    return run_label_batch(chunks, template=template, titles=titles, shows=shows, client=client, remaining_budget=remaining_budget)


def add_lexical_flags(
    labels: dict[str, list[AdBlock]],
    lexical: Mapping[str, Iterable[AdBlock]],
) -> dict[str, int]:
    flags = lexical_miss_flags(lexical, labels)
    counts: dict[str, int] = {}
    for slug, blocks in flags.items():
        counts[slug] = len(blocks)
        for block in blocks:
            labels.setdefault(slug, []).append(AdBlock(
                start=block.start, end=block.end, start_line=block.start_line, end_line=block.end_line,
                category="programmaticSpot", advertisers=(), confidence=1.0, verified=False,
                rationale="Auto-added because the lexical detector is the precision floor.",
            ))
        labels[slug] = stitch_blocks(labels[slug])
    return counts


def write_labels(root: Path, labeled: Mapping[str, Iterable[AdBlock]], *, prompt_sha: str, output: Path | None = None) -> Path:
    output = output or root / "data/manifests/labels-v1.json"
    now = datetime.now(timezone.utc).date().isoformat()
    payload = []
    for slug in sorted(labeled):
        blocks = []
        for block in labeled[slug]:
            if block.start_line is None or block.end_line is None:
                raise ValueError(f"labels-v1 block for {slug} is missing line indices")
            blocks.append({
                "startLine": int(block.start_line),
                "endLine": int(block.end_line),
                "startSec": float(block.start),
                "endSec": float(block.end),
                "category": block.category or "programmaticSpot",
                "advertisers": list(block.advertisers),
                "confidence": float(block.confidence if block.confidence is not None else 0.0),
                "verified": bool(block.verified),
                "rationale": block.rationale,
            })
        payload.append({
            "slug": slug,
            "labeler": f"{MODEL}#{prompt_sha}",
            "labeledAt": now,
            "blocks": blocks,
        })
    write_json(output, payload)
    write_sidecar(output, root, {"promptSha": prompt_sha, "model": MODEL})
    return output


def _calibrate(root: Path, *, max_iterations: int = 5) -> dict[str, Any]:
    require_credentials()
    gold = read_gold_ads(root / "data/ground_truth/ads.json")
    rows = _episode_rows(root, "test")
    best: dict[str, Any] | None = None
    ledger: list[dict[str, Any]] = []
    # Prompt iteration is intentionally bounded. The default template is the
    # frozen work-order text; callers may provide a pre-edited prompt between
    # attempts, but this function never performs unbounded prompt search.
    spent = labeling_spend(root)
    stage_spent = 0.0

    def better(candidate: Mapping[str, Any], current: Mapping[str, Any] | None) -> bool:
        if current is None:
            return True
        candidate_metrics = candidate["metrics"]
        current_metrics = current["metrics"]
        return (candidate_metrics["f1"], -(candidate_metrics["boundaryP50Sec"] or float("inf"))) > (
            current_metrics["f1"], -(current_metrics["boundaryP50Sec"] or float("inf"))
        )

    for iteration in range(max_iterations):
        labels, spend = label_episodes(root, rows, remaining_budget=SPEND_CAP_USD - spent)
        spent += float(spend.get("costUsd", 0.0))
        stage_spent += float(spend.get("costUsd", 0.0))
        record_spend(root, f"calibration-{iteration + 1}", spend)
        metrics = calibration_metrics(labels, gold)
        row = {"iteration": iteration + 1, "phase": "first-pass", "metrics": metrics, "spend": spend, "promptSha": file_sha256(root / "configs/label-prompt.txt")}
        ledger.append(row)
        candidate = {"labels": labels, "metrics": metrics, "spend": spend}
        if better(candidate, best):
            best = {"labels": labels, "metrics": metrics, "spend": spend}
        if metrics["f1"] >= 0.90 and (metrics["boundaryP50Sec"] or 0) <= 3.0:
            break

    # If prompt calibration did not reach the freeze bar, use the bounded
    # verification fallback from the work order. This is deliberately capped
    # at two passes and consumes the same global spend budget.
    if best is not None and not (best["metrics"]["f1"] >= 0.90 and (best["metrics"]["boundaryP50Sec"] or 0) <= 3.0):
        verification_labels = best["labels"]
        for attempt in range(2):
            verification_labels, spend = verify_labeled_blocks(
                root,
                verification_labels,
                rows,
                remaining_budget=SPEND_CAP_USD - spent,
            )
            spent += float(spend.get("costUsd", 0.0))
            stage_spent += float(spend.get("costUsd", 0.0))
            record_spend(root, f"calibration-verification-{attempt + 1}", spend)
            metrics = calibration_metrics(verification_labels, gold)
            candidate = {"labels": verification_labels, "metrics": metrics, "spend": spend}
            ledger.append({
                "iteration": max_iterations + attempt + 1,
                "phase": "verification",
                "metrics": metrics,
                "spend": spend,
                "promptSha": file_sha256(root / "configs/label-prompt.txt"),
            })
            if better(candidate, best):
                best = candidate
            if metrics["f1"] >= 0.90 and (metrics["boundaryP50Sec"] or 0) <= 3.0:
                break
    assert best is not None
    report = {
        "calibration": ledger,
        "best": {"metrics": best["metrics"], "spend": best["spend"]},
        "stageSpendUsd": stage_spent,
        "cumulativeSpendUsd": spent,
        "promptSha": file_sha256(root / "configs/label-prompt.txt"),
    }
    output = root / "reports/002-labeling.json"
    output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(output, root, {"stage": "W4 calibration", "prompt": root / "configs/label-prompt.txt"})
    markdown = root / "reports/002-labeling.md"
    lines = [
        "# W4 labeling calibration", "", "| Iteration | Block F1 | Boundary p50 (s) | Input tokens | Output tokens | Cost (USD) |", "|---:|---:|---:|---:|---:|---:|",
    ]
    for item in ledger:
        metrics, spend = item["metrics"], item["spend"]
        lines.append(f"| {item['iteration']} | {metrics['f1']:.4f} | {metrics['boundaryP50Sec'] if metrics['boundaryP50Sec'] is not None else '—'} | {spend.get('inputTokens', 0)} | {spend.get('outputTokens', 0)} | {spend.get('costUsd', 0.0):.4f} |")
    lines.extend([
        "",
        f"Frozen prompt SHA: `{report['promptSha']}`",
        f"Stage spend: **${report['stageSpendUsd']:.4f}**; cumulative labeling spend: **${report['cumulativeSpendUsd']:.4f}**",
        "",
        f"Freeze bar reached: `{best['metrics']['f1'] >= 0.90 and (best['metrics']['boundaryP50Sec'] or 0) <= 3.0}`",
        "",
    ])
    markdown.write_text("\n".join(lines), encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W4 calibration", "prompt": root / "configs/label-prompt.txt"})
    return report


def _label_all(root: Path) -> dict[str, Any]:
    require_credentials()
    frozen_prompt_sha = require_frozen_prompt(root)
    rows = _episode_rows(root, "train") + _episode_rows(root, "dev")
    cumulative_spent = labeling_spend(root)
    labels, first_pass_spend = label_episodes(
        root, rows, remaining_budget=SPEND_CAP_USD - cumulative_spent
    )
    record_spend(root, "scale-first-pass", first_pass_spend)
    cumulative_spent += float(first_pass_spend.get("costUsd", 0.0))
    labels, verification_spend = verify_labeled_blocks(
        root, labels, rows, remaining_budget=SPEND_CAP_USD - cumulative_spent
    )
    record_spend(root, "scale-verification-pass", verification_spend)
    cumulative_spent += float(verification_spend.get("costUsd", 0.0))
    expected_slugs = {str(row["slug"]) for row in rows}
    missing_slugs = sorted(expected_slugs - set(labels))
    if missing_slugs:
        raise RuntimeError(f"label batch did not return all episodes: {missing_slugs[:5]}")
    manifest = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    lexical = lexical_predictions_for_manifest(root, {"episodes": manifest})
    lexical_path = root / "data" / "generated" / "top100_lexical.json"
    lexical_path.parent.mkdir(parents=True, exist_ok=True)
    write_json(
        lexical_path,
        {slug: {"slug": slug, "ads": [block.as_dict() for block in blocks]} for slug, blocks in lexical.items()},
    )
    write_sidecar(lexical_path, root, {"stage": "W4 lexical floor"})
    flags = add_lexical_flags(labels, lexical)
    total_spend = {
        "inputTokens": int(first_pass_spend.get("inputTokens", 0)) + int(verification_spend.get("inputTokens", 0)),
        "outputTokens": int(first_pass_spend.get("outputTokens", 0)) + int(verification_spend.get("outputTokens", 0)),
        "costUsd": float(first_pass_spend.get("costUsd", 0.0)) + float(verification_spend.get("costUsd", 0.0)),
        "firstPass": first_pass_spend,
        "verificationPass": verification_spend,
        "cumulativeCostUsd": cumulative_spent,
    }

    # A show with more than two lexical misses in an episode is re-labeled
    # once, as required by the drift rule. The final lexical auto-flag pass is
    # still applied after replacement so the precision floor is unconditional.
    show_by_slug = {str(row["slug"]): str(row.get("show", "")) for row in rows}
    flagged_shows = {
        show_by_slug[slug]
        for slug, count in flags.items()
        if count > 2 and slug in show_by_slug
    }
    relabel_spend: dict[str, Any] = {"inputTokens": 0, "outputTokens": 0, "costUsd": 0.0}
    relabel_verification_spend: dict[str, Any] = {"inputTokens": 0, "outputTokens": 0, "costUsd": 0.0}
    if flagged_shows:
        relabel_rows = [row for row in rows if str(row.get("show", "")) in flagged_shows]
        relabeled, relabel_spend = label_episodes(
            root,
            relabel_rows,
            remaining_budget=SPEND_CAP_USD - cumulative_spent,
        )
        record_spend(root, "show-relabel-pass", relabel_spend)
        cumulative_spent += float(relabel_spend.get("costUsd", 0.0))
        relabeled, relabel_verification_spend = verify_labeled_blocks(
            root,
            relabeled,
            relabel_rows,
            remaining_budget=SPEND_CAP_USD - cumulative_spent,
        )
        record_spend(root, "show-relabel-verification-pass", relabel_verification_spend)
        cumulative_spent += float(relabel_verification_spend.get("costUsd", 0.0))
        for row in relabel_rows:
            slug = str(row["slug"])
            labels[slug] = list(relabeled.get(slug, []))
        flags = add_lexical_flags(labels, lexical)
        total_spend["relabelPass"] = relabel_spend
        total_spend["relabelVerificationPass"] = relabel_verification_spend
        total_spend["inputTokens"] += int(relabel_spend.get("inputTokens", 0)) + int(relabel_verification_spend.get("inputTokens", 0))
        total_spend["outputTokens"] += int(relabel_spend.get("outputTokens", 0)) + int(relabel_verification_spend.get("outputTokens", 0))
        total_spend["costUsd"] += float(relabel_spend.get("costUsd", 0.0)) + float(relabel_verification_spend.get("costUsd", 0.0))
        total_spend["cumulativeCostUsd"] = cumulative_spent
    output = write_labels(root, labels, prompt_sha=frozen_prompt_sha)
    per_show: dict[str, int] = {}
    for slug, count in flags.items():
        per_show[show_by_slug.get(slug, slug)] = per_show.get(show_by_slug.get(slug, slug), 0) + count
    report = {"episodes": len(labels), "expectedEpisodes": len(rows), "spend": total_spend, "lexicalFlagCounts": flags, "perShowFlagCounts": per_show, "relabelledShows": sorted(flagged_shows), "promptSha": frozen_prompt_sha, "output": str(output)}
    report_path = root / "reports/002-labeling.json"
    report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    write_sidecar(report_path, root, {"stage": "W4 scale", "prompt": root / "configs/label-prompt.txt"})
    markdown = root / "reports/002-labeling.md"
    lines = [
        "# W4 labeling", "", f"Episodes labeled: **{len(labels)}/{len(rows)}**", "", f"Prompt SHA: `{report['promptSha']}`", "", f"Stage spend: **${total_spend['costUsd']:.4f}**; cumulative labeling spend: **${total_spend['cumulativeCostUsd']:.4f}** ({total_spend['inputTokens']} input tokens, {total_spend['outputTokens']} output tokens)", "", "| Show | Lexical auto-flags |", "|---|---:|",
    ]
    for show, count in sorted(per_show.items(), key=lambda item: item[0].casefold()):
        lines.append(f"| {show} | {count} |")
    markdown.write_text("\n".join(lines) + "\n", encoding="utf-8")
    write_sidecar(markdown, root, {"stage": "W4 scale", "prompt": root / "configs/label-prompt.txt"})
    return report


def main() -> None:
    # Keep the historical module entry point safe: callers that still invoke
    # ``python -m admodel.labeler`` receive the same offline artifacts as the
    # Makefile, and no credential lookup or network client is touched.
    parser = argparse.ArgumentParser(description="Offline structured transcript labeling")
    sub = parser.add_subparsers(dest="command", required=True)
    for command in ("calibrate", "label"):
        item = sub.add_parser(command)
        item.add_argument("--project-root", default=".")
    args = parser.parse_args()
    root = Path(args.project_root).resolve()
    from .offline_labeler import run_calibration, run_labeling

    report = run_calibration(root) if args.command == "calibrate" else run_labeling(root)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
