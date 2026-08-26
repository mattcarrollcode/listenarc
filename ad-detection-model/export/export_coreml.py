#!/usr/bin/env python3
"""Export a token classifier to fixed-shape Core ML and quantize its weights."""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Any

MODELS = {
    "modernbert": {"base": "answerdotai/ModernBERT-base", "windowTokens": 1024, "strideTokens": 512},
    "minilm": {"base": "microsoft/MiniLM-L12-H384-uncased", "windowTokens": 512, "strideTokens": 256},
}


class ExportFailure(RuntimeError):
    pass


def _load_model(source: str | Path, *, window_tokens: int):
    import torch
    from transformers import AutoModelForTokenClassification, AutoTokenizer

    tokenizer = AutoTokenizer.from_pretrained(str(source))
    model = AutoModelForTokenClassification.from_pretrained(str(source), num_labels=2, attn_implementation="eager")
    model.eval().float()

    class LogitsOnly(torch.nn.Module):
        def __init__(self, inner, width: int):
            super().__init__()
            self.inner = inner
            # BERT's default embedding path derives the end of the position
            # slice through ``int(tensor)``.  That is valid TorchScript, but
            # coremltools cannot lower the resulting tensor-to-scalar node
            # for a fixed-shape export.  Supplying these inputs explicitly
            # keeps the exact model computation while making the trace fully
            # static.  Other encoder families (notably ModernBERT) use a
            # different embedding implementation, so leave their signature
            # unchanged and let the normal tracing/export fallback handle it.
            self._fixed_bert_inputs = bool(
                hasattr(inner, "bert") and hasattr(inner.bert, "embeddings")
            )
            if self._fixed_bert_inputs:
                self.register_buffer(
                    "position_ids",
                    torch.arange(width, dtype=torch.long).reshape(1, width),
                )
                self.register_buffer(
                    "token_type_ids",
                    torch.zeros((1, width), dtype=torch.long),
                )

        def forward(self, input_ids, attention_mask):
            kwargs = {
                "input_ids": input_ids.long(),
                "attention_mask": attention_mask.long(),
            }
            if self._fixed_bert_inputs:
                kwargs.update(
                    position_ids=self.position_ids,
                    token_type_ids=self.token_type_ids,
                )
            return self.inner(**kwargs).logits

    return tokenizer, LogitsOnly(model, window_tokens).eval()


def convert_model(
    base: str,
    output: str | Path,
    *,
    window_tokens: int,
    quantize: bool = True,
    checkpoint: str | Path | None = None,
) -> dict[str, Any]:
    import numpy as np
    import torch
    import coremltools as ct

    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    source = checkpoint or base
    tokenizer, model = _load_model(source, window_tokens=window_tokens)
    input_ids = torch.zeros((1, window_tokens), dtype=torch.int32)
    attention_mask = torch.ones((1, window_tokens), dtype=torch.int32)
    try:
        traced = torch.jit.trace(model, (input_ids, attention_mask), strict=False)
        rung = "torch.jit.trace"
    except Exception as trace_error:
        # torch.export is the prescribed second rung. Keep the failure in the
        # report rather than hiding it behind a different conversion strategy.
        try:
            exported = torch.export.export(model, (input_ids, attention_mask))
            traced = exported
            rung = "torch.export"
        except Exception as export_error:
            raise ExportFailure(f"trace failed: {trace_error}; torch.export failed: {export_error}") from export_error

    conversion_kwargs = {
        "inputs": [
            ct.TensorType(name="input_ids", shape=(1, window_tokens), dtype=np.int32),
            ct.TensorType(name="attention_mask", shape=(1, window_tokens), dtype=np.int32),
        ],
        "minimum_deployment_target": ct.target.iOS17,
        "compute_units": ct.ComputeUnit.ALL,
    }
    try:
        mlmodel = ct.convert(traced, **conversion_kwargs)
    except Exception as trace_conversion_error:
        try:
            exported = torch.export.export(model, (input_ids, attention_mask))
            mlmodel = ct.convert(exported, **conversion_kwargs)
            rung = "torch.export"
        except Exception as export_conversion_error:
            raise ExportFailure(
                f"trace conversion failed: {trace_conversion_error}; torch.export conversion failed: {export_conversion_error}"
            ) from export_conversion_error
    fp_path = output.with_name(output.stem + "-fp16.mlpackage")
    mlmodel.save(str(fp_path))
    quantized_path: Path | None = None
    quantization_error = None
    if quantize:
        try:
            from coremltools.optimize.coreml import OpLinearQuantizerConfig, OptimizationConfig, linear_quantize_weights

            config = OptimizationConfig(global_config=OpLinearQuantizerConfig(mode="linear", weight_threshold=0))
            quantized = linear_quantize_weights(mlmodel, config)
            quantized_path = output
            quantized.save(str(quantized_path))
        except Exception as error:  # pragma: no cover - depends on coremltools build
            quantization_error = str(error)
            quantized_path = fp_path
    else:
        quantized_path = fp_path
    tokenizer_path = output.parent / "tokenizer"
    tokenizer.save_pretrained(tokenizer_path)
    return {
        "base": base,
        "source": str(source),
        "windowTokens": window_tokens,
        "conversionRung": rung,
        "fp16Path": str(fp_path),
        "artifactPath": str(quantized_path),
        "quantizationError": quantization_error,
        "elapsedSec": round(time.monotonic() - started, 3),
    }


