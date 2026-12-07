# Ad model: what's next

Status: superseded December 6, 2026. The structure model replaced ModernBERT
([STRUCTURE-MODEL-APP.md](../STRUCTURE-MODEL-APP.md)); the code is under the
`archive/modernbert-and-fm-chapters` tag. Links below are as written.

The timed ModernBERT model (seed 20260926 epoch 5, the lowest development
false-skip rate; decoder threshold +0.5, temperature 0.75) runs in every build,
App Store included. The owner-approval file and its TestFlight-only check were
removed on September 30. How it was trained and graded:
[the Pod campaign record](archive/AD-DETECTION-MODERNBERT-POD-1-LOCAL.md) (phases 1–4)
and `ad-detection-model/results/`. Data and grading rules:
[training spec](../ad-model/training-spec.md).

Human32 (PyTorch path, graded once): recall 90.5%, precision 96.5%, content
wrongly skipped 0.27%, 0 of 4 ad-free episodes touched. The release gates were
reset on September 30 to just below these results (training spec §8), so the
model meets them and any future model must match it.

## 1. Measure the model on a real iPhone

Every audit so far names this as the gap. On the owner's iPhone, for a 1-hour and
a 3-hour episode: first-run setup time (install, verify, compile), seconds per
window in the foreground (GPU) and background (Neural Engine), peak memory, energy, and
whether background preparation completes. The app already records
`detection.model_prepare` and `detection.inference` diagnostics.

## 2. FP16 / Neural Engine variant (shipped, September 26)

The app now ships the FP16 export (290 MB, was 575 MB), run on the Neural
Engine in the background once its one-time Neural Engine compile has finished
in the foreground. On the 199 development episodes its decoded ads match FP32
(`ad-detection-model/results/timing-v1-final/fp16-development-comparison.json`).
Still to measure on the phone: how long that first compile takes, and
background seconds per window on the Neural Engine versus the CPU.

## 3. Finish the Phase 4 checks

- `python -m text_ads.devreport ad-detection-model/runs/timing-v1-return/timing-v1`:
  seed spread, timed vs text, timing absent, duration/position strata.
- The 32-episode Swift shipping-path check (`ModernBERTFullCandidateInferenceTests`
  with the candidate env vars) and `grade.py shipping-run`.
- Human32 coverage gaps: creative IDs, dynamic-insertion flags and
  multi-ad-break groupings are missing from the reviews. They are reported, and
  no longer gate a model.

## 4. Small follow-ups

- Training runs spend ~5 CPU minutes on startup (corpus verification, split
  audit, label counts) before using the GPU; cache these per campaign.
