# Browser pilot — 2026-09-09

**Failed rollout gate; collection stopped. Implementation is partial.**

- Frozen backlog: 1,025 videos. Existing exact accepted pairs: 101, unchanged.
- Four unique videos attempted across four shows; no confirmed-unavailable exclusions.
- One saved capture: `0eCTMVherxE`, 1,697 rows, observed duration 9,868 seconds.
  It spans the episode but has unknown original-language provenance, so it remains
  `needs_review`, not an accepted training pair. Internal completeness is not proven.
- `cUxgalB3rkk`: description/panel readiness failures, then a transcript textbox
  evaluation deadline even though a subsequent snapshot showed the textbox.
- `6RPC_s9dJQ0`: transcript UI readiness/schema failure.
- `0gwa2N_kSac`: browser evaluation timeout during readiness handling.
- Preliminary full-span retrieval rate: 1/4 (25%), below 90%. This is not a model
  accuracy measurement or a reliable estimate of final retrieval yield.
- Artifact audit passed. No control comparisons or ten-show pilot were completed.
- Retryable/unstarted jobs: 1,023; two additional review outcomes, including the
  one saved capture. All 1,025 IDs remain represented in SQLite.

The monolithic adapter was replaced as the preferred path by separate checkpointed
browser calls. That recovered description expansion and panel opening but did not
eliminate intermittent selector/connection deadlines. No evidence establishes that
these videos lack transcripts; do not mark the failures unavailable.

Next required work: stabilize supported DOM reads, complete bounded virtualized
panel handling and fidelity checks, then rerun the 20-video pilot and cached API
controls. Do not launch bulk collection until those gates actually pass. No ETA is
credible from this failed pilot. Neither browser nor API collection is running.
