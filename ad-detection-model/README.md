# Ad detection model

Training, grading and export for ListenArc's ad detector: a **timed
ModernBERT-base** model that reads the transcript plus each word's position in
the episode (`text_ads/time_features.py`), because ads cluster at the start, the
end and at regular breaks. A text-only model is trained once per campaign as an
ablation only.

The shipped model is from the `timing-v1` campaign (seed 20260926, epoch 5,
lowest development false-skip rate) and runs in every build. It meets the
release gates, which were set just below its human32 grade on September 30
(see the [training spec](../docs/ad-model/training-spec.md)). Results and receipts are in [`results/`](results/); open work is in
[docs/plans/AD-MODEL-NEXT.md](../docs/plans/AD-MODEL-NEXT.md). Data and grading rules are
in the [training spec](../docs/ad-model/training-spec.md).

## Layout

| Path | What it is |
| --- | --- |
| `corpus.py` | Standard-library corpus validator (the input boundary). |
| `text_ads/` | The only training implementation (see below). |
| `data/text-corpus-v1/` | 1,000 transcript/annotation pairs from 399 shows. |
| `data/human32/` | 32 manually reviewed benchmark episodes. Graded once, **never** used for fitting. |
| `data/structure-corpus-v1/` | Typed chapter labels over the v1 episodes (Gemma 4 votes plus corpus ads); labels only. |
| `corpus-backups/` | Label archives (structure labels, human32 reviews); the transcript archives are private and git-ignored ([README](corpus-backups/README.md)). |
| `results/` | Returned campaign receipts, metrics and the final grade. Checkpoints stay local (committed ones: tag `archive/model-checkpoints`). |
| `runs/` | Ignored working output: campaigns, window caches, smoke runs. |
| `scripts/` | Runpod helpers: `runpod-availability.py`, `setup-runpod.sh`, `train-runpod.sh`. |

## Setup and tests

```sh
python3 corpus.py                                    # validate the corpus (standard library only)
.venv/bin/python -B -m unittest discover -s tests    # tests (pinned env: numpy, torch, transformers)
```

Full training needs Python 3.12 with `requirements.lock` and the cached
`answerdotai/ModernBERT-base` revision pinned in `text_ads/__init__.py`. Run
commands from this directory with `HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1`.

## Train, finalize, grade

```sh
.venv/bin/python -m text_ads.campaign runs/timing-v1 --stage A   # timed + text ablation, then the gate
.venv/bin/python -m text_ads.campaign runs/timing-v1 --stage B   # only after a passed (or overridden) gate
.venv/bin/python -m text_ads.devreport runs/timing-v1            # development report; never reads human32
.venv/bin/python -m text_ads.finalize runs/timing-v1             # Core ML export, freeze, grade, stage candidate
```

- **Stage A** trains the timed baseline and the text ablation (seed 20260924,
  lr 1e-5) and writes `stage-a-gate.json`. An override is recorded in
  `stage-a-override.json` and travels with every result.
- **Stage B** trains timed at lr 2e-5, then the better rate at seeds 20260925
  and 20260926.
- Runs resume from identity-checked checkpoints. Each campaign shares one
  tokenized window cache plus its split audit and label counts.
- The finalizer exports FP32 Core ML, freezes all 32 predictions before
  opening any review, and stages an **unqualified** candidate.
- The app ships an FP16 export for the Neural Engine. FP16 misses FP32's logit
  tolerance, so `text_ads.compare_precision` decodes both on the development
  roles and `package --fp16-comparison` requires the FP16 spans to be no worse.

On a GPU Pod the same campaign runs through `scripts/train-runpod.sh`. The Pod
receives a `git archive` bundle, never a clone, and the Linux setup excludes
Core ML. The history of that run is in the archived Pod plans
([docs/plans/archive/](../docs/plans/archive/)).

## Modules

| Module | Role |
| --- | --- |
| `data`, `splits`, `windows`, `time_features` | Catalog, frozen roles and leakage audit, token windows, timing features. |
| `model`, `train`, `window_cache`, `selection`, `runtime` | Model heads, training loop, cached windows, checkpoint selection metrics, device helpers. |
| `campaign` | Stage A/B orchestration and the gate. |
| `predict`, `decode`, `calibrate` | Dense logits, semi-Markov decoder, development-only calibration. |
| `export_coreml`, `package`, `finalize` | Core ML export, content-addressed candidate staging, end-to-end finalize. |
| `compare_precision` | FP16 vs FP32 export on development roles, decoded with the frozen decoder. |
| `evaluate`, `grade` | Frozen interval grading of human32 (PyTorch path and `shipping-run` for the app path). |
| `devreport` | Seed spread, timed vs text, timing-absent and strata report. |
| `diagnostic` | Untrained timed model for Core ML interface and Swift parity checks. |
| `proof` | Overfit and shuffled-label controls for the training stack. |
| `bundle`, `runpod` | Pod source bundle; Pod preflight, benchmark and return export. |

Every module with a `main` prints its options with `--help`.

## Chapter labels (`structure_labels`)

Gemma 4 labels typed, titled chapters around the corpus's locked ads, for the
[episode-structure model](../docs/plans/EPISODE-STRUCTURE-MODEL.md). It runs on
a queued TPU VM (spot or on-demand) with vLLM. The VM deletes itself once
every request has an answer in the bucket. If something fails first, it is
kept so the failure can be fixed on it (`sudo bash /tmp/label-job/run.sh`
reruns the queue there and deletes the VM when it succeeds).

The bucket exists only during a run. When no VM is kept, `session` copies it
to `RUN/bucket`, checks the hashes, deletes it and confirms nothing billable is
left in the project; after fixing a kept VM, `session RUN --cleanup` does that.
The sessions run in your own Google Cloud project: set
`LISTENARC_GCP_PROJECT` and `LISTENARC_GCP_BUCKET` (`gs://…`, created and
deleted per run) first.

```sh
.venv/bin/python -m structure_labels.publisher                              # publisher chapters, a free check
.venv/bin/python -m structure_labels.prepare pilot runs/structure/pilot     # queue: 3 prompt variants x 60 episodes
.venv/bin/python -m structure_labels.session runs/structure/pilot           # label on TPU, download results
.venv/bin/python -m structure_labels.collect runs/structure/pilot           # vote, records, report
.venv/bin/python -m structure_labels.review runs/structure/pilot            # review.html for the 10 review episodes
.venv/bin/python -m structure_labels.corpus                                 # data/structure-corpus-v1 from runs/structure/full
```

`serve_client --fake` labels a queue without a server, for dry runs.
`validate`, `prompt` and `serve_client` use the standard library only because
they are shipped to the VM.

## Data rules

- The annotation role in `data/human32/`, never machine labels in
  `source_record`, is test truth. Human32 is historically exposed, so it is not
  a pristine holdout.
- The 32 reviews lack creative IDs, dynamic-insertion flags and multi-ad-break
  groupings. The evaluator reports these coverage gaps, never infers them, and
  does not let them gate a model.
- Each package has a `SHA256SUMS.json` inventory, and original labels are
  byte-preserved. Use manifest roles and `provenance/file-map.json`, never
  `provenance/original-episodes.jsonl`, to enumerate inputs.
- Seven transcripts carry language-quality flags and 29 finals lack historical
  hash bindings; the split audit defines eligibility.

The September 24 retirement of the earlier collectors and models is recorded in
[docs/ad-model/2026-09-24-retirement.md](../docs/ad-model/2026-09-24-retirement.md).
