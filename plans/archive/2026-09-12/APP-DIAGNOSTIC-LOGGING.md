# App-wide diagnostic logging and explicit local export

Date: 2026-09-04

Baseline: `c4ebe67fe305253ddc7e9ee545d26cdc621b4243`
Status: implemented. See [usage, event catalog, and privacy contract](../../../docs/diagnostics.md) and [implementation evidence](APP-DIAGNOSTIC-LOGGING-IMPLEMENTATION.md). Natural device background failures remain undiagnosed until the user provides a capture; implementation did not change scheduling policy or access a physical device.

## 1. Purpose and non-negotiable requirements

Implement logging that lets the user reproduce a problem during normal use, explicitly export a self-contained file, and give that file to a developer for offline investigation. The first target is the background download → transcription → ad-detection failure, but instrumentation must cover every major app workflow in this implementation. Do not require a debugger, automated device interaction, a developer account connection, or a server to collect useful evidence.

- **Default off:** Settings → Developer → “Enable diagnostic logging” is off on new installs and upgrades unless the user explicitly enabled it. The preference is device-local, survives relaunch/background launch, and is never remotely enabled or synced between devices.
- **Local only:** no telemetry SDK, upload endpoint, analytics/crash-report delivery, remote log viewer, automatic mail, cloud container, or scheduled sharing. Logging code has no network transport. App-private captures and export staging files are excluded from app-managed sync and device/cloud backup where supported.
- **Explicit export only:** “Export diagnostic logs…” builds a file locally; only the user's subsequent Save/Share choice makes it available outside the app. Never choose a recipient or share automatically. Explain that a user-selected cloud Files destination or third-party share extension is outside the app's control.
- **Negligible disabled cost:** a cached concurrency-safe enabled check before payload construction; no diagnostic tasks, timers, file writes, encoding, hashing, stack capture, device polling, database scans, transcript copying, or network probes while off. Do not claim literal zero instruction overhead; measure the gate and prove expensive work is absent.
- **Broad coverage:** instrument service boundaries and meaningful user actions throughout the app, not just the background scheduler. Capture failures, successes, canceled operations, denied admission, and missing prerequisites so absent events have interpretable context.
- **Training-useful annotations:** while enabled, log committed manual ad corrections, their revisions/reversals, and the transcript/prediction context needed to interpret them. Do not upload or train on them automatically. Disclose this content at enablement and export.
- **No behavior fixes hidden in instrumentation:** do not refactor scheduling, change cancellation policy, tune the detector, or perform experiments on the user's device as part of this plan. Instrument the current behavior first. Small annotation identity/persistence-result changes needed to record truthful labels are in scope and need regression tests.

Turning logging off stops collection immediately. Existing captures remain available to export or delete; this is clearly stated next to the toggle. Disabling logging does not erase normal app data or stop ordinary annotation saving. No events from the disabled period are reconstructed and presented as contemporaneous logs.

## 2. Current code and gaps

Paths below are relative to `app/ListenArc` unless noted otherwise.

- `Sources/BackgroundRunHistory.swift` stores only the latest refresh/processing summary; it cannot reconstruct a failed chain or distinguish request submission from actual execution.
- `Sources/BackgroundScheduling.swift`, `BackgroundRuntime.swift`, `BackgroundDownloader.swift`, `Pipeline.swift`, and `Transcription.swift` span the chain. Their separate tasks/continuations require shared correlation IDs, not just extra error strings.
- `Sources/Pipeline.swift` commonly surfaces `localizedDescription`; the underlying error domain/code, stage substep, runtime context, and preceding events are needed to diagnose Speech versus lifecycle versus persistence failures.
- `Views/SettingsView.swift` already has a Developer section and an explicit annotation export. Extend this section rather than adding a hidden developer gesture or separate app.
- `Sources/Export/AnnotationExport.swift` schema 2 includes manual corrections, predictions, provenance, and nearby transcript excerpts. Reuse its validated extraction concepts, but do not copy its raw feed URL/GUID fields into diagnostic exports without sanitation.
- `Views/AnnotationView.swift` saves missed-ad and not-an-ad annotations. Toggling an override back to `.none` does not remove the older not-an-ad annotation row. A row dump alone is therefore not a reliable history or final training label. Log action/revision/reversal semantics and successful persistence separately.
- Existing simulator background tests use fixtures; neither those results nor new log events should be described as proof of actual device Speech execution.

