# Ad model: what's next

Status: active, September 26, 2026.

The timed ModernBERT model ships to TestFlight as an **unqualified, owner-approved
preview** (seed 20260926 epoch 5, the lowest development false-skip rate; decoder
threshold +0.5, temperature 0.75). How it was trained and graded:
[the Pod campaign record](archive/AD-DETECTION-MODERNBERT-POD-1-LOCAL.md) (phases 1–4)
and `ad-detection-model/results/`. Data and grading rules:
[training spec](../docs/ad-model/training-spec.md).

Human32 (PyTorch path, graded once): recall 90.5%, precision 96.5%, content
wrongly skipped 0.27%, 0 of 4 ad-free episodes touched. Release gates not met.

## 1. Measure the model on a real iPhone

Every audit so far names this as the gap. On the owner's iPhone, for a 1-hour and
a 3-hour episode: first-run setup time (install, verify, compile), seconds per
window in the foreground (GPU) and background (CPU), peak memory, energy, and
whether background preparation completes. The app already records
`detection.model_prepare` and `detection.inference` diagnostics.

## 2. FP16 / Neural Engine variant

FP32 cannot use the Neural Engine, which is the only accelerator iOS allows in
the background, and it doubles app size (600 MB). Export FP16, compare decoded
spans (not only logits; FP16 missed the logit tolerance before) on the
development roles, then decide whether it replaces FP32 and needs a new grade.

## 3. Finish the Phase 4 checks

- `python -m text_ads.devreport ad-detection-model/runs/timing-v1-return/timing-v1`:
  seed spread, timed vs text, timing absent, duration/position strata.
- The 32-episode Swift shipping-path check (`ModernBERTFullCandidateInferenceTests`
  with the candidate env vars) and `grade.py shipping-run`.
- Human32 coverage blockers: creative IDs, dynamic-insertion flags and
  multi-ad-break groupings are missing from the reviews, so some release gates
  cannot pass regardless of the model.

## 4. Small follow-ups

- Replace the deprecated `appStoreReceiptURL` TestFlight check with
  `AppTransaction` (StoreKit).
- Training runs spend ~5 CPU minutes on startup (corpus verification, split
  audit, label counts) before using the GPU; cache these per campaign.
