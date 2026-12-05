"""Write a labeling queue: one request per (episode, prompt variant).

Runs on the Mac, where the corpus is. The queue carries each prompt and the
text-free metadata the TPU-side validator needs.

    python -m structure_labels.prepare pilot runs/structure/pilot
    python -m structure_labels.prepare full runs/structure/full --variant topics --samples 8
"""

import argparse
import hashlib
import json
from pathlib import Path
import random

from structure_labels import DEFAULT_MODEL, TAXONOMY_VERSION
from structure_labels import episodes as E
from structure_labels.prompt import VARIANTS, render
from structure_labels.validate import SCHEMA

PILOT_SIZE = 50
REVIEW_SIZE = 10
PILOT_SEED = 20261204


def _tokenizer(model: str):
    try:
        from huggingface_hub import hf_hub_download
        from tokenizers import Tokenizer
        return Tokenizer.from_file(hf_hub_download(model, "tokenizer.json"))
    except Exception as error:  # fall back to an estimate rather than stop
        print(f"tokenizer unavailable ({error}); estimating tokens from characters")
        return None


def _count(tokenizer, text: str) -> int:
    return len(tokenizer.encode(text).ids) if tokenizer else int(len(text) / 3.2)


def pilot_ids(cat, publisher: set[str]) -> tuple[list[str], list[str]]:
    """50 training-role episodes spread over durations, plus publisher-chaptered ones.

    The first ten of the 50, also spread over durations, are the ones you review.
    """
    eligible = [e for e, r in cat.roles.items() if r == "train" and cat.eligibility(e)["eligible"]]
    eligible.sort(key=lambda e: (cat.rows[e]["duration_seconds"], e))
    rng = random.Random(PILOT_SEED)
    bands = [eligible[i::PILOT_SIZE] for i in range(PILOT_SIZE)]
    by_length = sorted((rng.choice(band) for band in bands if band),
                       key=lambda e: cat.rows[e]["duration_seconds"])
    review = by_length[::len(by_length) // REVIEW_SIZE][:REVIEW_SIZE]
    rest = [e for e in by_length if e not in review]
    extra = sorted(e for e in publisher if e in cat.rows and e not in by_length
                   and cat.eligibility(e)["eligible"])
    return review + rest + extra, review


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("set", choices=["pilot", "full"])
    parser.add_argument("run", type=Path)
    parser.add_argument("--data", type=Path, default=Path("data"))
    parser.add_argument("--variant", action="append", choices=VARIANTS)
    parser.add_argument("--samples", type=int, default=None, help="sampled answers per request")
    parser.add_argument("--model", default=DEFAULT_MODEL)
    # The server's context (session.py --max-model-len, 73,728) must hold the
    # prompt, the chat template (under 1K) and a 4,096-token answer.
    parser.add_argument("--max-tokens", type=int, default=73_728 - 4_096 - 1_024,
                        help="leave out episodes whose prompt is longer than this")
    args = parser.parse_args()

    variants = args.variant or (list(VARIANTS) if args.set == "pilot" else ["topics"])
    samples = args.samples or (4 if args.set == "pilot" else 8)
    cat = E.catalog(args.data)
    publisher_path = Path("runs/structure/publisher-chapters.json")
    publisher = set(json.loads(publisher_path.read_text())["episodes"]) if publisher_path.exists() else set()
    if args.set == "pilot":
        ids, review = pilot_ids(cat, publisher)
    else:
        ids = sorted(e for e in cat.rows if cat.eligibility(e)["eligible"])
        review = []

    tokenizer = _tokenizer(args.model)
    args.run.mkdir(parents=True, exist_ok=True)
    rows, skipped, lengths = [], [], []
    for eid in ids:
        ep = E.load(cat, eid)
        for variant in variants:
            prompt = render(ep, variant)
            tokens = _count(tokenizer, prompt)
            if tokens > args.max_tokens:
                skipped.append({"episode_id": eid, "variant": variant, "tokens": tokens})
                continue
            lengths.append(tokens)
            rows.append({"request_id": f"{eid}|{variant}", "episode_id": eid, "variant": variant,
                         "samples": samples, "prompt_tokens": tokens, "meta": E.meta(ep),
                         "prompt": prompt})
    # Longest first, so the server's batch fills early and the tail is short.
    rows.sort(key=lambda r: -r["prompt_tokens"])
    with (args.run / "queue.jsonl").open("w") as out:
        for row in rows:
            out.write(json.dumps(row) + "\n")
    digest = hashlib.sha256((args.run / "queue.jsonl").read_bytes()).hexdigest()
    lengths.sort()
    job = {"set": args.set, "model": args.model, "taxonomy": TAXONOMY_VERSION,
           "variants": variants, "samples": samples, "schema": SCHEMA,
           "episodes": len(ids), "requests": len(rows), "review": review,
           "publisher_episodes": sorted(e for e in ids if e in publisher),
           "skipped_too_long": skipped, "queue_sha256": digest,
           "prompt_tokens": {"total": sum(lengths), "max": lengths[-1] if lengths else 0,
                             "median": lengths[len(lengths) // 2] if lengths else 0}}
    (args.run / "job.json").write_text(json.dumps(job, indent=1))
    print(f"{len(rows)} requests for {len(ids)} episodes ({len(skipped)} too long); "
          f"prompt tokens total {job['prompt_tokens']['total']:,}, "
          f"median {job['prompt_tokens']['median']:,}, max {job['prompt_tokens']['max']:,} -> {args.run}")


if __name__ == "__main__":
    main()
