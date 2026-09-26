# Diagnostic findings and background reliability implementation plan

Status: app-side implementation and local verification recorded in [the implementation record](DIAGNOSTIC-FINDINGS-AND-BACKGROUND-RELIABILITY-IMPLEMENTATION.md); user-run device acceptance remains pending. Based on the user-supplied `diagnostics/` export, reviewed September 4, 2026 (Pacific time). This plan supersedes speculative explanations of this reproduction, not the existing logging/privacy requirements.

## Outcome

The three observed failed Live Activities are **continued-drainer expirations**, not logged Speech errors. Productive transcription is running when the first two grants expire. The drainer reports progress for a different, waiting episode instead of the episode actually transcribing. This is a concrete code defect and a strong explanation for apparent stalls, but the export lacks the values actually sent to iOS and the OS's expiration reason. Fix the progress mismatch and collect the precise evidence described below; do not claim that it explains every OS expiration.

Two other high-priority defects are independently established:

- Background ad-model inference fails because Core ML attempts GPU work without background permission. The app catches that error, persists lexical-only detection, and labels the episode ready.
- A resumed Speech session requests offset **758.34 seconds**, but reports results at **2.82, 238.2, and 377.52 seconds**. The implementation treats these as absolute episode times. Its resume-time assumption is false for this run; downstream progress/checkpoint/stitching logic is unsafe.

Transcription is not universally broken: this export includes successful background transcription and four completed detection saves. The right scope is execution ownership, truthful progress, resume correctness, and permitted inference—not replacing Speech based on a presumed transcription exception.

## Evidence inventory and conventions

Inspected every event family, error object (including underlying errors), outcome, both process timelines, all five training records, and the corresponding scheduling, download, Speech, model, chapter, playback, and diagnostic code.

- Export: `diagnostics/manifest.json`, created `2026-09-05T03:54:01.283Z`.
- Build `1.0 (73.973223310)`, commit label `c4ebe67`, source fingerprint `b137c98efe4b`. The workspace contains uncommitted logging changes; the commit label alone does not identify the running source.
- Device class `iPhone16,2`; reported OS `26.6.1 (23G83)`.
- 2,285 unique events, one capture, two launches, five training contexts. Manifest hashes all match; the existing offline reader validates an in-memory ZIP representation of the supplied directory with **zero warnings**. No data was uploaded or device accessed.
- Events cover `00:57:11.575Z`–`03:53:58.878Z` on September 5 UTC, equivalent to September 4, 17:57–20:53 Pacific.
- **L1** = launch `50B01F46-2D2D-4F4B-977C-A79B7487277E`, file `diagnostics/events/events-5BC17362-EF39-4483-8409-131CEB6DE00B.jsonl`, sequences/lines 1–2000.
- **L2** = launch `17D01AFC-4400-4178-A8DD-DACA33685C1C`, file `diagnostics/events/events-4DA10F32-CE8B-4B68-9F5B-1930500D44DF.jsonl`, sequences/lines 1–285.
- References below use `L1:1402` (launch and event sequence; also line number in these files). Episode names are shortened opaque diagnostic references, not podcast titles.
- No recorded sequence gaps, dropped events, or incomplete records. These facts do **not** exclude unwritten tail events, suspension, or missing activity before logging was enabled. L1 begins with an existing system task whose start was not captured. L2's last continued task and Speech session are still open at export.

## 1. Failed continued tasks: evidence and limits

