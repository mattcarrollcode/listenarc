# Plans

## Ad model — one active plan

[ModernBERT training and human32 benchmark](AD-DETECTION-MODERNBERT-TRAINING.md)
uses only the preserved 1,000 transcript/annotation pairs. Your 32 manual reviews
are the final grader, never fitting/calibration data. Obsolete ad-model,
acquisition, SponsorBlock, NextGen, POC and recovery plans have been removed;
Git history retains them. See [preservation instructions](../ad-detection-model/README.md).

[Google Colab execution plan](AD-DETECTION-MODERNBERT-COLAB.md) covers the CUDA
port, private corpus transfer, interruption recovery and return to the Mac for
Core ML export and the same human32 benchmark. It does not change the model or
data requirements of the active training plan.

[Runpod A100 executable handoff](AD-DETECTION-MODERNBERT-RUNPOD.md) provides the
implemented CUDA/BF16 workflow, automatic corpus restore, pilot, resumable campaign,
and verified return to the Mac. Use this for the current cloud training attempt.

[Runpod Flash + episode-timing plan](AD-DETECTION-MODERNBERT-FLASH.md) is the new
implementation proposal: full-parameter ModernBERT-base fine-tuning with absolute
word timestamps and episode duration, resumable Flash jobs, and a text-only control.
Unlike the Pod workflow, its Flash runner and timing inputs are not yet implemented.

## App work (retained)

- [Performance audit](PERFORMANCE-AUDIT.md)
- [Scrolling performance](SCROLLING-PERFORMANCE-FIX.md)
- [Watchdog crash fix](WATCHDOG-CRASH-FIX.md)
- [Live sync implementation](LIVE-SYNC-IMPLEMENTATION.md)
- [Repository review implementation](REPOSITORY-REVIEW-IMPLEMENTATION.md)
- [Data transfer and sync](DATA-TRANSFER-AND-SYNC.md)
- [Data transfer implementation](DATA-TRANSFER-AND-SYNC-IMPLEMENTATION.md)
- [Silent background preparation](SILENT-BACKGROUND-PREPARATION.md)
- [Chapters and codebase fixes](CHAPTERS-AND-CODEBASE-FIXES.md)
- [CarPlay and handoff](CARPLAY-AND-HANDOFF.md)
- [UI overhaul and brand](UI-OVERHAUL-AND-BRAND.md)
- [Feedback](FEEDBACK.md)

`previous/` retains unrelated historical app plans, not current training recipes.
