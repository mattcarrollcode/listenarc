# Prepared training corpus

Prepared locally on September 12, 2026. No model has been trained.
`data/training/latest.json` points to the immutable, hashed build directory.

## Contents

| Tier | Train | Validation | Test | Total |
| --- | ---: | ---: | ---: | ---: |
| Exact-timed positive/unlabeled (`ready_pu`) | 92 | 7 | 2 | 101 |
| Browser weak labels, review required (`review_weak`) | 800 | 110 | 50 | 960 |
| Alignment/capture quarantine | 42 | 5 | 7 | 54 |

All 1,115 downloaded episodes are represented. Each JSONL line contains a complete
episode with source/annotation hashes, metadata, eligible SponsorBlock segments,
ordered transcript rows, quality flags, split, and group ID. Original source files
are unchanged. Consumers can build context windows within each episode; never mix
rows from different splits or treat unknown rows as supervised negatives.

Only `ready_pu-train.jsonl` has `training_enabled:true`. Its labels support a
positive/unlabeled formulation, not ordinary binary supervised classification.
Exact cues entirely within a sponsor interval are positive; crossing/outside cues
remain unknown. Coarse starts ten seconds inside both annotation boundaries get
`weak_sponsor`, not gold labels; real cue ends remain null. Browser data remains
disabled for fitting until language/completeness review and an explicit weak-label
training policy approve it. No labels assert that unmarked content is ad-free.

Splits are deterministic connected groups: shared playlist/show, channel, normalized
full transcript, or repeated 24-word sponsor text. There are 37 groups; the largest
contains 632 episodes. This conservative linkage prevents known overlap from leaking
but produces imbalanced splits. Semantic campaign paraphrases can still escape it.
The two exact test episodes are much too few for the target false-positive rate.
Neither validation nor test is fully labeled evaluation gold. Independent complete
ad/non-ad review is still required before reporting recall or false-positive claims.

## Removed entries

The 11 unresolved IDs requested for removal were deleted from `browser_jobs` and
their per-job checkpoints. Their original API rows are excluded from acquisition;
cached SponsorBlock files moved to `data/excluded-unresolved/`. That directory
contains the explicit ID list and a pre-removal SQLite backup. The removal is
recoverable; do not restore the whole old database over newer work.

The original hashed backlog and historical logs remain immutable for provenance.
`browser_exclusions` tombstones prevent snapshot replay from re-adding these IDs.
Active browser count is now 1,014. No downloaded transcript was deleted.

## Reproduce and verify

```sh
ad-detection-model/.venv/bin/python ad-detection-model/prepare_training.py
ad-detection-model/.venv/bin/python ad-detection-model/prepare_training.py --audit
ad-detection-model/.venv/bin/python ad-detection-model/browser_queue.py audit
ad-detection-model/.venv/bin/python ad-detection-model/collect.py audit
ad-detection-model/.venv/bin/python -m unittest discover -s ad-detection-model -p 'test_*.py'
```

The one-time `--remove-unresolved` operation is scoped to the eleven inspected IDs
and is idempotent. Preparation never downloads data, changes source labels, or trains.
The build's `manifest.json` lists every episode; `COMPLETE.json` records shard hashes,
counts, label policy and remaining limitations. Keep source licensing/attribution
with the dataset; preparation does not establish commercial usage permission.