def benchmark_artifact(
    project_root: str | Path,
    artifact: str | Path,
    tokenizer_source: str | Path,
    *,
    window_tokens: int,
    stride: int,
) -> dict[str, Any]:
    """Benchmark one converted artifact on the first 60 minutes of a real episode."""
    from admodel.infer import pretokenize_transcript
    from admodel.schema import read_transcript
    from transformers import AutoTokenizer

    root = Path(project_root).resolve()
    episodes = json.loads((root / "data/manifests/episodes.json").read_text(encoding="utf-8"))
    candidates = [row for row in episodes if row.get("source") == "top100"]
    if not candidates:
        raise RuntimeError("no top100 episode is available for the W3 benchmark")
    row = max(candidates, key=lambda value: float(value.get("durationSec", 0.0)))
    transcript_path = Path(str(row["transcript"]))
    if not transcript_path.is_absolute():
        transcript_path = root / transcript_path
    transcript = read_transcript(transcript_path, str(row["slug"]))
    lines = [line for line in transcript.lines if line.start < 60 * 60]
    if lines and lines[-1].end > 60 * 60:
        lines[-1] = type(lines[-1])(
            lines[-1].index, lines[-1].start, 60 * 60, lines[-1].text, lines[-1].words
        )
    if not lines:
        raise RuntimeError(f"benchmark transcript is empty: {transcript_path}")
    tokenizer = AutoTokenizer.from_pretrained(str(tokenizer_source))
    payload = pretokenize_transcript(lines, tokenizer, max_tokens=window_tokens, stride=stride)
    with tempfile.TemporaryDirectory(prefix="admodel-bench-") as temporary:
        input_path = Path(temporary) / "pretokenized.json"
        input_path.write_text(json.dumps(payload), encoding="utf-8")
        command = [
            "swift", "run", "--package-path", str(root / "coreml-bench"), "coreml-bench",
            str(artifact), str(input_path), str(window_tokens), str(stride),
        ]
        try:
            completed = subprocess.run(command, capture_output=True, text=True, timeout=30 * 60)
        except (OSError, subprocess.SubprocessError) as error:
            return {"status": "failed", "error": str(error), "episode": row["slug"]}
    output = (completed.stdout or "") + (completed.stderr or "")
    if completed.returncode != 0:
        return {"status": "failed", "error": output.strip()[-4000:], "episode": row["slug"]}
    wall_match = re.search(r"wallClockSec=([0-9.]+)", output)
    plan_match = re.search(r"computePlan=(.+)", output)
    return {
        "status": "benchmarked",
        "episode": row["slug"],
        "durationSec": min(float(row.get("durationSec", 0.0)), 60 * 60),
        "windows": len(payload["windows"]),
        "latencySecPer60Min": float(wall_match.group(1)) if wall_match else None,
        "computeUnits": plan_match.group(1).strip() if plan_match else "unreported",
        "rawOutput": output[-4000:],
    }