Implementation starts with an inventory of every `Logger`, `OSLog`, `print`, persistence operation, network boundary, and user-action entry point under `app/`. Route app-owned diagnostic output through the opt-in gate, including current verbose console output. Normal durable app state (preparation intent, retry counts, annotations, last-run summary) remains operational data, not a second always-on diagnostic stream. Platform/framework logs outside the app's control are not claimed to be disabled or exported.

## 3. Settings and user workflow

The Developer section contains:

1. **Enable diagnostic logging** toggle, default off. First enablement explains: local storage only; bounded size; possible performance cost while enabled; episode activity and ad corrections with nearby transcript text may be included; nothing leaves the app without export. Persist the user's affirmative choice before starting capture.
2. **Capture status:** On/Off, start time, retained date range, storage used/limit, dropped-event count, and a visible warning if capture failed or was truncated. Derive this from writer metadata, not repeated directory scans.
3. **Mark a problem…:** optional short user note plus an immediate context snapshot while logging is on. Warn against entering secrets; the note is user-authored export content. This marker gives us a timestamp for “transcription stopped here.”
4. **Export diagnostic logs…:** pick retained range (default all retained), see size and content summary, and prepare a unique local archive. Annotation/training records are included by default, visibly disclosed, with an option to exclude their transcript/label payloads when sharing diagnostics only. Show the exact selected content before presenting Save/Share. Export does not enable logging.
5. **Delete diagnostic data…:** confirmation, deletes captures, training sidecars, capture identifiers, and app-owned export staging files. Does not delete actual episode annotations, transcripts, downloads, or user-saved copies. Say explicitly that already-shared copies cannot be recalled. If logging is on, disable it as part of this operation so deletion is not immediately undone by new writes.

Export and deletion remain usable while logging is off. “No logs recorded; turn logging on before reproducing the problem” is preferable to an empty successful-looking export. An export failure clears any stale share URL and cannot accidentally offer an older archive.

User instructions: enable logging → use the app normally and reproduce → optionally mark the problem → disable logging → export → manually provide the file. Do not ask the user to let an agent control the device to gather this evidence.

## 4. Event schema and correlation

Use typed, versioned events, encoded as one JSON object per line. Unknown event types/fields must remain readable by newer/older analysis tools. Define a stable event catalog, field units, privacy class, emission site, and terminal outcomes in `docs/diagnostics.md`.

Common envelope:

- Schema version, event name/version, severity, subsystem, event ID, writer sequence, wall-clock UTC time, monotonic process-relative elapsed time, process-launch ID, capture-session ID, and app version/build/source identity.
- Correlation fields where applicable: operation ID, parent operation ID, episode reference, feed reference, preparation generation, stage attempt ID, transfer/session task reference, scheduler request ID, actual runtime-grant ID, transcript revision, analysis revision, and model/policy release identity.
- Result: started/succeeded/failed/canceled/paused/skipped/queued/refused/unknown; explicit reason; duration; lightweight counts/progress; structured sanitized error. Never infer success solely from a function returning or the process still being alive.
- Context references to bounded snapshots rather than repeating expensive device or episode data in every event. Missing fields distinguish unknown, unavailable, redacted, and not applicable.

Generate capture-scoped references without exporting device identifiers, raw private feed URLs, or authorization-bearing GUIDs. Persist a transfer/operation correlation mapping only while recording so a background relaunch can join an earlier transfer. When logging is enabled mid-operation, create an observed-operation snapshot marked `start_not_observed`; do not invent a start event. Across relaunches use wall time plus launch IDs and causal relationships; monotonic clocks and sequence numbers alone do not order different processes.

Snapshots on enablement, process launch while enabled, meaningful lifecycle/prerequisite changes, explicit problem marks, and export (marked export-time): app/OS build, device hardware class without unique identifiers, relevant feature flags/preferences, foreground/background state, protected-data availability, low-power/thermal/charging state when available, locale/asset state already known to services, runtime grants actually tracked, pending preparation counts, and relevant model/resource versions. Do not enumerate the entire library on every event or load a model/query Speech solely to satisfy logging.

