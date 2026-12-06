"""Tokenize ``structure-corpus-v1`` into training windows, one ``.npz`` per episode.

Also counts every token id the windows and titles use, which the vocabulary
pruning reads (``tokens.json``).
"""

import argparse
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
import json
from pathlib import Path

import numpy as np

from structure_model import data as D

_STATE = {}


def _init(data_root: str, tokenizer: str, length: int, overlap: int):
    from transformers import AutoTokenizer
    from text_ads.data import Catalog
    _STATE["catalog"] = Catalog(Path(data_root))
    _STATE["tokenizer"] = AutoTokenizer.from_pretrained(tokenizer)
    _STATE["shape"] = {"max_length": length, "overlap": overlap}


def _one(job):
    doc, out = job
    windows = D.episode_windows(_STATE["catalog"], doc, _STATE["tokenizer"], **_STATE["shape"])
    batch = D.stack(windows)
    np.savez_compressed(out, **batch)
    counts = Counter(batch["input_ids"][batch["attention_mask"] > 0].tolist())
    counts.update(batch["title_targets"][batch["title_scored"] > 0].tolist())
    counts.update(batch["title_inputs"][batch["title_scored"] > 0].tolist())
    return doc["episode_id"], len(windows), counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--data", type=Path, default=Path("data"))
    parser.add_argument("--corpus", type=Path, default=Path("data/structure-corpus-v1"))
    parser.add_argument("--tokenizer", required=True)
    parser.add_argument("--limit", type=int, default=0, help="episodes per set, for smoke runs")
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--length", type=int, default=2048, help="window tokens")
    parser.add_argument("--overlap", type=int, default=512)
    args = parser.parse_args()
    docs = D.corpus_docs(args.corpus)
    if args.limit:
        sets = D.split(docs)
        docs = [d for v in sets.values() for d in v[:args.limit]]
    args.out.mkdir(parents=True, exist_ok=True)
    jobs = [(d, args.out / f"{d['episode_id']}.npz") for d in docs
            if not (args.out / f"{d['episode_id']}.npz").exists()]
    total, windows = Counter(), {}
    with ProcessPoolExecutor(args.workers, initializer=_init,
                             initargs=(str(args.data), args.tokenizer, args.length, args.overlap)) as pool:
        for i, (episode_id, n, counts) in enumerate(pool.map(_one, jobs, chunksize=4)):
            total.update(counts)
            windows[episode_id] = n
            if i % 50 == 0:
                print(f"{i + 1}/{len(jobs)} episodes", flush=True)
    tokens_path = args.out / "tokens.json"
    if tokens_path.exists():
        previous = json.loads(tokens_path.read_text())
        total.update({int(k): v for k, v in previous["counts"].items()})
        windows = {**previous["windows"], **windows}
    tokens_path.write_text(json.dumps({"tokenizer": args.tokenizer, "length": args.length, "windows": windows,
                                       "counts": {str(k): v for k, v in total.items()}}))
    print(f"{len(windows)} episodes, {sum(windows.values())} windows, "
          f"{len(total)} distinct tokens -> {args.out}")


if __name__ == "__main__":
    main()
