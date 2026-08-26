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

## Data and release contract

`data/manifests/` is the reproducibility boundary. All generated JSON and
reports carry a sidecar containing the git SHA, configuration hash, manifest
hash, and timestamp. `releases/adclassifier-v1/` follows the fixed-shape Core
ML contract in the plan and includes a worked integration recipe plus a gold
sample.