Structured errors preserve domain, numeric code, operation/substep, sanitized description, bounded underlying-error chain, and allowlisted fields such as HTTP status, timeout category, retry delay, and model/Speech failure category. Never serialize arbitrary `NSError.userInfo`, headers, response bodies, or full paths. Unknown fields are omitted with a redaction marker. Logging failures must not recursively log themselves.

## 5. App-wide coverage matrix

Every row requires success, failure, cancellation/skip reasons, and correlation tests where applicable. Instrument owners once; views should emit user intent without duplicating service outcomes.

| Area / current owners | Required evidence |
|---|---|
| Launch/lifecycle: `ListenArcApp`, `BackgroundAppDelegate`, `RootView` | Launch reason when available, scene changes, session restoration, handler registration results, context/store readiness, protected-data changes, foreground catch-up begin/end. Distinguish observed OS termination facts from an unexplained prior-session gap. |
| Scheduling: `BackgroundScheduling`, `BackgroundWork` | Request identity/type/origin, user action versus automation, earliest time, network/power/resource constraints, slot assignment, submission result/error, pending-request snapshots when already queried, actual handler launch, provider failures, resubmission and its reason. Never equate submitted with launched. |
| Runtime: `BackgroundRuntime`, `ContinuedTaskSession` | Grant/assertion acquire/arm/invalid/expire/release, active owner IDs and count, application state, task completion success and reason, completion-gate winner/ignored late completion, cancellation propagation. Capture the current policy decisions without changing them. |
| Download: `BackgroundDownloader`, `DownloadStore` | Start/adopt/deduplicate, transfer and background-session references, safe request identity, response status/MIME/expected bytes, sampled received bytes, transport errors, file validation/staging/commit, continuation present/resumed, durable attachment save, in-flight clear, reconciliation, event-batch completion and successor submission. Record each side of the live-process versus cold-relaunch handoff. |
| Preparation: `Pipeline`, `PreparationCoordinator`, stage services, progress presenter | Durable intent, admission/duplicate/queue/promotion, capacity acquire/release, generation changes and stale callback rejection, stage entry/exit, checkpoint and artifact revisions, cancellation source, pause/failure/retry eligibility and counters, before/after durable state. Record whether the stage began with foreground/runtime ownership or just download-delivery execution. |
| Speech: `Transcription`, language preference | Requested/resolved locale, supported/reserved/installed status from normal API calls, reserve/release/install request start/end/error, analyzer construction, audio-open/format/duration/seek, analysis start/return, first-result latency, sampled result counts/time range, checkpoint requested/committed, finalization and collector completion/error/cancel, stall observations, stitch seam counts, final transcript commit. Preserve actual Speech domain/code and last completed substep. No full transcript in ordinary progress events. |
| Ad detection: `AdModelStore`, adapter/detector, pure engine caller, `Pipeline` | Release selection/validation/activation/rollback, compile/load/cache hit/identity, configured compute units (do not claim actual hardware used unless known), policy availability, transcript input revision/count, token/window/truncation counts, inference timing/errors, lexical/model/fused block counts and rejection categories, fallback/calibration decision, persist outcome, output provenance and ready-state transition. Detailed prediction context belongs in deduplicated training artifacts, not per-token logs. |
| Chapters/transcript: `Chapters`, `TranscriptDocument`, transcript views | Availability/asset/preflight outcomes, snapshot revisions, generation start/end/error, stale/deleted-result rejection, transcript decoding failures and document counts, navigation/seek targets as numeric times. No routine transcript-text logging. |
| Playback: `Player`, transport, policy, persistence, Now Playing | User play/pause/seek/speed intent versus observed playback, item generation/load/stall/recovery, interruption/route category, remote commands, queue advance/completion, saved/restored position, skip decision and block identity, undo skip, stale callback rejection. Sample progress; never log every audio frame or periodic playhead tick. |
| Feeds/search/OPML: discovery, feed service/parser/refresh, `AddPodcast`, `OPML` | Operation/request correlation, safe host/status/timing/response byte counts, cancellation/timeout/parse outcome, fetched/inserted/merged/skipped counts, import summary, security-scoped access result, cleanup ownership decision. Search query text and raw XML/feed contents are not needed; log query length/result counts. |
| Automation/queue/library/settings: `Automation`, views, `AppPreferences` | User intent and affected opaque entities, setting before/after for allowlisted values, queue mutations, eligibility decisions, latest-N/retention actions, processing retry decisions, cleanup requested/completed/refused and artifact counts. No arbitrary UI text, clipboard contents, or keystrokes. |
| Persistence/repository/models | Operation name/ID, duration, save/migration result, affected entity counts/revisions, rollback/recovery outcome, decoding errors, missing file versus stale artifact distinction. Never dump the database. Logging errors cannot fail a successful business operation. |
| Manual annotations and exports | Creation/edit/reversal/delete/override/undo intent, commit result, stable annotation/prediction IDs, action revision, training snapshot reference; export options/range/counts/bytes/result, share UI outcome if observable (not assumed receipt), cleanup. Include diagnostic export failures without recursive capture. |

