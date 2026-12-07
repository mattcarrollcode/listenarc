# Corpus archives

ListenArc's training data are word-timed transcripts of other people's
podcasts. The transcripts are not ours to publish, so this folder tracks only
labels; the transcript archives stay on the maintainer's machine (git-ignored)
and in the project's private archive.

| Archive | Tracked | What it holds |
| --- | --- | --- |
| `structure-corpus-v1.tar.gz` | yes | Typed chapter labels for the structure model (below). |
| `human32-labels.tar.gz` | yes | The 32-episode human32 benchmark without transcripts or audio: its manifest (feed URL, episode GUID, duration and audio SHA-256 per episode), the manual ad reviews and the review package. |
| `text-corpus-v1.tar.gz.part-a[a–e]` | no | The 1,000 training transcripts with their ad labels. |
| `human32-text.tar.gz` | no | human32's transcripts and source records. |

Verify the tracked archives from this directory: `shasum -a 256 -c SHA256SUMS`.

**human32 is a frozen grade.** It is graded once per model and never used for
fitting, calibration or selection, by anyone. Publishing its labels does not
change that rule.

To rebuild a transcript corpus without the private archives, fetch each
episode's audio from the feed in the manifest, check its SHA-256, and
transcribe it with the same on-device recognizer; `corpus.py` validates the
result. Transcripts made with a different recognizer will not match the
pinned transcript hashes.

## Private transcript archives (maintainer only)

Preserved September 24, 2026: exactly the 1,000 transcript/final-label pairs,
their paired reviews and ASR provenance, and the 32 human32 episodes with
byte-identical manual reviews and original transcripts. No weights, old
trainers, SponsorBlock examples or other training data. The corpus is split
into five ordered pieces (each ≤ 90 MiB).

| File | SHA-256 |
| --- | --- |
| `human32-text.tar.gz` | `d993f54d69a9070c684f38b94c00409f6595eb3ec46b7867e85c288d1f674a56` |
| `text-corpus-v1.tar.gz.part-aa` | `40b51b0748ffa7b68fb6cdb26b49eff9f8a56acf329a7823bd79defda6af81dd` |
| `text-corpus-v1.tar.gz.part-ab` | `bedf1358fb0fea610b788776e88825a6f4259e2b77cb639e2317f98f1de42699` |
| `text-corpus-v1.tar.gz.part-ac` | `3b5335c7396269a9a4166025aa1a731b5fb1f254df7a7ce4957272cae1ac712b` |
| `text-corpus-v1.tar.gz.part-ad` | `efc1db036f506de48c81e5a47af0a946c11a1f6a4ebb5fcd04e451abda35a893` |
| `text-corpus-v1.tar.gz.part-ae` | `0a139a4e442d2a7f359349b1bde68aed027d50432cec6ce06812fcee2bd76439` |
| combined `text-corpus-v1.tar.gz` | `779c7daccf9916d5a7c9838d895432c4aea1971ed3665bd5f4d22a81c7ef7338` |

Restore into a fresh temporary directory, never over existing data:

```sh
restore_dir=$(mktemp -d /private/tmp/listenarc-corpus-restore.XXXXXX)
cat ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-a? \
    | tar -xzf - -C "$restore_dir"
tar -xzf ad-detection-model/corpus-backups/human32-text.tar.gz -C "$restore_dir"
python3 ad-detection-model/corpus.py --root "$restore_dir"
```

After validation, move the two directories into `ad-detection-model/data/` only
when those targets do not exist. Reference audio is excluded: missing audio
produces warnings; wrong bytes fail validation when present.

| Manifest | SHA-256 |
| --- | --- |
| text-corpus-v1/manifest.json | `316df8b2be0fcb6ce37428ceadf2e499503fde53d86d712292b09aef92e1b0d2` |
| human32/manifest.json | `749c97c724052d49bf441c492afc2dc2340c52ec1a47b5f313eacf1301305acc` |
| Original human32 manifest | `79c8145fd552d7f7e91bd0be73fa3d3a2e2acd350c943c634491deaea4dfa012` |

Known source limitations: seven language-quality flags, 29 finals without
historical hash bindings, one mismatched historical primary-review binding.
None was silently corrected; the original manual reviews are the authority.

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
