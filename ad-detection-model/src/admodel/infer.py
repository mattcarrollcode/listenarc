"""Model inference, line-probability decoding, and pre-tokenization."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
from typing import Any, Iterable, Mapping, Sequence

from .provenance import write_sidecar
from .schema import AdBlock, TranscriptLine, read_transcript
from .windowing import TokenWindow, build_windows, lines_from_any


def merge_ad_lines(ad_line_indices: Iterable[int], merge_gap: int = 3) -> list[tuple[int, int]]:
    selected = sorted(set(int(value) for value in ad_line_indices))
    if not selected:
        return []
    runs: list[list[int]] = [[selected[0], selected[0]]]
    for value in selected[1:]:
        if value - runs[-1][1] - 1 <= merge_gap:
            runs[-1][1] = value
        else:
            runs.append([value, value])
    return [(start, end) for start, end in runs]


def decode_line_probabilities(
    lines: Sequence[TranscriptLine | Mapping[str, Any]],
    line_probabilities: Mapping[int, float] | Sequence[float],
    *,
    threshold: float = 0.5,
    merge_gap: int = 3,
    min_sec: float = 8.0,
) -> list[AdBlock]:
    """Apply the exact τ → line-run → merge → minimum-duration recipe."""
    normalized = lines_from_any(lines)
    if isinstance(line_probabilities, Mapping):
        probability = {int(key): float(value) for key, value in line_probabilities.items()}
    else:
        probability = {index: float(value) for index, value in enumerate(line_probabilities)}
    ad_indices = [line.index for line in normalized if probability.get(line.index, 0.0) >= threshold]
    blocks: list[AdBlock] = []
    for start_index, end_index in merge_ad_lines(ad_indices, merge_gap):
        selected = [line for line in normalized if start_index <= line.index <= end_index]
        if not selected:
            continue
        start, end = selected[0], selected[-1]
        if end.end - start.start < min_sec:
            continue
        blocks.append(
            AdBlock(
                start=start.start,
                end=end.end,
                start_line=start.index,
                end_line=end.index,
                category="model",
                confidence=sum(probability.get(line.index, 0.0) for line in selected) / len(selected),
            )
        )
    return blocks


def line_probabilities_from_windows(
    windows: Sequence[TokenWindow],
    window_ad_probabilities: Sequence[Sequence[float]],
) -> dict[int, float]:
    """Average token probabilities per line, then average across windows."""
    values: dict[int, list[float]] = {}
    for window, probabilities in zip(windows, window_ad_probabilities):
        if len(probabilities) < len(window.token_line_indices):
            raise ValueError(f"window {window.index}: probability vector is shorter than token mapping")
        per_window: dict[int, list[float]] = {}
        for token_index, line_index in enumerate(window.token_line_indices):
            if line_index < 0 or token_index >= len(probabilities) or not window.attention_mask[token_index]:
                continue
            per_window.setdefault(line_index, []).append(float(probabilities[token_index]))
        for line_index, token_values in per_window.items():
            if token_values:
                values.setdefault(line_index, []).append(sum(token_values) / len(token_values))
    return {line_index: sum(items) / len(items) for line_index, items in values.items() if items}


def _torch_device(device: str):
    import torch

    if device == "mps" and not torch.backends.mps.is_available():
        raise RuntimeError("MPS requested but torch.backends.mps.is_available() is false")
    if device == "cuda" and not torch.cuda.is_available():
        raise RuntimeError("CUDA requested but torch.cuda.is_available() is false")
    return torch.device(device)


def load_tokenizer_and_model(
    checkpoint: str | os.PathLike[str],
    *,
    device: str = "mps",
    num_labels: int = 2,
):
    """Load a fine-tuned HF token classifier with the plan's MPS settings."""
    import torch
    from transformers import AutoModelForTokenClassification, AutoTokenizer

    tokenizer = AutoTokenizer.from_pretrained(str(checkpoint))
    kwargs: dict[str, Any] = {"num_labels": num_labels}
    if device == "mps":
        kwargs["attn_implementation"] = "sdpa"
    model = AutoModelForTokenClassification.from_pretrained(str(checkpoint), **kwargs)
    model.to(_torch_device(device))
    model.eval()
    return tokenizer, model