## 6. Background-failure evidence checklist

A single exported capture must let us answer these questions, or explicitly show why evidence is unavailable:

1. What initiated preparation, which episode/generation was involved, and was its intent persisted?
2. Which background requests were accepted/refused, and which actually launched? Was there any valid tracked grant at Speech startup? Did only a short delivery/assertion window exist?
3. Did download bytes finish, validation succeed, the database attach the correct file, the continuation resume, URLSession completion run, and a successor get submitted? In what causal order?
4. Was transcription waiting for capacity, locale resolution/reservation, model installation, protected data, audio opening, analyzer startup, results, checkpoint persistence, or finalization?
5. What was the exact sanitized framework error and underlying code? If there was no error, when was the last progress/checkpoint event and which grant/cancellation/lifecycle event followed?
6. Did a short assertion expire while another task was active? When did the last grant end? Which waiter or owner canceled which job? Did the transcription slot get released?
7. Did the transcript complete and save? Was detection admitted, model/policy loaded, inference completed, and ready state durably stored? If not, what is the last observed boundary?
8. Did later launch/retry resume the checkpoint or restart? Did the UI state match persisted artifacts? Did a logged “completed” processing pass actually advance any episode?

Add a user-generated problem marker to align the trace with the symptom. Logging cannot guarantee capture of an abrupt termination's final instructions, OS scheduler internals, or Speech framework internals; report truncated/open operations and unknown termination cause rather than inventing an explanation.

## 7. Manual annotations as usable training evidence

Keep diagnostic event metadata and training payloads in separate, joinable archive files. Capturing label history is part of logging while enabled, not a new automatic training/upload mechanism.

1. Add stable annotation/action IDs and revision links where missing. Record create, adjust bounds/category, reject prediction, undo/revert, and delete/tombstone. Include user versus detector/model origin and the affected prediction ID. Actual UI confirmation must be distinguishable from untouched predictions; untouched never means confirmed.
2. Emit committed labels only after the corresponding persistence operation succeeds. Record a failed attempt as a diagnostic event, not as a training example. Re-read/project authoritative state when necessary. Logging enqueue/disk failure cannot prevent a user correction from saving normally; surface any capture loss.
3. Snapshot action-time context as immutable, deduplicated artifacts: episode reference and measured duration; audio/enclosure revision using existing identity where possible; transcript revision/language and bounded timestamped excerpts around the corrected interval (initially ±60 seconds); affected detector predictions, original and current bounds/review, detector/model/policy/build/release identity, analysis revision, and action timestamp. Reuse validated `AnnotationExport` span handling and provenance mapping.
4. Do not hash whole audio or copy whole transcripts on every annotation. Compute bounded context only after the enabled gate; do so at the semantic owner while relevant immutable data is available. Store context hashes/references so identical revisions are written once. Cap anomalously large excerpts and mark truncation/missing context explicitly.
5. Preserve reversals so the offline reader can derive current effective labels. A reverted not-an-ad action must not survive as a negative training example merely because an old annotation row exists. Existing historical rows whose final intent cannot be reconstructed are marked `legacy_snapshot`/`needs_review`, never silently treated as current action history.
6. At enablement, capture new actions going forward; do not scan or duplicate all historical annotations. Offer an explicit export option “Include existing saved annotations” (default off), reusing the current exporter with clear legacy/snapshot provenance. This is a user-requested snapshot, including while logging is off, not evidence that past actions were logged.
7. If transcripts are later cleaned up, retained action-time excerpts remain interpretable until diagnostic retention/delete removes them. Deletion of an episode should remove its retained sensitive training sidecars and leave only a sanitized diagnostic tombstone; a previously shared file cannot be recalled. Logging retention must not become an indefinite shadow copy of deleted user content.
8. The export preview states that training payloads contain manual labels and nearby podcast transcript text. Excluding training payloads omits those excerpts/labels/context from the diagnostic archive, leaving only safe counts/action result metadata. The existing explicit annotation-only exporter remains available and is not silently replaced.

