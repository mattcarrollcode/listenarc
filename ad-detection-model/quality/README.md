# Audio-grounded ad detection

Implementation of [the quality plan](../../plans/AD-DETECTION-QUALITY.md).
Run commands from `ad-detection-model/` using `.venv/bin/python`.

## Current status

The shipped V6 weights and policy are unchanged. The new decoder is opt-in. The
local dataset contains 103 exact audio/transcript pairs (111.69 audio hours),
including four historical challenge episodes. **Zero records currently pass the
independent audio-review requirements.** No new production model has been trained,
qualified, or released. Local data and model artifacts remain ignored by Git.

| Area | Implemented | Still required |
| --- | --- | --- |
| Corpus | SHA-256 identities, group splits, immutable review history, leakage audit, V6 snapshot | Representative sampling, campaign grouping, consented failure examples, independent human reviews |
| Review | Local audio identity check, transcript navigation, edge playback, uncertainty, categories, review signing and import | Actual first/second reviews and adjudication; browser interactions and assistive-technology qualification |
| Metrics | Ad/content seconds, complete breaks, false skips, residuals, short ads, edge errors, grouped confidence intervals and predeclared subtype/ad-free gates | Blind audible-join judgments, larger sealed holdout |
| Decoding | Shared Swift replay, symmetric time-bounded expansion, content/gap stops, short-span guard, learned boundary inputs | Gold selection of thresholds and error analysis |
| Training | Verified negatives, uncertainty masks, start/end losses, encoder fine-tuning, long-episode coverage, per-optimizer-step checkpoint/resume | Train and compare E2–E4 on reviewed data; throughput profiling |
| Research | Out-of-group proposal generation, contextual verifier training/calibration/inference, measured audio features, train-only teacher ensemble and distillation, bounded observed-word refinement | E5–E7 training/evaluation; stronger audio encoder/alignment/fingerprint experiments and learning curves |
| Deployment | Schema-5 start/end calibration, app adapter/pipeline wiring, experimental Core ML exporter, contextual Core ML verifier, parity commands, identity-bound release gates and atomic promotion | Full Swift/Python interval parity on a trained export, physical phone/background/thermal testing and rollout |
| Corrections | App edge editor, preview, undo, immutable correction provenance, preservation through reanalysis | Real listener feedback and review before training |

This is an implemented research and integration foundation, not completion of the
multi-week research/annotation/qualification program. No benchmark leadership
claim is supported yet. Training and calibration refuse to substitute legacy or
synthetic labels for reviewed audio.

## Reproduce the baseline

```sh
.venv/bin/python -m quality.dataset freeze
.venv/bin/python -m quality.dataset import-local
.venv/bin/python -m quality.dataset audit
```

Build the shared Swift replay executable from the repository root:

```sh
swift build --package-path app/Packages/AdDetectionCore --product ad-quality-replay
```

Then replay actual shipped Core ML scores through six decoder variants:

```sh
.venv/bin/python -m quality.replay --legacy
```

Results go to `data/quality/experiments/v6-decoder-asset-bound/`. This command uses
only historical challenge data. It will not expose the sealed test split. The
score cache binds audio, transcript, rows, weights, vocabulary, config and inference
runner; predictions additionally bind the policy and Swift decoder executable.
Use a new output directory after changing cache inputs.

## Review exact audio

```sh
python3 -m http.server 8769 --bind 127.0.0.1 --directory review/web/dist
```

Open `http://127.0.0.1:8769`, select a record from `data/quality/records/`, then the
original audio file named in that record. Nothing uploads. The browser verifies
the audio hash before enabling audio-review signing. Save spans, review the whole
episode, provide a reviewer ID, sign and export JSON. Edits reset prior review
signatures. Evaluation splits require an independent second reviewer; two names
entered by one person do not constitute independent review.

```sh
.venv/bin/python -m quality.review /path/to/exported-episode.json
```