| UTC time | Evidence | Meaning |
| --- | --- | --- |
| 01:12:48.165 | L1:1201–1206 | Drainer `.prepare.0` launches; its `processAndWait` request targets episode `03f05004…`, which is downloading. |
| 01:13:00.844–01:13:02.636 | L1:1311–1332 | Episode `adc6ae66…` finishes its faster download, obtains the one Speech slot, and starts transcription in the background. |
| 01:13:25.196 | L1:1373–1374 | `03f05004…` waits for Speech capacity (`active=1`, `capacity=1`). Its acquisition does not finish until 02:11:44.522. |
| 01:13:53.300–01:13:57.309 | L1:1396–1403 | `adc6ae66…` saves checkpoint 450.78s, reports progress 467.16s, then drainer expiration reports zero advanced/three remaining and completes unsuccessfully. Last grant ends. |
| 01:45:02.331–01:45:34.475 | L1:1454–1467, 1694–1705 | New drainer targets queued `b4f7d833…`; `adc6ae66…` is still transcribing, saves 2007.18s, then this drainer also expires. |
| 02:11:34.992–02:12:20.608 | L1:1749–1764, 1865–1879, 1987–1995 | Third drainer again waits on `b4f7d833…`. `adc6ae66…` finishes, `03f05004…` starts Speech, then drainer expires with two remaining. A UIKit assertion expires afterward and requests cancellation. |
| 03:53:46.117 | L2:244 | A new process resumes `03f05004…` at a persisted checkpoint, so durable recovery exists, but its timebase is incorrect (section 3). |

The user's markers are L1:1630 (01:45:25, “Background task failed”) and L1:1947 (02:11:51, “More failed background tasks”). They corroborate the symptom, not its OS-internal cause.

### Confirmed code defects

`BackgroundScheduling.swift` → `handleContinuedDrainer` binds `ContinuedDrainerProgress.episode` to the episode chosen by `BackgroundPreparationDrainer.run`. Its reporter reads only that episode's progress every 500ms. `Pipeline` admits multiple preparations but `TranscriptionCapacity` has capacity one. Download completion order decides which admitted episode gets Speech first. Thus the reporter can remain on a waiting episode while another episode does useful work. Updating the same integer every 500ms does not convey that work. Total units can also change when the pending set grows; progress needs a defined policy for additions and completed members.

`BackgroundRuntime.handleStageExpiration` checks a global task count only when a UIKit assertion expires. L1:1376 lets Speech continue under a live continued grant; L1:1403 later removes that last grant without notifying the stage. The continued expiration handler intentionally leaves the pipeline running. There is no coordinated pause at this boundary. Long event gaps then end at foreground return, consistent with suspension; these are not proof of a crash or Speech deadlock.

`Pipeline.processAndWait` cancellation cancels the shared episode job, rather than detaching just that observer. Conversely, continued expiration does not cancel the worker or explicitly finish its Speech analyzer. Ownership must be explicit rather than choosing between indiscriminate cancellation and leaving work unattended.

`processAndWait` also awaits optional chapter generation after preparation completes. This can hold a preparation grant on a ready episode with flat progress. It is a code-level risk, not the demonstrated trigger for these three failures.

### What is not established

- No Speech session/analyzer failure or scheduler submission refusal is recorded. All 23 scheduler submissions are accepted, which does not mean launched.
- All four observed scheduler launches are continued tasks. No discretionary processing or refresh launch is recorded. Pending requests alone cannot establish scheduler malfunction.
- No logged OS reason distinguishes resource expiration from user cancellation. Normal thermal/low-power snapshots do not rule out other resource pressure.
- The first two transcription stalls are not evidence of failed downloads: live continuations successfully deliver both files. Another downloaded file is reconciled on foreground return (L1:1419); no background-session batch-delivery callback appears in this capture, so the cold-delivery path remains untested.

### Implementation