def predict_windows(
    lines: Sequence[TranscriptLine],
    tokenizer: Any,
    model: Any,
    *,
    max_tokens: int,
    stride: int,
    device: str = "mps",
) -> tuple[list[TokenWindow], dict[int, float]]:
    import torch

    windows = build_windows(lines, tokenizer, max_tokens=max_tokens, stride=stride)
    torch_device = _torch_device(device)
    per_window: list[list[float]] = []
    with torch.no_grad():
        for window in windows:
            input_ids = torch.tensor([window.input_ids], dtype=torch.long, device=torch_device)
            attention = torch.tensor([window.attention_mask], dtype=torch.long, device=torch_device)
            output = model(input_ids=input_ids, attention_mask=attention)
            probabilities = torch.softmax(output.logits[0].float(), dim=-1)[:, 1]
            per_window.append(probabilities.detach().cpu().tolist())
    return windows, line_probabilities_from_windows(windows, per_window)


def predict_transcript(
    transcript: Sequence[TranscriptLine],
    checkpoint: str | os.PathLike[str],
    *,
    max_tokens: int,
    stride: int,
    threshold: float,
    merge_gap: int = 3,
    min_sec: float = 8.0,
    device: str = "mps",
) -> tuple[list[AdBlock], dict[int, float]]:
    tokenizer, model = load_tokenizer_and_model(checkpoint, device=device)
    _, probabilities = predict_windows(
        list(transcript), tokenizer, model, max_tokens=max_tokens, stride=stride, device=device
    )
    return (
        decode_line_probabilities(
            transcript, probabilities, threshold=threshold, merge_gap=merge_gap, min_sec=min_sec
        ),
        probabilities,
    )


def pretokenize_transcript(
    transcript: Sequence[TranscriptLine], tokenizer: Any, *, max_tokens: int, stride: int
) -> dict[str, Any]:
    windows = build_windows(transcript, tokenizer, max_tokens=max_tokens, stride=stride)
    return {
        "schemaVersion": 1,
        "windowTokens": max_tokens,
        "strideTokens": stride,
        "lines": [
            {"index": line.index, "start": line.start, "end": line.end, "text": line.text}
            for line in transcript
        ],
        "windows": [
            {
                "index": window.index,
                "lineIndices": list(window.line_indices),
                "inputIds": list(window.input_ids),
                "attentionMask": list(window.attention_mask),
                "tokenLineIndices": list(window.token_line_indices),
                "rawTokenCount": window.raw_token_count,
                "truncatedLines": list(window.truncated_lines),
            }
            for window in windows
        ],
    }


def _cli_tokenize(args: argparse.Namespace) -> None:
    from transformers import AutoTokenizer

    root = Path(args.project_root).resolve()
    transcript = read_transcript(args.transcript, args.slug)
    tokenizer = AutoTokenizer.from_pretrained(args.tokenizer)
    payload = pretokenize_transcript(transcript.lines, tokenizer, max_tokens=args.window_tokens, stride=args.stride)
    payload["tokenizer"] = args.tokenizer
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    write_sidecar(output, root, {"tokenizer": args.tokenizer, "windowTokens": args.window_tokens, "stride": args.stride})
    print(output)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    tokenize = sub.add_parser("tokenize")
    tokenize.add_argument("transcript")
    tokenize.add_argument("--tokenizer", required=True)
    tokenize.add_argument("--window-tokens", type=int, required=True)
    tokenize.add_argument("--stride", type=int, required=True)
    tokenize.add_argument("--output", required=True)
    tokenize.add_argument("--slug")
    tokenize.add_argument("--project-root", default=".")
    args = parser.parse_args()
    if args.command == "tokenize":
        _cli_tokenize(args)


if __name__ == "__main__":
    main()
