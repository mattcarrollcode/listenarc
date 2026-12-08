# Documentation

Reference docs describe how things work today; `plans/` holds work still to do.

| Document | What it covers |
| --- | --- |
| [app.md](app.md) | How the app behaves: preparation, background work, ad detection, chapters, backup and sync, Apple Watch, export compatibility. |
| [structure-model.md](structure-model.md) | The episode-structure model: the pipeline, task framing, base model, labels, training, decoding, the iPhone, results, and what to explore next. |
| [structure-model-architecture.md](structure-model-architecture.md) | Inside the structure model: T5Gemma 2's layers, the added heads, vocabulary pruning, training inputs, losses, the fine-tuning sweep, the JAX port and the Core ML graph. |
| [design-system.md](design-system.md) | Brand, colors, type, components, widgets, screenshot launch arguments. |
| [testing.md](testing.md) | Verification tiers, pre-merge receipt, Watch development installs, limits of automation. |
| [diagnostics.md](diagnostics.md) | Opt-in diagnostic logging: privacy, capture, offline reader. |
| [release.md](release.md) | Release runbook: TestFlight builds, App Store Connect and App Privacy, screenshots, the website, secrets. |
| [device-acceptance.md](device-acceptance.md) | Device acceptance: the device matrix, and backup, sync and Watch transfer cases. |
| [ad-model/training-spec.md](ad-model/training-spec.md) | Data, split and grading rules for ad models (written for ModernBERT; still binding for the structure model). |
| [ad-model/2026-09-24-retirement.md](ad-model/2026-09-24-retirement.md) | What the September 24 reset preserved and retired. |
| [ad-model/2026-12-05-structure-labeling-run.md](ad-model/2026-12-05-structure-labeling-run.md) | The full Gemma 4 chapter-labeling run: results, the v6e long-prompt failure, capacity, cleanup bugs and spend. |
| [ad-model/2026-12-06-structure-model-first-run.md](ad-model/2026-12-06-structure-model-first-run.md) | The first trained structure model: the sweep, the winning run, and its grades on human32 for ads and chapters. |
| [ad-model/2026-12-07-runpod-comparison.md](ad-model/2026-12-07-runpod-comparison.md) | TPU against GPU: the winning training run repeated on an H100, and Gemma 4 labeling of the long episodes on 2× H200 with vLLM; speed, cost, parity, capacity and operations. |
| [ad-model/2026-12-07-tpu-to-iphone-summary.md](ad-model/2026-12-07-tpu-to-iphone-summary.md) | Summary of the structure-model work (Gemma 4 on vLLM TPU, JAX training, Core ML), compared with GPUs and with the previous ModernBERT model, each with where to dig in. |
| [ad-model/2026-12-07-friction-log.md](ad-model/2026-12-07-friction-log.md) | Friction log: labeling with Gemma 4 on Cloud TPU, fine-tuning T5Gemma 2 in JAX and running it on an iPhone, December 4–7, with asks for the vLLM TPU, Cloud TPU and Gemma teams. |
| [plans/](plans/README.md) | Active plans; finished and superseded ones, and the dated repository reviews, in [plans/archive/](plans/archive/). |
