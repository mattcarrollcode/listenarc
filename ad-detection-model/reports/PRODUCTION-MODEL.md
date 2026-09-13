# Existing-data model delivery

Date: 2026-09-13. Trained, integrated locally, and bundled-model simulator checks passed.
No additional podcast/SponsorBlock data was downloaded. Nothing was uploaded or
published to TestFlight, the App Store, or a remote Git repository.

## Delivered architecture

Release: `v6-episode-pu-20260912-none-p0.05-s17-fp16-39ecc4308b5a`.
Checkpoint SHA-256: `573015e1e2500370c05cdae6d62565cd068744058c14b542bd70bec9c8b436e1`.

A frozen, pinned BERT-base encoder produces text embeddings from overlapping
512-token windows (stride 384). A trained four-layer, 256-wide episode transformer
uses surrounding transcript context to classify rows. Long transcripts use overlapping
1,024-row blocks plus 256 whole-episode summaries; every token and row is covered.
This first delivery trains the classification/context heads, **not** all BERT weights.

The winning candidate ignores wall-clock/percentage features. The percentage-aware
candidate was trained and compared, but did not improve the validation selection
metric. Sequence order remains available. Richer timestamp features, repeated-seed
experiments, end-to-end fine-tuning and second-pass refinement remain follow-up work.

The app bundles the FP16 encoder (~209 MiB) and FP32 episode head (~13 MiB), with
matching vocabulary, configuration and engine threshold. Both models run CPU-only
for background compatibility. No new telemetry is introduced; inference diagnostics
use the existing opt-in local logger. Cancellation and invalid/nonfinite-output checks
are included. Imported developer releases still override the bundle.

## Data and training

Prepared build: `078c80e601d93254c0d04f889959ae25183695922daa064dda87aa650ab000c1`.
Used 1,061 episodes: 892 training, 117 validation, 52 test. The 54 quarantined
captures remain excluded. Existing group splits and the 11 unresolved-video
tombstones are preserved. Foundation weights were downloaded once; all corpus
processing and fitting were local.

There are 101 exact-timed episodes and 960 weak browser captures. Unmarked text
remains unlabeled, not a verified negative. Browser positives require an interior
annotation margin and receive lower loss weight; missing cue ends are not invented.
Training uses nonnegative positive/unlabeled risk with an assumed 5% prior, AdamW,
gradient accumulation and early stopping. The selected run completed seven epochs,
retaining its best checkpoint from epoch five. Checkpointing preserves optimizer,
episode order and random state for resumption.

## Results and what they mean

Architecture and raw threshold were chosen using validation only. The selected
checkpoint was then evaluated once on the held-out test set, without retuning.

| Candidate | Validation annotation F1 proxy | Annotated-row recall | Unknown-row flag rate |
| --- | ---: | ---: | ---: |
| Local text | 0.3158 | 45.70% | 3.47% |
| Whole-episode context (selected) | 0.4188 | 49.57% | 2.11% |
| Context + episode percentage | 0.4138 | 50.11% | 2.23% |

At the selected raw threshold of 0.95, held-out results are **72.84% annotated-row
recall**, **1.02% unknown-row flag rate**, and annotation F1 proxy **0.6906** across
52 episodes / 25,219 rows. The exact-timed slice contains only two episodes and has
47.92% annotated-row recall; the much larger weak slice has 74.80%.

These are incomplete-label, row-level proxies—not ad-time recall, real-world
precision, or a measured false-positive rate. Unknown rows may contain unannotated
ads. The data cannot establish the 95% recall / 0.1% legitimate-content-skipped
targets. The scores use a development-only monotonic PU calibration, dependent on
an unverified prior; they are not gold-calibrated probabilities. The app retains
`experimental: true` and `gatePassed: false` to avoid claiming that certification.

V3 macOS baseline replay produced nonfinite outputs, so no valid V3 accuracy
comparison is claimed. This does not establish that V3 fails on a physical iPhone.

## Export and integration verification

The installer rejects random/smoke weights, mismatched hashes, missing companion
models, failed export parity and evaluations for a different checkpoint.

Actual app Swift inference was compared with Python on two training-only fixtures:

| Rows | Maximum probability difference | Mean difference | Mac CPU inference |
| ---: | ---: | ---: | ---: |
| 783 | 0.03615 | 0.000825 | 1.09 s |
| 5,240 | 0.03079 | 0.000431 | 7.34 s |

Tokenizer outputs match exactly. Exported context-head component error is below
0.00008 on tested shapes through 2,048 rows. These timings exclude model loading
and are Mac measurements, **not an iPhone benchmark**. FP16 passed; lossy 6-bit
encoder compression was rejected because its embedding error was too large.

Checks already passed: 63 Python tests, 11 browser-tool tests, three shared Swift
engine tests, and whitespace/diff checks. Bundled-model simulator tests passed:
23 executed, 22 passed, one retained V3-only parity test skipped, zero failures.
The new model's Torch-reference parity and text-dependence tests both passed.
The full app simulator suite also passed: 210 executed, 209 passed, one V3-only
skip, zero failures. An initial simulator preflight launch error required a retry;
two old-model-specific policy assertions were updated to test the active policy
contract. Final log: `/private/tmp/listenarc-full-app-tests-final.log`.

## Reproduce, inspect and roll back

See `training/README.md` for environment setup and commands. Run manifests,
checkpoints, validation/test reports, calibration, artifact hashes, parity results
and build logs are under `data/production-training/`. The release directory contains
the machine-readable model card and release descriptor. `DELIVERED.json` records
successful completion of the installation/test workflow when present.

The original bundle and vocabulary are preserved under
`data/production-training/baseline-v3/`. Restore that complete model directory and
vocabulary, regenerate the Xcode project, and rebuild to roll back. Schema-2/3
loading remains supported.

Further data is **not a blocker for this integration**. The next quality investment
should be independently reviewed complete ad breaks and legitimate-content negatives
from representative app transcriptions, including boundary and multi-ad-break errors.
Physical-iPhone latency/memory/background tests and source-rights review remain
necessary before claiming device certification or publishing an external release.