Import permits changes only to `review`. It retains immutable snapshots and rejects
changed audio, transcript, split, group or episode identity. Reviews with unresolved
ambiguity or incomplete episode coverage are not evaluation gold. Full reviewed
negatives include ordinary dialogue about brands and advertising, quotations,
fictional ads and explicitly separate self/network promotion. See the review
rubric in `../review/README.md`.

The convenience sample's current test split is too small for the release gates.
Freeze a larger representative grouped holdout before further model selection;
do not migrate already inspected challenge episodes into that holdout.

## Train, calibrate, select, and evaluate

These commands become runnable on real data only after the required reviews exist:

```sh
.venv/bin/python -m quality.train --output data/quality/runs/boundary --epochs 8
.venv/bin/python -m quality.train --output data/quality/runs/finetuned --epochs 8 --fine-tune --device mps
.venv/bin/python -m quality.predict --run data/quality/runs/finetuned --split calibration --output data/quality/scores/calibration
.venv/bin/python -m quality.calibration --predictions data/quality/scores/calibration/predictions.json --output data/quality/calibration.json
.venv/bin/python -m quality.predict --run data/quality/runs/finetuned --split development --output data/quality/scores/development
.venv/bin/python -m quality.candidate select --predictions data/quality/scores/development/predictions.json --calibration data/quality/calibration.json --output data/quality/candidate.json
.venv/bin/python -m quality.predict --run data/quality/runs/finetuned --split test --sealed-test --candidate data/quality/candidate.json --output data/quality/scores/test
.venv/bin/python -m quality.candidate evaluate --predictions data/quality/scores/test/predictions.json --calibration data/quality/calibration.json --candidate data/quality/candidate.json --output data/quality/test-report.json
```

Run directories bind the dataset, code, backbone, seed and hyperparameters.
Re-running resumes after the last completed optimizer step, restoring its episode order,
optimizer and random state. `--stop-after-steps` supports bounded runs; changing
training inputs requires a new directory.
No downloads occur. Calibration/test groups cannot participate in fitting or model
selection. Candidate selection requires all development episodes, including empty
predictions. Test inference and evaluation receipts bind one immutable candidate;
another candidate requires a newly collected holdout, not deletion of the receipt.

Boundary labels refer to the observed transcript row grid. They do not establish
word-accurate localization. The app now persists measured ASR word-run timing and confidence with transcripts.
`quality.alignment` refines an edge only inside one high-confidence observed word,
with a bounded shift; ambiguous or absent timing stays unchanged. This remains a
research ablation, not automatic phone padding. Forced alignment and audible joins
remain separate measured experiments.

For verifier proposals, train leave-group-out producer runs using `--exclude-group`
(the group is excluded from fitting **and checkpoint selection**), then predict the
excluded group with `--oof --group GROUP`. Repeat for the training/development
groups. Use a proposal policy appropriate to raw scores; record it explicitly:

```sh
.venv/bin/python -m quality.proposals --predictions /path/to/fold-1/predictions.json /path/to/fold-2/predictions.json --policy /path/to/proposal-policy.json --output data/quality/proposals.json
.venv/bin/python -m quality.verifier --proposals data/quality/proposals.json --output data/quality/runs/verifier
```

Rejected short proposals are retained as verifier examples. Missing and partial
ads are not relabeled as good skip proposals. Calibrate the trained verifier on the separate calibration split, then include it in
candidate selection:

```sh
.venv/bin/python -m quality.verification --run data/quality/runs/verifier --predictions data/quality/scores/calibration/predictions.json --calibration data/quality/calibration.json --policy /path/to/proposal-policy.json --output data/quality/verifier.json
.venv/bin/python -m quality.candidate select --predictions data/quality/scores/development/predictions.json --calibration data/quality/calibration.json --verifier data/quality/verifier.json --output data/quality/verified-candidate.json
```

The phone and evaluator both verify lexical and model proposals, including short
proposals. A failed phone verifier withholds skips. The optional verifier exports
with the selected candidate and shares its asset identity and calibration.

