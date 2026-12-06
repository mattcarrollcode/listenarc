# Preserved text corpus — September 24, 2026

These archives contain exactly the preserved 1,000 transcript/final-label pairs,
their original paired reviews and ASR provenance, and the 32 user-reviewed test
episodes with byte-identical manual reviews and original transcripts. They contain
no trained weights, old trainers, SponsorBlock examples or additional training data.
Collection-history metadata is not training input enumeration.

The corpus archive is split into five ordered pieces (each <=90MiB). Verify from
this directory: `shasum -a 256 -c SHA256SUMS`.
Combined gzip SHA-256:
`779c7daccf9916d5a7c9838d895432c4aea1971ed3665bd5f4d22a81c7ef7338`.

## Restore without overwriting existing data

From repository root, restore into a fresh temporary directory:

```sh
restore_dir=$(mktemp -d /private/tmp/listenarc-corpus-restore.XXXXXX)
cat ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-aa \
    ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-ab \
    ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-ac \
    ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-ad \
    ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-ae \
    | tar -xzf - -C "$restore_dir"
tar -xzf ad-detection-model/corpus-backups/human32-text.tar.gz -C "$restore_dir"
python3 ad-detection-model/corpus.py --root "$restore_dir"
```

After validation, move the two directories into `ad-detection-model/data/` only
when those targets do not exist. Do not overlay an existing package. Reference
audio is intentionally excluded: the text-only benchmark is fully restorable
without it. Missing reference audio produces warnings; wrong bytes fail validation
when present. Original 32 benchmark audio remains preserved locally, outside
training inputs. The original 1,000 training audio files were already deleted.

## Independent manifest pins

| Manifest | SHA-256 |
| --- | --- |
| text-corpus-v1/manifest.json | `316df8b2be0fcb6ce37428ceadf2e499503fde53d86d712292b09aef92e1b0d2` |
| human32/manifest.json | `749c97c724052d49bf441c492afc2dc2340c52ec1a47b5f313eacf1301305acc` |
| Original human32 manifest | `79c8145fd552d7f7e91bd0be73fa3d3a2e2acd350c943c634491deaea4dfa012` |

Known source limitations: seven language-quality flags,29 finals without historical
hash bindings, one mismatched historical primary-review binding. None was silently
corrected. The original manual reviews are the authority despite retired gold-gate
metadata. See the training plan for eligibility and benchmark isolation.

The prior commit `b3fc3d4` retains historical tracked backups; current local retired
experiments were moved to `/private/tmp/listenarc-retired-training-20260924/`.
Temporary quarantine is recoverable now, not a durable backup. These corpus
archives are the durable repository artifacts once committed; no commit or remote
upload has been performed by this cleanup.

## structure-corpus-v1 — December 6, 2026

`structure-corpus-v1.tar.gz` holds the typed chapter labels built by
`python -m structure_labels.corpus` from the full Gemma 4 labeling run (see
[the run report](../../docs/ad-model/2026-12-05-structure-labeling-run.md)).
It is labels only; transcripts stay in `text-corpus-v1`, whose inventory
hash its manifest pins. Restore it into `ad-detection-model/data/` the same
way, only when `data/structure-corpus-v1` does not exist.

| Manifest | SHA-256 |
| --- | --- |
| structure-corpus-v1/manifest.json | `88febfe7616e2d3d8e44b5f2adfd916c9cd43ae6114d28adf50ab613fabab554` |
