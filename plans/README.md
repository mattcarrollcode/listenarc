# Plans

[Repository cleanup](REPO-CLEANUP.md) — plan to archive finished plans, add CLAUDE.md,
refresh docs, and remove retired model code.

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

[Runpod A100 executable handoff](AD-DETECTION-MODERNBERT-RUNPOD.md) is the
implemented text-only CUDA/BF16 Pod workflow. It is superseded by the timing plan
below, which reuses its scripts.

Runpod Pod + episode-timing plan (Phase 1 implemented as `b75f6f1`): a timing-aware
full-parameter ModernBERT-base baseline (word timestamps and episode duration
fed through a small MLP into the embeddings), a one-run text-only ablation, and
a staged 5-run campaign on one A40 Pod. Estimated total ~$19 (~$10–35).

1. [Local preparation](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md) — code, speedups, app and Pod scripts; cost summary.
2. [Prepare the launch](AD-DETECTION-MODERNBERT-POD-2-PREPARE.md) — bundle and Pod settings; state lives on the Pod's volume disk.
3. [Pod training](AD-DETECTION-MODERNBERT-POD-3-TRAIN.md) — GPU choice, cost estimate, pilot, campaign.
4. [Return and release](AD-DETECTION-MODERNBERT-POD-4-RETURN.md) — laptop, grading, GitHub, teardown.

[Your checklist](AD-DETECTION-MODERNBERT-POD-CHECKLIST.md) — the console clicks,
keys and approvals only you can do, in order.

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
