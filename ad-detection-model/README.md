# Text-only ModernBERT reset

The preserved inputs are **1,000 transcript/final-annotation pairs from 399 shows**
and **32 manually reviewed benchmark episodes**. The old collectors, SponsorBlock
pipeline, NextGen/POC trainers, recipes and weights are retired. The new
`text_ads` package is the only active training implementation. Its small smoke
checkpoint is an integration test, **not** a qualified or released ad model.

The sole implementation specification is [the training plan](../plans/AD-DETECTION-MODERNBERT-TRAINING.md).

For **Runpod A100**, follow the detailed [ready-to-run cloud handoff](../plans/AD-DETECTION-MODERNBERT-RUNPOD.md).
It includes clone/setup commands, automatic restoration of tracked corpus archives,
CUDA BF16 pilot and smoke, the full resumable campaign, and returning weights to
the Mac. Linux setup deliberately excludes Core ML. No A100 run has been performed
during local preparation; its pilot is required before the full paid run.

## Validate

```sh
python3 ad-detection-model/corpus.py
python3 -m unittest discover -s ad-detection-model/tests
```

The corpus validator and basic tests use Python's standard library. Full training
requires the pinned `requirements.lock` environment. Corrupt/missing required
inputs fail; historical provenance warnings are reported separately.

## Train, freeze and grade

Run from this directory with the pinned Python 3.12 environment and the exact
cached `answerdotai/ModernBERT-base` revision in `text_ads/__init__.py`:

```sh
HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 .venv/bin/python -m text_ads.campaign runs/full-v1
.venv/bin/python -m text_ads.finalize runs/full-v1
```

The campaign predeclares two learning rates at seed 20260924, then repeats the
selected rate at seeds 20260925 and 20260926. It resumes interrupted runs from
identity-checked checkpoints. The finalizer requires a completed campaign;
it exports the selected checkpoint as FP32 Core ML, freezes and grades all 32,
and stages only an **unqualified** candidate. Grade reads the 32 manual
annotations only after freezing all 32 predictions. A PyTorch grade is not the
final Core ML/iPhone shipping-path grade. The app will use a qualified
ModernBERT artifact when one is available and otherwise reports/falls back to its
existing lexical detector; no smoke checkpoint is activated for users.
FP32 is deliberate: the 2,048-token FP16 conversion smoke exceeded the plan's
mean-logit-error tolerance (0.0105 versus 0.005), while FP32 passed.

On the local M1 Pro, the full first-seed receipt counts 12,903 windows per epoch.
The local campaign is **stopped at the user's request**, including its restart
and keep-awake jobs. Its partial files remain under `runs/full-v1`; no checkpoint
was available when stopped. Use a fresh `runs/runpod-a100-v1` CUDA campaign, not
the stopped Mac run's directory. Do not treat a partial run as a completed model.

The 32 manual reviews currently contain 150 ads and four ad-free episodes, but
lack explicit creative IDs, DAI flags, and multi-ad break groupings. The preserved
release coverage gates therefore cannot pass on those reviews, regardless of
numeric ad-span performance. The evaluator reports these as blockers; it does not
infer them from text or waive the requirements.

## Authoritative inputs

- `data/text-corpus-v1/manifest.json`: exactly 1,000 normalized Apple transcripts,
  final word-span labels, paired reviews and ASR/deletion provenance.
- `data/human32/manifest.json`: your 32 manual reviews and matching transcripts.
  The `annotation` role, never machine labels in `source_record`, is test truth.
- Each package has a `SHA256SUMS.json` inventory; original labels are byte-preserved.
- `corpus-backups/`: restorable text archives split below GitHub's per-file limit.

Human32 is prohibited for training/calibration. No second human reviewer is required.
Original metadata remains unchanged. This historically exposed benchmark is not a
pristine holdout. Original benchmark audio is retained locally in
`data/human32/reference-audio/` for provenance only, not model input, and is excluded
from text archives. The 1,000 training audio files were already deleted after ASR.

Seven transcripts have language-quality flags; 29 finals lack historical hash
bindings and one primary-review binding disagrees. Preserve these facts: the plan
defines eligibility, not a claim that all 1,000 pairs are ready for fitting.

`provenance/original-episodes.jsonl` includes extra collection-history rows; never
use it to enumerate inputs. Raw ASR outputs are provenance, not additional examples.
Original receipt paths are historical; use manifest roles and
`provenance/file-map.json` for preserved locations.

Derived training outputs belong under ignored `runs/`. Do not resurrect old label
promotion queues, audio prerequisites, browser workers or model recipes.
