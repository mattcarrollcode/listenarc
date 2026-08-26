#!/usr/bin/env python3
"""Assert decoded block parity between a Torch checkpoint and Core ML."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Mapping


def _coreml_logits(model_path: str | Path, window: Mapping[str, Any]) -> list[list[float]]:
    import coremltools as ct
    import numpy as np

    model = ct.models.MLModel(str(model_path), compute_units=ct.ComputeUnit.ALL)
    output = model.predict({"input_ids": np.asarray([window["inputIds"]], dtype=np.int32), "attention_mask": np.asarray([window["attentionMask"]], dtype=np.int32)})
    value = next(iter(output.values()))
    array = np.asarray(value)
    return array[0].tolist() if array.ndim == 3 else array.tolist()


def compare_blocks(torch_blocks: list[dict[str, Any]], coreml_blocks: list[dict[str, Any]]) -> None:
    def simplify(value: dict[str, Any]) -> tuple[Any, ...]:
        return (value.get("startLine"), value.get("endLine"), round(float(value.get("startSec", value.get("start", 0))), 2), round(float(value.get("endSec", value.get("end", 0))), 2))

    expected = [simplify(value) for value in torch_blocks]
    actual = [simplify(value) for value in coreml_blocks]
    if expected != actual:
        raise AssertionError(f"decoded block mismatch: torch={expected}, coreml={actual}")


def compare_pretokenized(
    checkpoint: str | Path,
    model_path: str | Path,
    pretokenized: Mapping[str, Any],
    *,
    threshold: float,
    device: str = "cpu",
) -> dict[str, Any]:
    """Run both runtimes on every fixed window and compare decoded blocks."""
    import numpy as np
    import torch
    import coremltools as ct

    from admodel.infer import decode_line_probabilities, line_probabilities_from_windows, load_tokenizer_and_model
    from admodel.schema import TranscriptLine
    from admodel.windowing import TokenWindow

    tokenizer, torch_model = load_tokenizer_and_model(checkpoint, device=device)
    windows = [
        TokenWindow(
            index=int(row["index"]), line_indices=tuple(row.get("lineIndices", [])),
            input_ids=tuple(row["inputIds"]), attention_mask=tuple(row["attentionMask"]),
            token_line_indices=tuple(row["tokenLineIndices"]), raw_token_count=int(row.get("rawTokenCount", 0)),
            truncated_lines=tuple(row.get("truncatedLines", [])),
        )
        for row in pretokenized["windows"]
    ]
    torch_probs = []
    torch_device = torch.device(device)
    torch_model.eval()
    with torch.no_grad():
        for window in windows:
            output = torch_model(
                input_ids=torch.tensor([window.input_ids], dtype=torch.long, device=torch_device),
                attention_mask=torch.tensor([window.attention_mask], dtype=torch.long, device=torch_device),
            )
            torch_probs.append(torch.softmax(output.logits[0].float(), dim=-1)[:, 1].cpu().tolist())
    core_model = ct.models.MLModel(str(model_path), compute_units=ct.ComputeUnit.ALL)
    core_probs = []
    for window in windows:
        output = core_model.predict({
            "input_ids": np.asarray([window.input_ids], dtype=np.int32),
            "attention_mask": np.asarray([window.attention_mask], dtype=np.int32),
        })
        logits = np.asarray(next(iter(output.values())))[0]
        logits = logits.reshape((-1, 2))
        logits = logits - logits.max(axis=-1, keepdims=True)
        probabilities = np.exp(logits)
        probabilities /= probabilities.sum(axis=-1, keepdims=True)
        core_probs.append(probabilities[:, 1].tolist())
    lines = [TranscriptLine(int(value["index"]), float(value["start"]), float(value["end"]), str(value["text"])) for value in pretokenized["lines"]]
    torch_blocks = decode_line_probabilities(lines, line_probabilities_from_windows(windows, torch_probs), threshold=threshold)
    core_blocks = decode_line_probabilities(lines, line_probabilities_from_windows(windows, core_probs), threshold=threshold)
    simplified = lambda values: [value.as_dict() for value in values]
    compare_blocks(simplified(torch_blocks), simplified(core_blocks))
    return {"windows": len(windows), "torchBlocks": simplified(torch_blocks), "coremlBlocks": simplified(core_blocks), "parity": "green"}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", required=True)
    parser.add_argument("--pretokenized", required=True)
    parser.add_argument("--torch-blocks")
    parser.add_argument("--coreml-blocks")
    parser.add_argument("--checkpoint")
    parser.add_argument("--threshold", type=float, default=0.5)
    parser.add_argument("--device", choices=("mps", "cuda", "cpu"), default="cpu")
    args = parser.parse_args()
    if args.checkpoint:
        result = compare_pretokenized(
            args.checkpoint, args.model, json.loads(Path(args.pretokenized).read_text()),
            threshold=args.threshold, device=args.device,
        )
        print(json.dumps(result, indent=2))
    else:
        if not args.torch_blocks or not args.coreml_blocks:
            parser.error("--torch-blocks and --coreml-blocks are required without --checkpoint")
        # The actual model-specific torch path is supplied by infer.py; this
        # command verifies the final decoded JSONs and therefore compares
        # blocks, not floating point logits.
        compare_blocks(json.loads(Path(args.torch_blocks).read_text()), json.loads(Path(args.coreml_blocks).read_text()))
        print("parity: green (decoded blocks identical)")


if __name__ == "__main__":
    main()