Schema validation checks finite ordered spans, episode-duration consistency, context/provenance joins, annotation revision ordering, duplicate actions, tombstones, missing transcript context, and unknown review status. Provide fixtures for missed ads, false positives, adjusted boundaries, undo, repeated toggle, save failure, old annotations, deletion, redetection, and transcript replacement. The offline training reader must reject or quarantine ambiguous records rather than label them by guesswork.

## 8. Storage, concurrency, and performance

Proposed owners: `Sources/Diagnostics/DiagnosticSettings.swift`, `DiagnosticEvent.swift`, `DiagnosticRecorder.swift`, `DiagnosticStore.swift`, `DiagnosticRedaction.swift`, and `DiagnosticExport.swift`; an annotation capture adapter should share validated extraction with `AnnotationExport` rather than duplicate its logic. Names can change; ownership requirements cannot.

- Use one lightweight recorder entry point accepting a lazy typed payload. Check a cached thread-safe flag before interpolation, task creation, or accessing model relationships. Snapshot only immutable Sendable values at each service's actor boundary; the writer must never read live SwiftData/UI objects off actor.
- Use a bounded producer queue and one serial writer. Initial limits: 1,024 queued events, 16 KiB ordinary event maximum, 2 MiB rotating segments, 25 MiB total capture budget including training sidecars, and seven-day retention. Reserve a small fraction for lifecycle/errors/annotation metadata; under pressure coalesce/drop repetitive progress first. Hard bounds still apply to critical events; expose dropped counts and incomplete training context.
- Batch writes (initial target: up to one second or 64 events), with bounded flushes at existing lifecycle/checkpoint opportunities. No timer survives disablement, no logging-only background grant, no scheduled wakeup, no synchronous per-event filesystem write, and no log collection in audio/render callbacks. Flush cannot delay URLSession completion or OS expiration handling indefinitely.
- Sample numeric progress at most once per five seconds per operation, plus stage/checkpoint/terminal events. Always log semantic transitions once; aggregate per-word/per-window/per-frame detail into counts. Never fabricate progress or change scheduling priority for logging.
- On disable, close the producer gate first, invalidate its generation, unregister diagnostic-only observers, discard queued payloads, and cancel scheduled flushes. Barrier with the writer so no late producer can append into a later capture; an already executing bounded write may finish before disable returns. No disable event is required after the gate closes.
- Rotate/expire only while the recorder is enabled or the user explicitly manages/exports retained data; no off-state maintenance task. On next access, enforce retention before export. Delete orphaned sidecars with their segments; preserve event-to-context joins or explicitly mark missing context.
- Use app-private, backup-excluded storage and preserve appropriate data protection. If files are unavailable while locked, retain only a bounded in-memory queue, then record gaps when possible. Do not weaken protection to make logging work. Disk full, permission errors, serialization failures, and writer overload degrade capture, not playback/preparation.
- Recover valid JSONL prefixes after interrupted writes; preserve original bytes in the archive and report incomplete trailing records. Record a process-open marker and observed lifecycle endings, but never call every missing close marker a crash. Export hashes and a manifest detect incomplete/corrupt packages.
- Export is an explicit potentially expensive operation with progress/cancel, bounded streaming, one in-flight export, and preflight disk checks. Snapshot closed segments plus a bounded active-segment cutoff without stopping normal app work. Do not load the complete archive/transcript corpus into memory.

Performance gates: while off, tests demonstrate zero payload evaluation, diagnostic queue activity, timers, file creation/writes, and extra database/asset queries. Benchmark the disabled call against the pre-instrumentation baseline. While on, target under 2% added wall-time in deterministic preparation/playback fixtures, bounded recorder queue memory (initial target under 4 MiB, excluding explicit export), and no user-visible playback stalls; publish measurements and investigate misses rather than hiding overhead. Simulator results are not energy measurements. The user may collect optional hardware traces manually; no device automation is required by this work order.