1. Introduce a main-actor preparation execution owner with explicit foreground, continued-task, processing-task, and short-delivery leases. Give leases stable IDs independent of whether logging is enabled. Map each job/generation to its owners and current stage. A feed-refresh or download-delivery lease must not implicitly authorize an unrelated long compute stage.
2. Make a continued task represent a well-defined preparation batch. Report genuine progress across **all participating jobs**, including downloads and the actual Speech slot owner. Use sufficiently granular units and define admission of new jobs without backward jumps or false 100% completion. Keep a stable denominator per batch or place new work in a successor batch. Do not fabricate increments to evade expiration.
3. Resolve direct and batch ownership so the same user preparation is not represented by two independent competing progress surfaces. Propagate request origin: direct user action, queue action, foreground catch-up, or background automation. Submit continued tasks only for eligible foreground user-initiated work; use discretionary processing for autonomous catch-up. Existing code only checks foreground state for the drainer and creates continued work during automatic catch-up.
4. On expiration, first prevent new stage admission and capture the task/progress snapshot. Remove that lease. If no suitable owner remains and the app is not foregrounded, request bounded cooperative pause, preserving the last durable checkpoint. Do not wait indefinitely in the expiration callback. Report task completion once; stop all task UI updates once completed.
5. Coordinate Speech input, analyzer, collector, and checkpoint writer termination. Use explicit analyzer shutdown (`cancelAndFinishNow`) on cancellation, propagate collector/save failures promptly, and release capacity exactly once after teardown. Keep generation guards on late callbacks. Do not promote another background compute job when no suitable lease remains.
6. Separate waiting for a job from owning/canceling it. Canceling one observer must not cancel another owner's work. Define user cancellation distinctly where the platform exposes it; otherwise log expiration reason as unknown rather than inventing one.
7. Return typed preparation results: ready-full, ready-degraded, paused/runtime-lost, failed, and no-work. Complete OS tasks and app history from those results, not merely `!work.isCancelled` or whether an enum changed. Optional chapters must not hold preparation completion open.

