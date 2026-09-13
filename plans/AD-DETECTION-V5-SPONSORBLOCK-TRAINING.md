# V5 SponsorBlock-only training run

User direction: train without Luna review responses; do not download additional
SponsorBlock data. This supersedes the review prerequisite in the original V5
implementation notes.

## Actual run

- Status at handoff: **running**, not complete or quality-approved.
- Output: `ad-detection-model/models/minilm-v5-sponsorblock-pu`.
- Progress log: `/private/tmp/listenarc-v5-pu-training.log`.
- Runtime session for continued monitoring: `33845`.
- Training-only corpus: 103 episodes, 248,985 transcript lines, 8,380 windows;
  7,619 known sponsor lines and 128,713 known-positive window tokens.
- Original V5 development/calibration partitions and all 65 legacy holdouts
  remain out of training; 19 invalid-timing entries remain excluded.
- Three complete epochs scheduled, 12,570 optimizer steps; 2 positive windows
  and 2 marginal windows per step, 512-token input with 256-token stride.
- Local stock Microsoft MiniLM initialization; all encoder/classifier weights
  are trainable. Seed 45, AdamW, peak learning rate 0.00003, warmup and decay.
- MPS/Apple GPU execution. No device access, new corpus/model downloads, or
  Luna response ingestion. No app activation, commit, push, or release upload.
- A full-corpus two-step GPU smoke run completed first. Updated offline Python
  suite passed 144 tests, with 5 corpus tests deselected.

At step 200 the elapsed training time was 97 seconds. A rough extrapolation is
1.5–2 hours total, excluding startup and checkpoint-save variation. This is an
estimate, not a completion promise. The job remains active after handoff.

## Why no negative annotations are needed

`v5_pu.py` uses the [non-negative positive/unlabeled risk estimator](https://proceedings.neurips.cc/paper_files/paper/2017/hash/7cce53cf90577442771720a370c3c723-Abstract.html).
Known SponsorBlock ad interiors form the positive population. The complete
transcript-window population, including known positives, supplies the unlabeled
marginal distribution. Missing annotations are never assigned individual
negative labels. Uncertain boundaries are excluded from the positive pool but
remain part of the marginal population.

The ad-token prior is **assumed to be 10%**. The observed labeled-positive token
fraction is approximately 3.05%; it is not an estimate of all ads. Source
selection bias and the assumed prior mean this is an experimental model, not
evidence that the real-world recall/false-positive target has been reached.
Training risk is not precision, recall, calibration, or content-loss evidence.

## Completion and next verification

Each completed epoch saves `epoch-N/` with model, tokenizer and provenance.
The run-level `training-v5.json` is written only at successful completion.
Check that it has `completedEpochs: 3`, `globalSteps: 12570`, `smokeOnly: false`,
and `lunaResponsesUsed: 0` before reporting this full run as trained.

Use `make v5-status` to inspect completion and remaining release gates. The
final model path will be `models/minilm-v5-sponsorblock-pu/epoch-3`. It will
still need held-out evaluation, calibration, conversion/parity and approved
iPhone performance testing before any app-model replacement. Existing code
and release artifacts remain untouched by this run.
