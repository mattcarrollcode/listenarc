# Diagnostic logging implementation evidence

Date: 2026-09-04. Baseline: `c4ebe67`. Implements [APP-DIAGNOSTIC-LOGGING.md](APP-DIAGNOSTIC-LOGGING.md).

## Delivered

- Settings opt-in toggle (default off), disclosure, retained-size/range/loss status, problem marker, export content/range selection, progress/cancel, explicit native sharing, and scoped deletion. Off stops capture; export never enables it.
- Lazy, concurrency-safe recorder; no disabled payload construction or diagnostic writes/tasks; bounded event and training queues, sampled progress, serialized batched/rotating storage, retention and failure warnings, protected-data preservation, backup exclusion, and no network transport.
- App-wide instrumentation, with the [production event catalog](../../../docs/diagnostics.md#event-catalog). Background evidence includes actual launches versus submissions, grant/assertion decisions, both download delivery paths, persisted attachment/checkpoints, Speech substeps and errors, model/detection outcomes, and later retry state. Instrumentation does not change scheduling or cancellation policy.
- Manual annotation capture after successful persistence, stable subjects derived lazily from persisted model identities, immutable revision/action records, reversals, bounded deduplicated context, and content selection at export. No diagnostic identity column/UUID generation is imposed on every model object while off. Existing saved annotations require a separate explicit export option and are marked unreviewed legacy snapshots.
- Atomic, unique ZIP export with SHA-256 inventory and interrupted-record recovery. Archive assembly runs outside the capture writer; completed archives are pinned for the share lifecycle. App-private capture keys, raw URLs/credentials/paths, full transcripts, audio, and database dumps are not exported automatically.
- Read-only offline validation, summaries, causal timelines, scheduler-delay inference, and conservative annotation projection. Unsafe archive paths, symlinks, duplicate members, oversized/deep JSON, hash mismatches, invalid spans, ambiguous/duplicate labels, and missing context are rejected or quarantined. Synthetic fixtures and privacy-contract tests are included in fast verification/CI.

## Design refinements from the plan

- Ordered context snapshots live inline in event JSONL; an explicitly labeled current export-time snapshot lives in the manifest even when collection is off.
- Training metadata is stored per immutable action, with separate content-addressed payloads, rather than one mutable annotations JSONL file. This supports deduplication, retention, selective export, and episode deletion. The reader resolves the references.
- A narrowly scoped, stored-entry ZIP32 writer avoids adding a networking-capable or general-purpose archive dependency. It does no extraction or compression; Python's standard ZIP reader verifies interoperability and CRCs.
- A 1 MiB event-queue accounting limit, eight pending training writes, and 1,800 retained-file limit supplement the planned byte/count limits. Capture remains best effort under disk/protection/resource failure; loss is exposed.
- Scheduler launch callbacks expose the system identifier, not the app's submission UUID. The offline reader explicitly labels request-to-launch matching by identifier/order as an inference. It never reports a submitted request as an actual grant.

## Executed verification

- Full hosted iOS simulator suite: **196 tests executed, one expected Core ML parity skip, zero failures** on iPhone 17 Pro / iOS 26.5. Includes 21 diagnostic tests and existing migration, preparation, playback, feed, model, and persistence regressions.
- Final focused diagnostic verification after the training truncation guard: **20 passed**, excluding only the already-run longer enabled-cost benchmark.
- Final artwork/network boundary and UI sequencing changes compile; the targeted performance/logic suite passed **7/7**. Native share-sheet visual interaction remains a manual check, not a claimed simulator unit-test result.
- Fast tier: **14** offline reader/privacy tests, **117** hermetic model tests (five corpus tests deselected), **55** shell/replay/matrix tests, **4** website tests, **3** shared Swift package tests, and **8** required-resource checks passed.
- An actual Swift-generated synthetic ZIP was validated by `scripts/diagnostics/read_logs.py`, with matching manifest inventory and hashes and no warnings. Known CRC vector, training inclusion/exclusion/deduplication/reversal, archive lifetime, cancellation, retention, interrupted tails, disk-full capture failure, backup exclusion, and deletion scope have automated tests.
- The disabled recorder test executes 10,000 calls without evaluating a payload or creating capture files. Recent simulator timing was approximately **0.003 seconds / 10,000 calls** (about 0.3 microseconds/call); timing variance is recorded by XCTest, not interpreted as zero overhead.
- Alternating large-transcript detector fixture runs (eight detections per measurement) had median **4.164 s off / 4.189 s on**, approximately **0.6% overhead**, including the enabled writer flush, with no detector-output change. This meets the plan's under-2% fixture target for that run, not a guarantee for all workloads or hardware. Earlier repeats were 4.161 s / 4.159 s and 4.261 s / 4.219 s, illustrating measurement noise rather than a logging-induced speedup.
- `git diff --check` and the source-level no-console-bypass/no-network-transport checks pass. No model weights, policy thresholds, frozen reports, or one-shot evaluations were changed.

## Limits and user handoff

No physical device was accessed, no data was uploaded, and no release/install/signing workflow was run. Native sharing UI interaction, actual battery/thermal impact, and natural iOS background launches are not established by these simulator tests. The logging implementation does not claim to have fixed the reported background-transcription failure.

The user can now enable logging, reproduce during normal use, turn it off, and explicitly export/share a file. Notes and included annotation excerpts can contain sensitive podcast content; the preview discloses this. Captured annotation history cannot know edits made while logging was off, and previously exported copies cannot be recalled. Investigate the supplied trace before selecting background-processing fixes.