Apple documents that continued tasks must report progress and that minimal-progress tasks are prioritized for termination under resource constraints. That supports the progress hypothesis, not a claim that iOS disclosed its reason here. See [BGContinuedProcessingTask](https://developer.apple.com/documentation/backgroundtasks/bgcontinuedprocessingtask) and [Performing long-running tasks](https://developer.apple.com/documentation/BackgroundTasks/performing-long-running-tasks-on-ios-and-ipados).

## 2. Background Core ML fails and is silently downgraded

**Confirmed:** L1:178–179 at 01:01:59.542 and L1:773–774 at 01:12:33.716 contain two inference failures, each logged twice. The underlying Core ML error explicitly says `Insufficient Permission (to submit GPU work from background)` and `kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`.

The two episodes persist `calibrated=false`, `model_consumed=false`, then `state=ready` (L1:185–195 and 775–786). Foreground inference later succeeds for the same release (L1:1896, L2:248), with calibrated model-consuming results. This is not evidence of a globally broken model or bad audio.

`AdModelStore.finishLoading` sets device compute units to `.all`; continued requests do not request GPU resources. A generic runtime grant is not GPU permission. `Pipeline.detect` catches inference failures and treats lexical fallback as finished without distinguishing transient resource denial from intended lexical-only operation.

### Implementation

1. Establish a guaranteed non-GPU baseline for preparation inference: `.cpuOnly`, including models loaded while foregrounded that may continue into background. Do not simply swap to Neural Engine and assume every OS/device permits it. Benchmark CPU memory, latency, energy, and expiration behavior on the supported device/OS before claiming acceptable performance.
2. Include compute policy in model-cache identity alongside release identity. An existing `.all` model must not leak into a CPU-only run. Preserve atomic model/tokenizer/policy binding and current calibration rules.
3. If a faster GPU path is later justified, make it explicitly capability-, entitlement-, request-resource-, and live-grant-aware, with a CPU fallback. Do not add a blanket GPU entitlement as the sole fix. Apple's [long-running task guidance](https://developer.apple.com/documentation/BackgroundTasks/performing-long-running-tasks-on-ios-and-ipados) requires requesting GPU resources for such work.
4. Distinguish playable/lexical-ready from full model analysis complete. Preserve safe lexical results, record degradation reason and attempted compute policy, and leave a bounded retry for transient model failures. Surface this status without labeling the entire transcript failed. Do not enable uncalibrated model-only skipping.
5. Provide non-destructive detection-only repair for existing degraded episodes; preserve transcripts and manual labels. If historical provenance cannot identify every affected episode, offer explicit reanalysis rather than silently retranscribing the entire library.

## 3. Speech resume timebase violates checkpoint assumptions

**Confirmed contract violation:** L2:235/244 request and open at 758.34s; L2:247 reports result end 2.82s, L2:271 reports 238.2s, and L2:284 reports 377.52s. These are below the checkpoint. The source comment in `Transcription.swift` claiming the file overload retains absolute timecodes is contradicted by this capture.

`CheckpointAccumulator` compares those raw result ends to the absolute checkpoint. `Pipeline` also filters batches and stitches with `end > prior/resumeOffset`. Consequently progress regresses and useful new checkpoints are withheld; if results are suffix-relative, valid suffix content may be discarded or assigned incorrect ad/annotation times. The exported resumed session has not finished, so final transcript corruption is a **risk**, not an observed saved result. The logs do not establish whether the file helper seeks as expected but rebases time, or re-reads audio from the beginning. Blindly adding 758.34 to every result is not an adequate fix.

### Implementation

1. Replace the implicit file-helper resume contract with an explicit bounded PCM input sequence starting at a verified source frame. Set `AnalyzerInput(buffer:bufferStartTime:)` using absolute episode time, accounting for conversion/sample-rate differences. The installed iOS SDK exposes this API. Own conversion buffers, cancellation, and backpressure; do not read a whole episode into RAM.
2. Centralize source-frame, analyzer-time, and episode-time mapping. Use one mapping for results, progress, checkpoints, finalization, ad boundaries, and exported labels. Validate finite ordered ranges within measured audio duration and verify the actual post-seek frame.
3. Version the checkpoint/timebase format. Reject mismatched audio identity or unsupported checkpoint semantics. Preserve the old transcript until a validated replacement commits; do not clear the partial marker merely because the analyzer returned or cancellation produced an early last-sample time.
4. Test nonzero-offset input with known audio landmarks before accepting the new mapping. If retaining the file overload temporarily, log its actual read-frame positions and raw result ranges to establish its behavior; keep unsafe output from being committed as complete. Resume fixtures that only stitch already-absolute arrays do not test the framework boundary.
5. Audit/repair transcripts previously completed through the old resume path when provenance identifies them; invalidate dependent detection/chapter revisions and mark associated historical training context for review. Do not silently treat possibly shifted labels as ground truth.

Apple's [file analysis method](https://developer.apple.com/documentation/speech/speechanalyzer/analyzesequence(from:)) documents consumption/finalization, not the absolute seek-time guarantee asserted by our comment. Its [sequence method](https://developer.apple.com/documentation/speech/speechanalyzer/analyzesequence(_:)) also documents that cancellation can end input without throwing; keep explicit cancellation checks.

## 4. Make download-to-compute handoff explicit

**Observed:** three HTTP 200 audio downloads succeed. Two resume live continuations; one has no continuation and is attached later during foreground reconciliation. The first continued grant overlaps live handoff, so this export does not demonstrate a no-grant handoff failure.

**Code gap:** a live continuation can walk straight into Speech without checking a compute owner. Cold delivery and live delivery use different scheduling/reconciliation paths. `submitProcessing` also assumes only audio downloading needs network, while Speech preflight can request asset installation (five successful calls here, not evidence of five real network downloads).

### Implementation

1. Use the same idempotent durable transition for either delivery path: validate file → commit audio identity/filename → clear in-flight marker → mark compute pending → admit under a suitable lease or schedule a processing successor. Never await transcription inside the URLSession system completion callback.
2. Treat download delivery as short-lived reconciliation permission, not a long compute grant. Release the system callback exactly once after bounded reconciliation/scheduling; retain recoverable intent if a save or submission fails.
3. Track audio readiness separately from waiting-for-Speech state. L1:1442 still describes `03f05004…` as downloading long after its file was committed, which is misleading persisted status while capacity is unavailable.
4. Separate Speech asset readiness from locale support. Prepare missing assets in an allowed network phase, or defer with explicit waiting-for-assets status and an appropriate network-constrained successor. Do not count this wait as a terminal transcription failure.
5. Make submission return an accepted/refused result and roll back only the matching persisted slot assignment on refusal. Preserve successor intent and avoid overwriting assignments for already-pending unrelated work. No refusal happened in this capture; this is an adjacent handoff correctness requirement.

## 5. Other findings across the export

### Chapter generation failures and optional-work isolation

- Four failures: L1:65, 259, 1273 are Foundation Models guardrail rejections (“Detected content likely to be unsafe”); L1:1962 is an unspecified generation error `-1`. A fifth generation is still open at export. No successful chapter commit is recorded.
- A content guardrail refusal is not an application crash and should not be bypassed. The unspecified error cannot be classified from its NSError number alone.
- `generateChaptersIfNeeded` leaves chapters empty on failure, has only an in-flight guard, and does not persist attempted-input/failure state. Future requests can repeat the same work. Repeated retries of the same failing episode are not demonstrated here.

Plan: record per-input-revision chapter outcome (complete, empty, guardrail-refused, unavailable, transient-failure, canceled), bounded retry/backoff, and explicit user retry. Treat guardrail rejection as unavailable/partial navigation, optionally retain valid independent chunks, and use publisher-provided chapters where available; do not weaken safety prompts. Run optional generation only under an appropriate owner and outside preparation completion. Log typed error category, chunk index/count, elapsed time, input revision and terminal outcome without transcript/prompts. Add empty-success and stale-result tests.

### Repeated player initialization and remote-command lifecycle

- All **16** `settings.playback_rate` events are `old=1.0,new=2.0`, clustered around scene transitions, with no playback commands in this capture. These are not reliable evidence of 16 user setting edits.
- `PlayerService.finishInitialization` restores rate through the observable setter, which writes defaults and logs a setting change. `RootView` eagerly initializes `@State private var player = PlayerService()`. Re-created view values can construct discarded players. Every player installs global remote-command targets; `SystemPlaybackPublisher` stores no removal tokens and has no teardown. This is a source-confirmed lifecycle defect consistent with the repeated restore pattern. Actual duplicated remote-command execution is **not** observed in these logs.

Plan: create the production playback service once in a stable app owner and inject it. Make initialization side-effect-free with respect to global commands; explicitly attach/detach retained command target tokens, idempotently. Separate preference restoration from user mutation and log source plus opaque player-instance ID. Test repeated root/scene construction, single remote-command delivery, teardown, and playback continuity. Do not change playback rates or clear user preferences during migration.

### Diagnostic interpretation gaps

- `protected_data_unavailable` snapshots report `protected_data=true` because the delegate callback is **will** become unavailable. The snapshot is current state, not proof that access stayed available while locked. Rename to `protected_data_will_become_unavailable`; record callback kind separately from observed value. Capture access errors at real file/store operations, not artificial lock probes.
- L1 ends at checkpoint 692.1s (L1:2000); L2 resumes at 758.34s. Additional persistence happened outside the retained event tail. Zero dropped/incomplete counters are not a completeness guarantee after process termination. Record prior-launch clean-close/unclean status and checkpoint provenance on launch; label unknown termination as unknown, not crash.
- Grant IDs are empty when logging is enabled mid-task even though `system_task_live=true` (L1:2). Add an enable-time inventory of existing owners with `start_observed=false` rather than inferring a counter leak.
- Several `started` events are milestones rather than proper spans; successful chapter generation has no corresponding `chapters.generate` success event. Use explicit operations with unique IDs and exactly one terminal outcome for genuinely asynchronous work. The reader must not classify every `started` milestone as a hung operation.
- Model failure is duplicated as `Pipeline.error` and `detection.inference`. Preserve both context and error detail, but link them with a failure ID so summaries count two incidents, not four.
- The reader accepts ZIP archives, while this user supplied an extracted directory. Add safe read-only directory support with the same inventory/hash/schema limits, rejecting symlinks/path escapes; do not require repacking or copy private logs into committed fixtures.

### Manual annotation export

All five exported records are **legacy snapshots**, `sequence=0`, `review=needs_review`; three lack transcript context. None is a newly captured manual annotation action. This is correctly quarantined legacy evidence, not five training-ready examples, and does not demonstrate that live annotation capture failed. Do not train on these records automatically or infer actions that occurred while logging was off.

Plan: show export counts for captured actions versus legacy/missing-context records. Keep provenance/timebase version and action/revert/delete history in future captures. Add an opt-in manual check for missed-ad creation, false-positive rejection, reversal, export, and deletion, including a resumed-transcript episode. If context is missing, log a typed reason (absent transcript, inaccessible file, revision mismatch, capture off), not an invented label. Maintain existing explicit training-inclusion consent and quarantine rules.

### Areas reviewed without a demonstrated new failure

All 254 logged persistence saves succeed, including 167 transcript checkpoints. All 52 feed operations succeed (8 HTTP 200, 44 HTTP 304); 304 is normal conditional fetching, not a failure. Artwork has 43 cache hits and one successful network/decode path. All three audio deliveries validate successfully. Retention logs 36 no-artifact cleanups, not evidence of audio loss. Duplicate preparation admissions are correctly skipped. No OPML, discovery, playback transport, manual annotation-action, or cold background-delivery execution is captured; these areas are not certified healthy by their absence. No evidence here justifies changing feed caching, retry limits, model weights, detection thresholds, or retention policy.

## 6. Additional logging required to settle remaining background uncertainty

Implement alongside the fixes, with stable event names and reader support. These fields are missing from the current export and directly distinguish the remaining explanations.

| Boundary / call site | Required diagnostic payload |
| --- | --- |
| Scheduler submission and launch | Local request ID, origin/user-action ID, slot assignment, job/batch ID, pending-request snapshot, requested/supported resource flags, registration result; launch instance ID and lease ID. Mark request-to-launch association inferred if the OS gives no request token. |
| Continued progress reporter | Lease/batch ID; tracked episode; actual active episode IDs/stages; Speech owner and waiting IDs; stage fractions; exact completed/total units sent to iOS; last unit-change time; last real-work time; heartbeat delay. Sample every five seconds and on owner/stage changes, not every UI tick. |
| Expiration callback | Emit before other work: callback entry time/thread, application state, owner/lease inventory, exact last-reported progress, last checkpoint and result ages, remaining work, cancellation/continuation decision, reason `not_provided` when unknown. Record completion reason and exactly-once gate outcome separately. |
| Stage admission / handoff | Job generation, episode, source transfer ID, commit result, prior/next state, eligibility, owner granting compute, no-owner deferral, successor submission result, waiter attached/detached, Speech capacity acquired/released. |
| Speech session | Session ID; audio identity and duration; requested and actual seek frame; input/output sample rates; first/last input frame and absolute buffer time; raw and normalized first/last result ranges; checkpoint revision/timebase; analyzer/collector cancellation requested/acknowledged; finalize input end; terminal result and duration. No transcript text in ordinary logs. |
| Core ML | Inference operation/release/cache-policy IDs, requested compute units, runtime/foreground state at inference start and failure, resource grant, window index/count, fallback decision and retry eligibility. Do not claim configured units reveal the hardware actually used. |
| Recovery and settings | Retained range and prior-launch closure status; recovered job states and checkpoint revisions; preference change source; callback timing semantics; captured versus legacy training counts. |

At expiration, enqueue a compact priority snapshot and request a bounded writer drain while runtime remains. Do not block the main actor on unbounded disk I/O or delay OS task completion for diagnostics. Preserve default-off lazy payload evaluation, bounded queues/retention, local-only files, redaction, no automatic transmission, explicit user export, and separate training-content inclusion. New diagnostics must not activate Speech/model/network probes simply to collect context.

If truthful aggregate progress still expires while work is advancing, use the new export to distinguish reporter starvation, no viable execution owner, unavailable required resources, cancellation, and ordinary OS revocation. Do not promise immunity from iOS scheduling. Only if app-side evidence is still insufficient, ask the user for an explicitly chosen OS crash/termination report; do not attach to or explore their device, collect a full system dump, or upload logs automatically.

## 7. Execution order and acceptance criteria

1. **Evidence fixtures and targeted diagnostics.** Add minimized synthetic fixtures for these timelines, no original notes/transcripts or private captures. Reader must identify three expirations, two unique GPU-denial incidents, resumed-time regression, and unknown/open boundaries correctly. Add the section 6 events before relying on another reproduction.
2. **P0 resume safety.** Implement explicit timebase/input and checkpoint validation. Tests cover zero/nonzero offsets, middle-of-word overlap, converted sample rates, near EOF, repeated pause/resume, cancellation during consume/finalize/collector, durable-save failure, and mismatched audio. Known landmark times must remain absolute; progress/checkpoints never regress; final stitching has no duplicated/dropped seam; cancellation cannot mark partial content complete.
3. **P0 permitted inference and honest results.** CPU-safe model cache/policy, degraded status and bounded model-only retry. Simulate permission denial and verify no uncalibrated model-only skipping, no transcript deletion, and no false full-analysis success. Compare CPU probabilities and final segments against release parity tolerances; test foreground-to-background transition of an already-loaded model.
4. **P0/P1 ownership, batch progress, and durable handoff.** Deterministic tests where download B completes before A but the drainer selected A; progress must follow useful work in B. Test added/removed jobs, active-slot transfer, two overlapping owners, observer cancellation, last-owner expiry before/after UIKit assertion expiry, foreground return, refused successor, and cold download delivery. Exactly one task completion and no UI update after completion. Pending work remains recoverable; optional chapters cannot block readiness.
5. **P1 chapters and playback lifecycle.** Typed chapter outcomes/backoff and stable player owner/command teardown. Verify guardrail refusal preserves readiness and cannot enter an automatic tight loop. Verify repeated scene construction does not accumulate remote targets or emit false user-setting edits.
6. **P1 diagnostic quality and training provenance.** Reader directory support, span/failure correlation, callback semantics, recovery gaps, and export counts. Run privacy/retention/off-mode tests and manual annotation export checks; legacy/missing/timebase-uncertain labels stay quarantined.
7. **Verification gates.** Run the repository fast verification tier and hosted simulator suite, adding regression coverage above. Simulator tests cannot validate actual Speech asset behavior or device GPU permissions; do not substitute them for device evidence. Record new results rather than reusing the previous logging implementation's passing counts.
8. **User-run device validation, not agent device exploration.** With logging explicitly enabled, queue at least three episodes whose download completion order differs from queue order, background/lock the app, then export after a failure or completion. Separately test an existing nonzero checkpoint and a user-requested pause/cancel. New logs must show actual task units advancing with the active worker, no forbidden-GPU errors, monotonic absolute resumed times, durable pause/restart, and model-consuming detection or clearly explained degraded status. Test background URLSession handoff when naturally delivered; accepted-but-unlaunched discretionary requests are not a failed acceptance test by themselves. Ask for another export only if needed, then allow logging to be turned off.

Done means the confirmed defects are covered by regression tests, the user reproduction has an evidence-backed outcome, and any remaining OS-driven deferral is reported honestly with durable recovery. No main/push, model retraining, device operations, or diagnostic uploads are part of this planning task.