## 9. Export format and offline tools

Produce `listenarc-diagnostics-<UTC>-<random-id>.zip` using a maintained archive implementation available to the project or a narrowly justified dependency, with no networking. The archive contains:

```text
manifest.json                  schema, range, build, counts, hashes, limits/gaps
events/*.jsonl                 correlated diagnostic events
snapshots/*.json               referenced sanitized runtime/context snapshots
training/annotations.jsonl     optional action/revision records
training/context/*.json        optional deduplicated excerpts/predictions/provenance
README.txt                     units, privacy notes, known gaps, reading instructions
```

Use unique staging/destination paths and atomic publication; never overwrite or fall back to a stale archive. Limit retained export staging to one completed archive plus one in-progress export. Keep the active shared file alive for the share lifecycle, remove app-owned staging after completion/cancellation when safe, and clean stale staging on the next explicit export/delete operation. Do not alter files the user saved elsewhere.

No automatic raw feed URLs, enclosure query strings, cookies, auth headers, purchase/account tokens, full paths, audio, full database, or full transcript dump. Use opaque references for joins. Sanitize error messages before disk, not just at export. User notes and deliberately included transcript excerpts are disclosed content, not guaranteed secret-free. Test with private/tokenized feeds and synthetic secrets. Avoid unsalted hashing of guessable URLs as a claim of anonymization; use capture-scoped opaque mappings and exclude mapping secrets from exports.

Add an offline read-only CLI under `scripts/diagnostics/` that uses only local input and can validate a package, summarize failures/gaps, render an episode/operation timeline, report open stages and request-to-launch delays, and materialize effective annotation labels with provenance. It must not contact any server or start training. Treat archives as untrusted: cap sizes/record depth, reject traversal/symlinks, avoid unsafe extraction, and tolerate unknown versions/events with clear warnings. Provide a command example in the generated README and a synthetic sample archive/fixture without user data.

## 10. Implementation milestones and acceptance tests

1. **Schema/privacy/performance foundation:** event catalog and ownership inventory; setting default/migration; lazy no-op recorder; typed sanitation; bounded store/rotation and recovery. Tests include enable/disable races, off-state cost, concurrent actor callers, overload, disk-full, locked storage, corrupt tail, and no secret persistence. Gate all existing app-owned diagnostic console paths.
2. **Settings/export/offline reader:** toggle/status/marker/delete/preview/explicit share; unique archive publication, cancellation, stale-file prevention, backup exclusion, content selection, and safe CLI validation. Test that enabling/relaunch/expiration never calls a network transport or presents sharing, and export preparation itself performs no upload. Document a source/dependency audit for this guarantee.
3. **Background chain instrumentation:** every boundary in section 6, including Speech substeps and current runtime/cancellation policy. Use injected/fake event sinks to assert causal relationships for live download delivery, cold relaunch, refused/queued requests, expiry, missing assets, save failure, and transcript-to-detection handoff. Do not fix the underlying scheduling decisions during this milestone.
4. **Remaining app coverage:** implement every row in section 5 and a coverage checklist mapping event names to production call sites and tests. Include feed/OPML errors, playback interruption/skip/undo, retention, chapter unavailability, model activation rollback, and persistence/export failures. An uninstrumented major workflow is not “follow-up.”
5. **Annotation capture:** revisioned committed actions, immutable context, export projection and effective-label reader; replay undo/revert/save-failure fixtures and compatibility tests for schema-2 annotation-only exports. Logging-off annotations still save normally with no diagnostic copies.
6. **Verification/handoff:** run `scripts/verify.sh fast` and `scripts/verify.sh simulator`; add diagnostics Swift and offline-reader tests to appropriate tiers. Record actual results and measured overhead. Provide a short user reproduction/export checklist and an example timeline that answers the background-failure questions from synthetic fixtures.

Completion means the app ships a default-off, local-only recorder/export path, all major workflow coverage, truthful training annotations, a working offline reader, and tests for privacy and bounded overhead. It does **not** mean the background-processing bug has been diagnosed or fixed. The next step is for the user to enable logging, reproduce normally, and explicitly provide an export; use that evidence to propose targeted fixes. No device exploration, background behavior overhaul, model training, or automatic data delivery is part of this plan.
