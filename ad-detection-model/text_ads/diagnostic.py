"""Diagnostic (UNTRAINED) timed model for export and Swift parity checks.

Proves the three-input Core ML interface before any costly training:

    python -m text_ads.diagnostic runs/timed-diagnostic

writes ``model.mlpackage`` (FP32, 2,048 tokens) with its export receipt,
``diagnostic-model.safetensors``, and ``reference.json``: PyTorch dense logits
and semi-Markov intervals for a synthetic multi-window transcript. The Swift
test ``ModernBERTTimedSmokeParityTests`` compares the app path against it.
The time_mlp output layer is randomized so timing actually changes the logits.
This model is never a candidate.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict
import hashlib
import json
from pathlib import Path
import random

import torch
from safetensors.torch import save_file

from . import time_features
from .data import Episode, Word
from .decode import DecodeConfig, Word as EvidenceWord, semi_markov
from .export_coreml import export
from .model import ModernBertAdModel, TIMED_SCHEMA, cached_backbone_path, load_tokenizer
from .predict import predict_episode

VOCABULARY = ("this episode is brought to you by acme use code listen for twenty percent off "
              "welcome back to the show today we talk about history science music and the news").split()


def synthetic_episode(words: int = 3200, duration: float = 1610.0) -> Episode:
    rng = random.Random(20260925)
    parts, rows, offset = [], [], 0
    for index in range(words):
        text = rng.choice(VOCABULARY)
        if index:
            parts.append(" ")
            offset += 1
        start = round(index * 0.5, 3)
        rows.append(Word(f"s0:w{index}", index, text, offset, offset + len(text), start,
                         round(start + 0.4, 3), 0, 0, 0))
        parts.append(text)
        offset += len(text)
    return Episode("diagnostic", "benchmark", "".join(parts), tuple(rows), duration)


def build(out: Path, *, sequence_length: int = 2048, overlap: int = 512) -> dict:
    out = Path(out)
    out.mkdir(parents=True, exist_ok=False)
    torch.manual_seed(20260925)
    model = ModernBertAdModel.from_pretrained(timing=True)
    torch.nn.init.normal_(model.time_mlp[2].weight, std=0.02)
    model.eval()
    weights = {key: value.detach().contiguous() for key, value in model.state_dict().items()}
    save_file(weights, str(out / "diagnostic-model.safetensors"), metadata={"schema": TIMED_SCHEMA})
    receipt = export(model, out / "model.mlpackage", sequence_length=sequence_length,
                     smoke=True, precision="float32")
    (out / "export-receipt.json").write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
    episode = synthetic_episode()
    dense = predict_episode(model, episode, load_tokenizer(), max_length=sequence_length, overlap=overlap)
    decoder = DecodeConfig(threshold=-1.0)
    evidence = [EvidenceWord(row["id"], row["start"], row["end"], row["adness_logit"],
                             row["start_logit"], row["end_logit"]) for row in dense["words"]]
    intervals = semi_markov(evidence, None, decoder)
    runtime = {"schemaVersion": 2, "pretrainedRevision": "8949b909ec900327062f0ebf497f51aef5e6f0c8",
               "maxSequenceLength": sequence_length, "overlapTokens": overlap,
               "calibrationTemperature": decoder.temperature, "calibrated": False,
               "decoder": {"mode": "semi_markov", **asdict(decoder)},
               "timeFeatures": {"schema": time_features.SCHEMA, "digest": time_features.DIGEST,
                                "count": time_features.COUNT}}
    reference = {"kind": "modernbert-timed-diagnostic-reference-v1",
                 "duration": episode.duration_seconds,
                 "text_sha256": hashlib.sha256(episode.text.encode()).hexdigest(),
                 "words": [{"text": w.text, "start": w.start, "end": w.end} for w in episode.words],
                 "runtime_config": runtime, "window_count": dense["window_count"],
                 "adness_logits": [row["adness_logit"] for row in dense["words"]],
                 "start_logits": [row["start_logit"] for row in dense["words"]],
                 "end_logits": [row["end_logit"] for row in dense["words"]],
                 "intervals": [{"start": span.start, "end": span.end} for span in intervals],
                 "tokenizer_path": str(cached_backbone_path() / "tokenizer.json"),
                 "coreml_max_absolute_error": receipt.get("max_absolute_error"),
                 "coreml_mean_absolute_error": receipt.get("mean_absolute_error")}
    (out / "reference.json").write_text(json.dumps(reference) + "\n")
    return {"out": str(out), "window_count": dense["window_count"], "intervals": len(intervals),
            "coreml_max_absolute_error": receipt.get("max_absolute_error"),
            "coreml_mean_absolute_error": receipt.get("mean_absolute_error"),
            "prediction_error": receipt.get("prediction_error")}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    print(json.dumps(build(args.out), indent=2))


if __name__ == "__main__":
    main()
