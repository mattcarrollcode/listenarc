# Structure model: labeling, training, grading

Everything behind the app's on-device **structure model**: one T5Gemma 2
270M-270M model that splits an episode into typed, titled chapters, with ads
as one chapter type. Gemma 4 labels the chapters (`structure_labels`), JAX
fine-tunes the model on Cloud TPU (`structure_model`), and the result is
exported to Core ML and graded on human32 through both the Python and the
app's Swift path. How it works and why: [docs/structure-model.md](../docs/structure-model.md);
the grade of record: [`results/structure-v1/`](results/structure-v1/). Data
and grading rules are in the [training spec](../docs/ad-model/training-spec.md).

## Layout

| Path | What it is |
| --- | --- |
| `corpus.py` | Standard-library corpus validator (the input boundary). |
| `structure_labels/` | Chapter labeling with Gemma 4 on vLLM TPU (below). |
| `structure_model/` | Windows, vocabulary pruning, the JAX model and sweep, TPU sessions, Core ML export, chapter and human32 grading, app packaging. |
| `text_ads/` | Shared corpus, window, timing, decoding and human32 grading code. The grader's ModernBERT path (`model`, `predict`, `package`) stays so frozen receipts still verify. |
| `data/text-corpus-v1/` | 1,000 transcript/annotation pairs from 399 shows. |
| `data/human32/` | 32 manually reviewed benchmark episodes. Graded once, **never** used for fitting. |
| `data/structure-corpus-v1/` | Typed chapter labels over the v1 episodes (Gemma 4 votes plus corpus ads); labels only. |
| `corpus-backups/` | Label archives (structure labels, human32 reviews); the transcript archives are private and git-ignored ([README](corpus-backups/README.md)). |
| `results/` | Committed receipts: `structure-v1/` for the shipped model; `timing-v1*/` for the retired ModernBERT model. |
| `runs/` | Ignored working output: labeling runs, window caches, the sweep, evaluations. |

## Setup and tests

One environment, for model work and for `scripts/verify.sh`:

```sh
uv venv --seed --python 3.12 .venv
uv pip install --python .venv/bin/python -r requirements.txt -r ../scripts/requirements-test.txt
python3 corpus.py                                    # validate the corpus (standard library only)
.venv/bin/python -B -m unittest discover -s tests    # tests
```

`requirements.lock` is the exact environment. TPU and GPU VMs install
`structure_model/requirements-tpu.txt` or `requirements-gpu.txt` instead.

## Train, export, grade

Run from this directory. The TPU sessions run in your own Google Cloud
project (`LISTENARC_GCP_PROJECT`, `LISTENARC_GCP_BUCKET`) and leave nothing
billable behind, like the labeling sessions below.

```sh
.venv/bin/python -m structure_model.cache runs/structure-model/windows-t5g2      # tokenized windows, token counts
.venv/bin/python -m structure_model.base runs/structure-model/base \
    --windows runs/structure-model/windows-t5g2                                  # pruned T5Gemma 2 base
.venv/bin/python -m structure_model.train --model tiny ...                       # CPU development and proof controls
.venv/bin/python -m structure_model.session runs/structure-model/sweep-1 \
    --base runs/structure-model/base --windows ... --windows-4k ...             # the sweep on a TPU VM
.venv/bin/python -m structure_model.chapters RUN --base BASE --out OUT          # chapter metrics (reporting only)
.venv/bin/python -m structure_model.grade freeze RUN --base BASE --out OUT      # human32 ads, Python path:
.venv/bin/python -m structure_model.grade evaluate OUT                          #   freeze first, then grade once
.venv/bin/python -m structure_model.package RUN --base BASE --grade GRADE \
    --chapters CHAPTERS --out ../app/ListenArc/Resources/StructureModel         # Core ML package for the app
.venv/bin/python -m structure_model.fixtures RUN --base BASE --package PACKAGE \
    --swift-out FIXTURE.json --harness-out DIR                                   # Swift parity fixtures
.venv/bin/python -m structure_model.swift_grade inputs human32 DIR             # then the Swift path:
.venv/bin/python -m structure_model.swift_grade freeze DIR --source RECEIPT \
    --parity DEV/parity.json --out OUT                                           #   run StructureHarnessTests,
.venv/bin/python -m structure_model.swift_grade evaluate OUT                    #   freeze, grade once
```

Every module with a `main` prints its options with `--help`. After a new
export, publish the model's large files as described in
[docs/release.md](../docs/release.md) ("A new model").

## Chapter labels (`structure_labels`)

Gemma 4 labels typed, titled chapters around the corpus's locked ads, for the
[episode-structure model](../docs/plans/archive/EPISODE-STRUCTURE-MODEL.md). It runs on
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

## Retired: ModernBERT

The timed ModernBERT ad model (`timing-v1`) shipped until December 2026. Its
training, campaign, export and RunPod tooling is at the git tag
`archive/modernbert-training`; its receipts stay in `results/timing-v1*/`, and
the [training spec](../docs/ad-model/training-spec.md) records how it was
trained and graded.
