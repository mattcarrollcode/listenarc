# Local model training and app integration

This pipeline uses only the prepared corpus in `data/training/latest.json`.
It does not collect more podcasts, call labeling APIs, or upload transcripts.
`setup` downloads the pinned public BERT checkpoint once; subsequent stages are local.

Install `requirements.lock` into the model virtual environment with `uv pip sync`.
Run commands from `ad-detection-model`:

```sh
.venv/bin/python training/run.py setup
.venv/bin/python -u training/campaign.py
```

The campaign resumes completed embedding files and model checkpoints, trains local,
whole-episode and percentage-only candidates for the first delivery. The optional
`--research` campaign also trains richer-time inputs and repeats two finalists with
two additional seeds; these experiments do not block first integration. Artifacts and progress are in
`data/production-training/`. Epoch and 100-update checkpoints preserve optimizer and
random-generator state; partial embedding files are never used as completed caches.

This first existing-data delivery trains the heads over a **frozen pretrained BERT
encoder**. It is not an end-to-end fine-tuning run or completion of every research
comparison in the original plan. Longformer, second-pass refinement, encoder
fine-tuning and gold-data benchmarking remain follow-up work. The current campaign
uses a stated 5% PU prior, not a measured ad prevalence. Do not call its scores
gold-calibrated probabilities or its incomplete-label metrics real-world precision.

After selection, run `training/evaluate.py RUN --split test` once. Then:

```sh
.venv/bin/python training/export_model.py --mode MODE --checkpoint RUN/best.pt
.venv/bin/python training/swift_parity.py RUN
.venv/bin/python training/package_release.py RUN --install
```

The Swift parity runner must first be compiled from `ParityMain.swift` and the actual
app's `AdEpisodeAdapter`, `AdModelAdapter`, `AdModelDetector`, `AdModelConfig`,
`WordPiece`, and shared `DetectionTypes` sources. Both Core ML component parity and
actual Swift/Python parity must pass before the installer accepts a candidate.
Use `--precision fp32` if FP16 fails the trained-model parity checks; do not weaken
the checks to force installation.

The installer checks the checkpoint, model hashes and export reports, creates a
content-addressed release descriptor, and integrates both model components, the
tokenizer, PU calibration and operating threshold. The app retains CPU-only inference
for background safety. The diagnostic events use the existing opt-in local logger.

## Limitations and rollback

Existing SponsorBlock annotations are incomplete. Unmarked rows remain unknown;
quarantined captures and excluded videos remain out of fitting. Browser timings
remain weak and no exact cue ends are invented. Data/rights review and physical
iPhone benchmarks are not silently asserted as complete. This delivery does not
publish a TestFlight/App Store release or certify the 95%/0.1% goals.

The pre-install V3 resources and vocabulary are preserved in
`data/production-training/baseline-v3/`, with hashes in `COMPLETE.json`.
To roll back the bundle, restore its `AdModel` resources and `vocab.txt`, remove the
new bundle's `AdEpisode.mlpackage`, regenerate the Xcode project, and rebuild.
The schema-2/3 adapter remains supported. An explicitly imported developer release
still takes precedence over the bundled release; remove that import to use the bundle.
