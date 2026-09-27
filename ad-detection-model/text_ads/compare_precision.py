"""Compare an FP16 Core ML export with the FP32 export on development roles.

Both exports score every calibration and selection episode; both are decoded
with the candidate's frozen semi-Markov decoder and duration prior. Never
reads human32. The receipt gates FP16 packaging (``package.check_fp16_comparison``).

    python -m text_ads.compare_precision --fp32 FP32.mlpackage --fp16 FP16.mlpackage \\
        --candidate runs/timing-v1-final/candidate --split-audit RUN/split-audit.json \\
        --out runs/timing-v1-final/fp16-development-comparison.json
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np
import torch

from .calibrate import _intersection, _length, _union, development_score
from .decode import DecodeConfig, DurationPrior, semi_markov
from .grade import _development_example
from .model import load_tokenizer

PACKAGE = Path(__file__).resolve().parents[1]


class CoreMLModel:
    """Presents a Core ML export as the timed PyTorch model's call signature."""

    timing = True

    def __init__(self, path: Path):
        import coremltools as ct
        self.model = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_GPU)

    def eval(self):
        return self

    def __call__(self, input_ids, attention_mask, time_features):
        out = self.model.predict({"input_ids": input_ids.numpy().astype(np.int32),
                                  "attention_mask": attention_mask.numpy().astype(np.int32),
                                  "time_features": time_features.numpy().astype(np.float32)})
        return tuple(torch.from_numpy(np.asarray(out[name], dtype=np.float32))
                     for name in ("adness_logits", "start_logits", "end_logits"))


def compare(*, fp32: Path, fp16: Path, candidate: Path, split_audit: Path,
            root: Path = PACKAGE / "data", limit: int | None = None) -> dict:
    config = json.loads((candidate / "config.json").read_text())
    decoder = DecodeConfig(**{k: v for k, v in config["decoder"].items() if k != "mode"})
    prior = DurationPrior(**config["durationPrior"])
    window = {"max_length": config["maxSequenceLength"], "overlap": config["overlapTokens"]}
    roles = json.loads(Path(split_audit).read_text())["eligible_roles"]
    manifest = {row["episode_id"]: row for row in
                json.loads((root / "text-corpus-v1/manifest.json").read_text())["records"]}
    models = {"fp32": CoreMLModel(fp32), "fp16": CoreMLModel(fp16)}
    tokenizer = load_tokenizer()
    episodes = [(role, eid) for role in ("calibration", "selection") for eid in roles[role]][:limit]
    examples = {name: [] for name in models}
    agreement = {"both": 0.0, "fp32_only": 0.0, "fp16_only": 0.0}
    largest = []
    for role, eid in episodes:
        scored = {name: _development_example(root, manifest[eid], role, model, tokenizer, "cpu", window)
                  for name, model in models.items()}
        for name in models:
            examples[name].append(scored[name])
        largest.append(float(np.max(np.abs(np.array([w.ad for w in scored["fp32"]["words"]])
                                           - np.array([w.ad for w in scored["fp16"]["words"]])))))
        spans = {name: _union((s.start, s.end) for s in semi_markov(scored[name]["words"], prior, decoder))
                 for name in models}
        both = _intersection(spans["fp32"], spans["fp16"])
        agreement["both"] += both
        agreement["fp32_only"] += _length(spans["fp32"]) - both
        agreement["fp16_only"] += _length(spans["fp16"]) - both
    return {"kind": "modernbert-precision-comparison", "roles": ["calibration", "selection"],
            "episodes": len(episodes),
            "fp32": development_score(examples["fp32"], decoder, prior),
            "fp16": development_score(examples["fp16"], decoder, prior),
            "span_agreement_seconds": agreement,
            "adness_logit_max_abs_diff": {"median": float(np.median(largest)), "max": float(np.max(largest))}}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--fp32", type=Path, required=True)
    parser.add_argument("--fp16", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True, help="FP32 candidate (config.json)")
    parser.add_argument("--split-audit", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--limit", type=int)
    args = parser.parse_args()
    result = compare(fp32=args.fp32, fp16=args.fp16, candidate=args.candidate,
                     split_audit=args.split_audit, limit=args.limit)
    with args.out.open("x") as handle:
        handle.write(json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
