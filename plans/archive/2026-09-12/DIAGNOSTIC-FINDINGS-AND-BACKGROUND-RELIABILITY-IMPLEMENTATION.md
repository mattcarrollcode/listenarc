# Background reliability implementation record

Implemented September 6, 2026. Companion to [the diagnostic findings plan](DIAGNOSTIC-FINDINGS-AND-BACKGROUND-RELIABILITY.md).

## Implemented changes

- Speech now consumes a pull-based, bounded PCM sequence. Source seeking is checked and conversion is serialized. The first `AnalyzerInput` anchors absolute episode time in exact source-frame units; subsequent inputs use Speech's contiguous timing (`bufferStartTime: nil`), including the converter tail. Independently rounded per-buffer timestamps caused fractional overlaps and have been removed. Result ranges are validated. Analyzer and collector cancel together; collector failures are logged and propagated. Checkpoints store timebase version 2 and audio identity, atomically with transcript data. Unknown/old partial checkpoint semantics restart from zero rather than applying an unverified timestamp offset. Old data remains until replacement checkpoint persistence succeeds.
- Every sustained background compute grant has a stable identity even with logging disabled. Continued batches bind their grant to episode membership; refresh grants do not authorize compute. Stage admission checks ownership, and grant loss/background transitions cancel unowned stage work. Cancellation preserves checkpoint recovery. Speech capacity remains occupied until the active analyzer finishes teardown. Canceling a `processAndWait` observer detaches that observer instead of canceling another owner's shared job.
- Continued progress aggregates a fixed batch with high-water marks and 10,000 units per episode. A different episode winning the Speech slot now advances system progress; the title follows the Speech worker. New episodes cannot reduce a batch's denominator. There is no artificial progress ticking. New direct-plus-drainer duplicate submissions are removed; old direct launch handlers remain for compatibility. Automatic catch-up submits discretionary processing, not a new user-facing continued task.
- Preparation waits return typed results, exclude optional chapter generation, and background completion checks incomplete/failed work. The last grant revokes compute ownership. Detection-only reprocessing also uses a stage owner and preserves durable preparation intent.
- Device and simulator Core ML loading use CPU-only configuration, including cache reuse checks. Inference failure preserves lexical results but records visible degraded status, bounded retry state, and durable retry intent. Existing `model-none` results show a limited-detection warning and retain the existing detection-only repair action. No model weights, calibration policy, or thresholds changed.
- Successful download attachment stops presenting the episode as downloading while it waits for Speech. Live continuation admission and cold reconciliation both leave durable audio available; compute admission independently requires an appropriate owner. Processing requests conservatively require network for incomplete transcription because Speech assets may need installation. Asset-installation failures pause with a 30-minute retry floor and do not consume the episode's failure budget; explicit Prepare retries immediately.
- Chapters have revision-bound outcomes, guardrail classification, empty-success handling, bounded transient retries, and an explicit retry button. Optional chapter work uses a compute stage and no longer delays preparation completion. Guardrails and model prompts are not weakened.
- The app owns one playback service and injects it into root views. Preference restoration no longer emits a user rate-change event. Remote commands attach lazily and idempotently; the publisher owns target tokens and removes them at teardown.
- Diagnostics now include real system progress units, worker/checkpoint state, lease IDs, request IDs/origin, expiration snapshots, source/output frame timing, input EOF, collector failures, prior-launch uncertainty, and accurate protected-data callback naming. Expiration requests a nonblocking best-effort writer flush.
- Export manifests distinguish captured actions, legacy snapshots, and missing contexts. The preview shows retained captured actions separately from existing annotations. Training contexts carry timebase provenance; unknown timing is quarantined by the reader, not silently accepted for training.
- The offline reader accepts extracted directories with bounded inventory/hash validation and symlink rejection. It detects resumed-time regressions, deduplicates the paired GPU error reports, and avoids treating nested milestones as unfinished owning spans.

## Verification

- Final full hosted iOS 26.5 / iPhone 17 Pro simulator suite: **203 tests, one expected Core ML release-parity skip, zero failures**, 41.719 seconds. Final log: `/private/tmp/listenarc-reliability-handoff-tests.log`. Earlier intermediate runs exposed test assumptions and a Swift isolation diagnostic; these were corrected before this passing handoff run.
- New tests exercise different-worker aggregate progress, fixed membership, monotonic units, scoped overlapping grants, refresh exclusion, foreground ownership, actual PCM seek landmarks, conversion frame counts, EOF, canceled input, checkpoint metadata, bounded degraded retries, asset deferral, and lazy/idempotent remote-command installation.
- Fast repository verification passed: diagnostic-reader/privacy tests, hermetic model tests, benchmark/script/matrix tests, website tests, Swift package tests, and required resources. The reader/privacy suite contains 16 tests, all passing.
- The supplied diagnostic directory still validates: 2,285 events, five training records, no warnings. The enhanced reader identifies two distinct GPU-denial incidents, three sampled resume-time regressions, and zero training-ready labels (all five legacy records quarantined).
- Original diagnostic files were only read. No private capture was copied into a test fixture. Existing uncommitted changes were preserved. Nothing was committed, pushed, uploaded, installed on a physical device, or collected from a device.

## Explicit limits and device acceptance

This implements app-side fixes; it does not establish the OS's original internal expiration reason or guarantee that iOS will launch discretionary work. The exact progress/ownership data needed for another user-provided reproduction is now present.

CPU throughput, energy/memory behavior, real Speech recognition at resumed audio landmarks, Foundation Models behavior, and natural background URLSession delivery must still be checked on a supported physical device by the user. Simulator PCM tests verify our input/timebase boundary, not the Speech model's recognized output. The release parity test remains intentionally skipped on the simulator; do not represent that as measured physical-device CPU parity.

Implementation choices:

- CPU-only is the baseline; GPU/Neural Engine acceleration is not enabled or assumed permissible.
- Network readiness is conservative for unfinished transcripts, avoiding extra Speech probes during scheduler submission. This can narrow scheduling opportunities and should be revisited only with asset-readiness evidence.
- No automatic repair guesses which historical complete transcripts passed through the old resume path. Use the existing explicit transcription reprocess action when timing is suspect. Unknown-timebase annotation records remain review-only.
- Prior-launch closure remains `previous_launch_end_not_observed` when appropriate. iOS does not guarantee a termination callback; this is not a crash diagnosis or a clean-close guarantee.
- Fixed batches leave later arrivals to foreground work or the discretionary successor. They do not fake progress by expanding a live batch without accounting for its denominator.

### User-run acceptance checklist

1. Enable local diagnostic logging, then queue three episodes with differing download lengths. Background/lock the app and export after completion or an observed failure.
2. Repeat with a partially transcribed episode; verify the resulting transcript timestamps around the resumed boundary. Old unversioned partial work deliberately restarts safely once.
3. Confirm that the exported system units move with the active Speech worker, CPU inference completes without GPU denial, and expiry produces durable paused work rather than a hidden abandoned stage.
4. Exercise missed-ad creation, false-positive rejection, reversal, export, and deletion on a version-2 transcript. Confirm captured-action counts and provenance, keeping legacy/uncertain labels out of training.
5. If tasks still expire while aggregate progress advances, supply that export. The next investigation can distinguish real progress, stale reporting, owner loss, and unknown OS revocation without device exploration.

Logging remains default-off, bounded, local-only, and explicitly exported. Turn it off again when finished reproducing.