`--audio` adds eight measured signal features as an ablation, not a pretrained speech
or speaker model. To produce distillation targets, fit teacher runs with
`quality.train --internal-development-group GROUP` (one or more original training
groups). This reserves checkpoint selection inside the training split.
`quality.teacher --runs RUN1 RUN2 --output teacher.json` produces identity-bound
ensemble logits on training records only. `quality.train --teacher teacher.json`
fits the student; original development/calibration/test groups never fit the teacher.
No production teacher or student can train until reviewed labels exist.

## Export and qualification

```sh
.venv/bin/python -m quality.export --run data/quality/runs/finetuned --candidate data/quality/candidate.json --calibration data/quality/calibration.json --output data/quality/exports/boundary
.venv/bin/python -m quality.swift_parity --export data/quality/exports/boundary --candidate data/quality/candidate.json --calibration data/quality/calibration.json --predictions data/quality/scores/development/predictions.json --output data/quality/full-parity.json
.venv/bin/python -m quality.gates --report data/quality/test-report.json --device /path/to/device-evidence.json --parity /path/to/full-parity.json --joins /path/to/blind-join-review.json --output data/quality/gate.json
```

Export currently supports the phone's BERT 768-wide, 512-token/384-stride contract.
It saves ad/start/end Core ML outputs, separate gold calibrations, checksums and
component parity. Audio and alternative long-context encoder runs are research-only
until matching app adapters are implemented and qualified. Exports remain
`experimental: true`, `gatePassed: false`. Component smoke parity cannot satisfy
full deployment parity or physical-device evidence. After all evidence passes, `quality.promote` recomputes the gates, verifies the
exact export identity and writes a new qualified release directory atomically:

```sh
.venv/bin/python -m quality.promote --export data/quality/exports/boundary --report data/quality/test-report.json --device /path/to/device-evidence.json --parity data/quality/full-parity.json --joins /path/to/blind-join-review.json --output data/quality/releases/qualified
```

No command installs a model, changes the bundled release, or publishes a build.

## Verification

```sh
.venv/bin/python -m unittest test_quality test_quality_learning test_quality_train test_quality_workflow test_quality_verification test_training -v
node --test review/test-review.cjs
```

Swift package tests cover edge expansion, content/gap stops, isolated dialogue,
short sponsorships, learned boundaries, verifier rejection and shared replay.
App simulator tests cover calibration/config, legacy behavior, durable corrections
and reanalysis. Synthetic unit fixtures exercise software contracts only and are
never inserted into the real reviewed corpus or counted toward release gates.

Recorded checks on 2026-09-17: 42 Python tests, 10 Swift package tests and 2 review-state tests passed;
65 targeted app simulator tests passed. The boundary-head Core ML smoke check
covered 1, 7, 32, 128, 1,280 and 2,048 rows, with maximum logit difference
`1.42e-5`. This used random test weights, not a qualified detector. The updated
app adapter exactly reproduced the shipped model's 117 raw row probabilities on
the Indicator episode. See [historical regression results](HISTORICAL-REGRESSION.md).
The actual Swift contextual feature builder and Core ML verifier matched Python
on four synthetic spans: maximum feature error `5.96e-8`, probability error `0`.
The complete app parity runner also compiles. These are component checks, not
trained-export qualification. The review-state tests cover concurrent audio
selection and signature invalidation; browser interaction, WebMCP runtime and
assistive-technology checks remain unqualified.

A real [weak-boundary experiment](WEAK-BOUNDARY-EXPERIMENT.md) ran 20 epochs on
92 weak-label episodes with seven held out. Its loss improved, but the measured
mean edge error worsened from 16.45 to 17.97 seconds; it was rejected. No production
gold training or trained-export end-to-end parity has run. The physical iPhone
build succeeded, but test launch failed because the device was locked. Unlocking
it permits the existing runtime benchmark; a new model still requires its own
oldest-supported-device, background, thermal and audible-join evidence.
