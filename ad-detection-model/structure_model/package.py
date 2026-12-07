"""Package a graded structure model for the app.

    python -m structure_model.package RUN --base BASE --grade GRADE \
        --chapters CHAPTERS --out app/ListenArc/Resources/StructureModel

Writes, into ``OUT``:

- ``StructureModel.mlpackage``: one FP16 ML Program with two functions,
  ``encode`` (4K pruned token ids, mask and timing features to encoder
  states, type logits and start logits) and ``decode_title`` (24 title ids,
  the states and a chapter span to title logits). The functions share the
  embedding table.
- ``vocabulary.json`` and ``merges.bin``: Gemma's BPE tokenizer in a compact
  form (the 262,144 pieces, the added tokens, and every merge as three
  little-endian int32 ids: left, right, result, in rank order).
- ``structure-config.json``: windowing, the pruned vocabulary, the chapter
  decoder, title prefixes and the frozen ad decoder and duration prior.
- ``manifest.json``: the files and their SHA-256 (directories hashed as
  ``text_ads.package.swift_resource_sha256`` does).

``GRADE`` is the ``structure_model.grade freeze`` output for this run (its
calibration and duration prior ship unchanged); ``CHAPTERS`` is the
``structure_model.chapters`` output (its threshold).
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import struct
import tempfile

import numpy as np

from structure_model import data as D
from structure_model import model as M
from structure_model import prune as P
from structure_model import t5gemma2 as T
from structure_model.grade import CLIP, TOKENIZER
from text_ads import time_features
from text_ads.package import sha256, swift_resource_sha256

SCHEMA = 1
CHAPTER_TOLERANCE_SECONDS = 30.0


def tokenizer_files(out: Path) -> dict:
    from huggingface_hub import hf_hub_download
    source = json.loads(Path(hf_hub_download(TOKENIZER, "tokenizer.json")).read_text())
    model = source["model"]
    if (model["type"] != "BPE" or not model["byte_fallback"] or model.get("ignore_merges")
            or source["normalizer"] != {"type": "Replace", "pattern": {"String": " "}, "content": "▁"}):
        raise ValueError("unexpected tokenizer layout; the Swift tokenizer implements Gemma's only")
    vocab = model["vocab"]
    pieces = [None] * len(vocab)
    for piece, index in vocab.items():
        pieces[index] = piece
    if any(p is None for p in pieces):
        raise ValueError("vocabulary ids are not contiguous")
    added = sorted([a["content"], a["id"]] for a in source["added_tokens"])
    for content, index in added:
        if index >= len(pieces) or pieces[index] != content:
            raise ValueError("added token outside the vocabulary")
    (out / "vocabulary.json").write_text(json.dumps({
        "kind": "gemma-bpe", "pieces": pieces, "added": added, "unk": vocab[model["unk_token"]],
        "byte_fallback": True}, ensure_ascii=False, separators=(",", ":")))
    with (out / "merges.bin").open("wb") as handle:
        for left, right in (m if isinstance(m, list) else m.split(" ", 1) for m in model["merges"]):
            handle.write(struct.pack("<iii", vocab[left], vocab[right], vocab[left + right]))
    return {"pieces": len(pieces), "merges": len(model["merges"])}


def export_model(run: Path, base: Path, out: Path, length: int) -> None:
    import coremltools as ct
    import torch
    from structure_model.torch_mirror import DecodeTitle, Encode, Mirror
    cfg = T.Config.from_dict(json.loads((base / "config.json").read_text()))
    mirror = Mirror(M.load_params(run / "params.npz"), cfg.encoder, cfg.decoder,
                    length, D.TITLE_TOKENS).eval()
    ids = torch.zeros(1, length, dtype=torch.int32)
    mask = torch.ones(1, length, dtype=torch.int32)
    timing = torch.zeros(1, length, time_features.COUNT)
    title = torch.zeros(1, D.TITLE_TOKENS, dtype=torch.int32)
    span = torch.zeros(1, length, dtype=torch.int32)
    with torch.no_grad():
        states, _, _ = mirror.encode(ids.long(), mask, timing)
    hidden = cfg.encoder.hidden_size
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        for name, module, example, inputs, outputs in (
                ("encode", Encode(mirror), (ids, mask, timing),
                 [ct.TensorType("input_ids", (1, length), np.int32),
                  ct.TensorType("attention_mask", (1, length), np.int32),
                  ct.TensorType("time", (1, length, time_features.COUNT), np.float32)],
                 [ct.TensorType("states", dtype=np.float16), ct.TensorType("type_logits", dtype=np.float32),
                  ct.TensorType("start_logits", dtype=np.float32)]),
                ("decode_title", DecodeTitle(mirror), (title, states, span),
                 [ct.TensorType("title_ids", (1, D.TITLE_TOKENS), np.int32),
                  ct.TensorType("states", (1, length, hidden), np.float16),
                  ct.TensorType("span", (1, length), np.int32)],
                 [ct.TensorType("logits", dtype=np.float32)])):
            traced = torch.jit.trace(module, example)
            converted = ct.convert(traced, inputs=inputs, outputs=outputs, convert_to="mlprogram",
                                   compute_precision=ct.precision.FLOAT16,
                                   minimum_deployment_target=ct.target.iOS18)
            converted.save(str(scratch / f"{name}.mlpackage"))
        descriptor = ct.utils.MultiFunctionDescriptor()
        for name in ("encode", "decode_title"):
            descriptor.add_function(str(scratch / f"{name}.mlpackage"), src_function_name="main",
                                    target_function_name=name)
        descriptor.default_function_name = "encode"
        ct.utils.save_multifunction(descriptor, str(out / "StructureModel.mlpackage"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--grade", type=Path, required=True)
    parser.add_argument("--chapters", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--skip-model", action="store_true",
                        help="rewrite everything but the Core ML package")
    args = parser.parse_args()
    from transformers import AutoTokenizer
    args.out.mkdir(parents=True, exist_ok=True)
    vocab = P.load(args.run / "vocab.json")
    windows = Path(json.loads((args.run / "result.json").read_text())["args"]["windows"]).name
    length = 4096 if "4k" in windows else 2048
    tokenizer = AutoTokenizer.from_pretrained(TOKENIZER)
    table = P.lookup(vocab, vocab["unk"])

    # The graded candidate, its calibration and this run must be one model.
    candidate = json.loads((args.grade / "candidate-receipt.json").read_text())
    bound = {"checkpoint": args.run / "params.npz", "vocab": args.run / "vocab.json",
             "calibration_receipt": args.grade / "calibration.json",
             "duration_prior": args.grade / "duration-prior.json"}
    for name, path in bound.items():
        if candidate["inputs"].get(name, {}).get("sha256") != sha256(path):
            raise SystemExit(f"{path} is not the {name} the candidate receipt was frozen with")
    if args.skip_model:
        # The package already in --out must come from this run.
        previous = args.out / "manifest.json"
        if not previous.exists() or json.loads(previous.read_text()).get("provenance", {}).get(
                "params_sha256") != sha256(args.run / "params.npz"):
            raise SystemExit("--skip-model needs an existing package exported from this run")
    else:
        target = args.out / "StructureModel.mlpackage"
        if target.exists():
            shutil.rmtree(target)
        export_model(args.run, args.base, args.out, length)
    counts = tokenizer_files(args.out)

    calibration = json.loads((args.grade / "calibration.json").read_text())
    prior = json.loads((args.grade / "duration-prior.json").read_text())["prior"]
    decoder = calibration["selected"]["config"]
    chapters = json.loads((args.chapters / "metrics.json").read_text())
    prefixes = {kind: [int(table[i]) for i in [tokenizer.bos_token_id]
                       + tokenizer(f"{kind}:", add_special_tokens=False)["input_ids"]]
                for kind in D.TYPES}
    config = {
        "schemaVersion": SCHEMA,
        "window": {"length": length, "overlap": length // 4},
        "vocabulary": {"original_size": vocab["original_size"], "size": vocab["size"],
                       "kept": vocab["kept"], "unk": int(table[vocab["unk"]]),
                       "pad": int(table[tokenizer.pad_token_id]),
                       "eos": int(table[tokenizer.eos_token_id])},
        "types": list(D.TYPES),
        "chapters": {"start_threshold": chapters["threshold"],
                     "tolerance_seconds": CHAPTER_TOLERANCE_SECONDS},
        "titles": {"length": D.TITLE_TOKENS, "prefixes": prefixes},
        "ads": {"logit_clip": CLIP, "decoder": {"mode": "semi_markov", **decoder},
                "duration_prior": prior},
        "time_features": {"schema": "listenarc-time-v1", "count": time_features.COUNT,
                          "digest": "9a87c06b8141725052e1f423a910fbf8dbe3772b3bc4da288cba188e9f754c52"},
    }
    (args.out / "structure-config.json").write_text(json.dumps(config, indent=1) + "\n")
    files = {name: {"path": path, "sha256": swift_resource_sha256(args.out / path)}
             for name, path in (("model", "StructureModel.mlpackage"), ("vocabulary", "vocabulary.json"),
                                ("merges", "merges.bin"), ("configuration", "structure-config.json"))}
    manifest = {
        "schemaVersion": SCHEMA, "runtime": "t5gemma2-structure",
        "artifactID": f"structure-{sha256(args.run / 'params.npz')[:20]}-fp16",
        "files": files,
        "provenance": {"run": args.run.name, "params_sha256": sha256(args.run / "params.npz"),
                       "candidate_receipt_sha256": sha256(args.grade / "candidate-receipt.json"),
                       "decoder": candidate.get("decoder_config", decoder)},
    }
    (args.out / "manifest.json").write_text(json.dumps(manifest, indent=1) + "\n")
    print(json.dumps({"out": str(args.out), **counts,
                      "model_mb": round(sum(f.stat().st_size for f in (args.out / "StructureModel.mlpackage").rglob("*")
                                            if f.is_file()) / 1e6, 1)}))


if __name__ == "__main__":
    main()