def export_spike(project_root: str | Path, *, output_root: str | Path | None = None) -> dict[str, Any]:
    root = Path(project_root).resolve()
    output_root = Path(output_root or root / "models" / "export-spike")
    rows: dict[str, Any] = {}
    for name, config in MODELS.items():
        try:
            rows[name] = convert_model(config["base"], output_root / name / "AdClassifier.mlpackage", window_tokens=config["windowTokens"], quantize=False)
            rows[name]["status"] = "converted"
        except Exception as error:
            rows[name] = {"base": config["base"], "windowTokens": config["windowTokens"], "status": "failed", "error": str(error)}
            continue
        try:
            rows[name]["benchmark"] = benchmark_artifact(
                root,
                rows[name]["artifactPath"],
                output_root / name / "tokenizer",
                window_tokens=config["windowTokens"],
                stride=config["strideTokens"],
            )
        except Exception as error:
            rows[name]["benchmark"] = {"status": "failed", "error": str(error)}
        rows[name].update({
            key: value for key, value in rows[name]["benchmark"].items()
            if key in {"latencySecPer60Min", "computeUnits"}
        })
    modern_ok = rows.get("modernbert", {}).get("status") == "converted"
    modern_latency = rows.get("modernbert", {}).get("latencySecPer60Min")
    modern_gate = modern_ok and modern_latency is not None and modern_latency <= 45.0
    report = {
        "stage": "W3 export spike",
        "models": rows,
        "verdict": "modernbert-primary" if modern_gate else "minilm-primary-modernbert-distillation-teacher",
        "verdictRule": "ModernBERT requires conversion success and <=45s per 60-minute episode; otherwise MiniLM is primary.",
    }
    report_path = root / "reports" / "001-export-spike.json"
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    from admodel.provenance import write_sidecar

    write_sidecar(report_path, root, MODELS)
    markdown = root / "reports" / "001-export-spike.md"
    table = [
        "# W3 Core ML export spike", "",
        "| Model | Conversion rung/status | Latency per 60-min episode | Compute placement |", "|---|---|---:|---|",
    ]
    for name, value in rows.items():
        status = value.get("conversionRung", value.get("status", "unknown"))
        latency = value.get("latencySecPer60Min", "not benchmarked")
        table.append(f"| {name} | {status} | {latency} | {value.get('computeUnits', 'not benchmarked')} |")
    table.extend(["", f"**Verdict:** `{report['verdict']}`", "", report["verdictRule"], ""])
    markdown.write_text("\n".join(table), encoding="utf-8")
    write_sidecar(markdown, root, MODELS)
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", default=".")
    parser.add_argument("--model", choices=tuple(MODELS), default=None)
    parser.add_argument("--output")
    parser.add_argument("--checkpoint", help="fine-tuned HF checkpoint for W8; omitted for the stock W3 spike")
    parser.add_argument("--spike", action="store_true")
    parser.add_argument("--no-quantize", action="store_true")
    args = parser.parse_args()
    if args.spike or args.model is None:
        print(json.dumps(export_spike(args.project_root), indent=2))
        return
    config = MODELS[args.model]
    output = args.output or str(Path(args.project_root) / "models" / args.model / "AdClassifier.mlpackage")
    result = convert_model(
        config["base"],
        output,
        window_tokens=config["windowTokens"],
        quantize=not args.no_quantize,
        checkpoint=args.checkpoint,
    )
    from admodel.provenance import write_sidecar

    write_sidecar(
        result["artifactPath"],
        Path(args.project_root).resolve(),
        {"model": args.model, "checkpoint": args.checkpoint, "windowTokens": config["windowTokens"]},
        {"result": result},
    )
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
