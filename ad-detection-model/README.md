# Ad detection model

This folder contains the learned recall layer described in
`plans/previous/AD-DETECTION-MODEL.md` and the v2 repair work order in
`plans/AD-DETECTION-MODEL-FIX.md`. It is deliberately self-contained: the
lexical detector remains the safe floor, and model predictions are fused by
union so they can never veto or shrink a lexical block.

## Quickstart

```bash
uv sync
make corpus
make test
```

The benchmark corpus is read through symlinks under `data/`; it is never copied
or changed. `make corpus` writes only the checked-in manifest files. Labeling,
training, export, and release are resumable command-line stages:

```bash
make label-calibrate   # offline Codex evidence calibration; no API credential
make label              # emits structured labels-v1.json for all 99 episodes
ADM_SKIP_MODERNBERT=1 make train  # MiniLM + winner/augmentation; W3 blocked ModernBERT on this host
ADM_CHECKPOINT=models/minilm-aug make eval
ADM_CHECKPOINT=models/minilm-aug ADM_MODEL=minilm make export
ADM_ARTIFACT=models/minilm-aug/AdClassifier.mlpackage ADM_CHECKPOINT=models/minilm-aug make release
```

Training and inference accept `--device mps|cuda|cpu`; MPS uses SDPA and fp32.
The reference Python windowing and decoding implementation is in
`src/admodel/windowing.py` and `src/admodel/infer.py`. The Core ML benchmark
accepts the pre-tokenized JSON produced by `python -m admodel.infer tokenize`.
Set `ADM_PRETOKENIZED`, `ADM_WINDOW_TOKENS`, and `ADM_STRIDE` before `make bench`.

## v2 repair workflow

The v2 path is additive. It never overwrites v1 labels, reports, models, or
the release bundle. The manual labeler reads only transcript files while an
episode is being annotated:

```bash
make label-status-v2
uv run --offline python -m admodel.label_cli next --project-root .
uv run --offline python -m admodel.label_cli save SLUG annotation.json --project-root .
make calibration-v2       # after the four blind gold labels are saved
make novelty-v2
make tranche1-v2
make splits-v2
make corpus-v2
make train-v2 ADM_DEVICE=cpu
make eval-v2 ADM_CHECKPOINT=models/minilm-v2 ADM_DEVICE=cpu
```

The v2 trainer stops on an invalid line projection, a positive-token rate
outside 3–30%, or a training novel-block share below 25%. Threshold selection
also stops rather than shipping a silent model when no zero-false-alarm
threshold has positive novel-block recall.

The W2 runner accepts up to two additional retry manifests with repeated
`--attempt-labels` arguments. W3/W4 deliberately stop until the manual
manifest is complete; there is no lexical or API-based auto-label fallback.

## v3 outcome workflow

V3 implements `plans/AD-DETECTION-MODEL-V3.md` as a separate, fail-closed
pipeline. It does not modify the app, benchmarks, or the V2 release. Its
engine bridge compiles the exact production Swift decoder sources from
`../app` into `/private/tmp`; generated probabilities, lexical inputs, curves,
and prediction artifacts stay under `data/generated/v3/`.

The current frozen corpus contains 141 accepted YouTube videos from 21
channels (198 requested): 76 train, 12 calibration, 41 frozen test, and 12
hard negatives. The test partition has 89 independently verifiable ad blocks
after adding the four audio-verified podcast episodes. Waveform is excluded.
Raw metadata, captions, and SponsorBlock responses are immutable local cache
inputs; audio and video are never requested.

Run the stages in this order:

```bash
# First acquisition (network; metadata, captions, SponsorBlock only):
uv run python -m admodel.v3_corpus all --project-root .

# Deterministic rebuild/validation from the immutable cache:
make v3-corpus
make v3-corpus-validate
make v3-manifest

# Only after the production engine policy is frozen:
make v3-b0 ADM_DEVICE=mps
make train-v3 ADM_DEVICE=mps
make calibrate-v3 ADM_DEVICE=mps

# Consumes the frozen test exactly once. Supply measured device latency and
# assembled release-bundle size as separate values so zsh cannot collapse the
# two flags into one argument:
make eval-v3 ADM_DEVICE=mps ADM_LATENCY_SECONDS=2.1 ADM_BUNDLE_BYTES=34500000
```

`train-v3` refuses to start until `reports/017-b0-v3.json` proves that V2 was
measured on the same frozen manifest and decoder policy. Calibration accepts
only calibration-partition rows. Final evaluation checks all nine ship gates,
requires decoder-produced blocks at every preregistered curve threshold, and
records a hash-bound one-shot receipt beside the frozen manifest. Re-running
or redirecting the receipt cannot bypass that guard.

Release additionally requires measured Core ML parity and on-device benchmark
reports:

```bash
ADM_ARTIFACT=models/minilm-v3/AdClassifier.mlpackage \
ADM_PARITY=reports/v3-parity.json ADM_BENCHMARK=reports/018-v3-benchmark.json \
ADM_CALIBRATION_ECE=0.009122383837070532 \
ADM_SAMPLE=reports/v3-release-sample.json \
  make release-v3
```

The release builder refuses a failed or incomplete nine-gate evaluation, an
unmeasured latency, an oversized bundle, a mutable/non-V3 checkpoint, or an
output outside `releases/adclassifier-v3/`.

## v4 curated YouTube workflow

V4 is a clean-room model line built only from the unique YouTube URLs in the
authoritative, hash-frozen `data/source-lists/v4-curated-youtube.txt`, their auto-captions, and their
SponsorBlock `sponsor` ranges. The trainer requires all 66 unique videos,
retains every constructed training window, initializes from the stock public
Microsoft MiniLM checkpoint, and rejects V1--V3 examples and learned weights.

The source list is repository data, not a planning document. Its recorded
SHA-256 remains `9e5376e58ee0655002d57030494f0b009d81b86eff09806f83e2213f42ce1f56`;
validation fails if its bytes or the frozen 66-video membership change.

```bash
make train-v4 ADM_DEVICE=mps
make export-v4
make parity-v4
make bench-v4
make eval-v4-shared ADM_LATENCY_SECONDS=2.1 ADM_BUNDLE_BYTES=34000000
make release-v4
```

Because every curated video is assigned to training, V4 has no internal
quality partition. `eval-v4-shared` first proves zero episode overlap, then
grades V4 on the exact frozen V2/V3 test and production decoder, giving an
apples-to-apples comparison without using previous data for training or
calibration. The release separately records `engineeringReady`,
`qualityValidated`, and `qualityGatePassed`; training metrics and Core ML
parity are never presented as quality evidence.

## Data and release contract

`data/manifests/` is the reproducibility boundary. All generated JSON and
reports carry a sidecar containing the git SHA, configuration hash, manifest
hash, and timestamp. `releases/adclassifier-v1/` follows the fixed-shape Core
ML contract in the plan and includes a worked integration recipe plus a gold
sample.
