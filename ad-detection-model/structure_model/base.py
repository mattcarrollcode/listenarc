"""Write the pruned T5Gemma 2 base model to a directory: ``params.npz``
(text weights, vocabulary pruned, bf16), ``config.json`` and ``vocab.json``.

    python -m structure_model.base runs/structure-model/base \
        --windows runs/structure-model/windows-t5g2

TPU VMs train from this directory, so they need no Hugging Face access (the
checkpoint is gated) and no tokenizer.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

from structure_model import model as M
from structure_model import prune as P


def vocabulary(windows: Path) -> dict:
    from transformers import AutoTokenizer
    tokens = json.loads((windows / "tokens.json").read_text())
    tokenizer = AutoTokenizer.from_pretrained(tokens["tokenizer"])
    specials = [tokenizer.pad_token_id, tokenizer.eos_token_id, tokenizer.bos_token_id,
                tokenizer.unk_token_id]
    vocab = P.build({int(k): v for k, v in tokens["counts"].items()}, specials, len(tokenizer))
    vocab["unk"] = tokenizer.unk_token_id
    return vocab


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--windows", type=Path, required=True)
    parser.add_argument("--model", default="google/t5gemma-2-270m-270m")
    args = parser.parse_args()
    from structure_model.train import pretrained
    args.out.mkdir(parents=True, exist_ok=True)
    vocab = vocabulary(args.windows)
    cfg, params = pretrained(args.model, vocab)
    M.save_params(args.out / "params.npz", params)
    (args.out / "config.json").write_text(json.dumps(cfg.to_dict(), indent=1))
    P.save(vocab, args.out / "vocab.json")
    print(f"{len(params)} tensors, vocab {vocab['size']} -> {args.out}")


if __name__ == "__main__":
    main()
