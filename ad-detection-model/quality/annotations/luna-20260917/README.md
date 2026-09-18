# Independent Luna transcript reviews

Two separate `gpt-5.6-luna` agents each reviewed all 40 complete episode transcripts
without seeing existing labels, model predictions, or each other's work. A third
Luna agent independently reread the 24 training/development/calibration transcripts
and adjudicated disagreements. The 16 test transcripts had two independent passes;
their labels were withheld from model selection.

These are **machine transcript annotations**, not human listening or audio-grounded
gold. Reviewers could not listen to audio. Same-family errors may correlate. Every
annotation includes the exact audio/transcript SHA-256, observed row boundaries,
category, rationale, full-review declaration, and reviewer identity. ASR omissions,
untranscribed gaps, and audible joins remain unreviewed.

`luna-review-v1` contains the 24-episode pilot (14 training, 7 development, 3
calibration). `luna-holdout-v1` contains 16 test episodes. Full transcripts and
audio are intentionally outside this annotation directory.

Validate and build consensus with `python -m quality.machine_review`. Require
`--allow-machine-reviews` for supervised research commands. Consensus is never
converted to gold, and the production qualification gates remain unchanged.
