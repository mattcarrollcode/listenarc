# Scrolling performance fixes

September 20, 2026.

## Work removed from interactive screens

- Disabled sync no longer seeds a full-library journal at launch. Enabling sync
  completes the journal before starting its transport; pausing or switching
  modes cancels that initialization. Enabled sync seeds one entity per slice
  and leaves a scheduling interval between slices.
- Completed episode rows and live chapter updates no longer decode the stored
  chapter candidate ledger to display readiness. Paused work decodes only the
  saved cursor, retaining its resumable progress.
- Chapter status observation is scoped to an episode. Updating one worker no
  longer invalidates every episode row reading the worker's status dictionary.
- Untouched, queued, and failed episode rows avoid forecasts when no worker is
  active. Other rows compute the chapter stage once, rather than twice.
- Up Next sorts the queue once per body evaluation and computes its readiness
  summary once. Its featured row reuses the same progress value for its label.
- Transcript scroll-visibility changes only invalidate the small Now button.
  Playback ticks are observed by a small child view; the transcript hierarchy
  updates when its current line actually changes, rather than on every tick.
- Library show counts yield between shows so a large subscription list does
  not occupy the main thread for the entire count refresh.

No persisted schema change, library reset, or download deletion is required.
These changes retain chapter provenance, stale-result checks, paused progress,
queue order, transcript selection, and manual scroll behavior.

## Evidence

The initial simulator suite passed 319 tests with two expected skips and no
failures. A fixture containing 10,000 chapter candidates completed 1,000 row
progress reads in approximately 0.029 seconds. In the same fixture, the
previous full-ledger decode alone averaged 0.044 seconds per read. This
comparison describes that CPU operation, not an overall scrolling speedup.
A separate observation regression verifies
that changing one episode's chapter work invalidates that episode's observer
and leaves an unrelated episode's observer untouched. Existing transcript,
chapter-state, queue, large-feed responsiveness, and sync tests also passed.

These are targeted CPU/observation measurements in the simulator, not claims
of a measured physical-device frame rate.

Final verification passed on unchanged source `ea9fd4b332fd`: diff, fast, SDK,
corpus and 319 simulator tests (two expected skips, zero failures). The final
large-history measurement was 0.0285 seconds for 1,000 new progress reads,
versus 0.0444 seconds for one full ledger decode. The local receipt and logs
are at `/private/tmp/listenarc-scroll-premerge-final/receipt.json`.

## Release

Implementation commit `3fbcba4` is pushed to GitHub `main`. The release script
successfully archived and uploaded **1.0 (101.936343219)**, source
`ea9fd4b332fd`, to App Store Connect for the existing TestFlight group.
