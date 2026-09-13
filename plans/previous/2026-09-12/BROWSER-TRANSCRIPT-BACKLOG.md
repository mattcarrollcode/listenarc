# Recover the annotated transcript backlog using the browser PoC

Status: partially implemented; live pilot failed and bulk collection is paused.
See `ad-detection-model/BROWSER-COLLECTION.md` for delivered commands and remaining
gaps, and `ad-detection-model/BROWSER-PILOT.md` for measured results.
Date: 2026-09-09.

## Objective and scope

Retrieve the remaining SponsorBlock-qualified transcripts through YouTube's normal
browser transcript panel, using the successful Chrome proof of concept. Preserve
resume state, provenance, annotation quality, and a clear distinction between
captured text and training-ready timed captions.

The inspected database currently contains **1,025 `pending_transcript` videos** and
**101 accepted pairs**. Freeze the actual eligible backlog at implementation start,
since these counts may change. This phase processes that snapshot only: no new
playlist discovery, SponsorBlock downloads, model training, proxy purchases, or app
changes. Recovering the backlog will not by itself fulfill the 5,000-pair target.

Never force unavailable or ambiguous transcripts into the accepted corpus merely
to empty the queue. Completion means every snapshot entry has a recorded outcome;
report successful retrievals, training-ready pairs, review items, unavailable
videos, and unresolved blockers separately.

## Evidence and constraints

- `ad-detection-model/BROWSER-POC.md` records the successful test on
  `cUxgalB3rkk`. The saved artifact is
  `ad-detection-model/data/browser-poc/cUxgalB3rkk.json`.
- Chrome's normal **Show transcript** panel produced 235 segments with start
  timestamps from 0:00 to 26:27 for a cached 26:32 video. Timestamps were monotonic;
  12 segment starts fell inside its eligible SponsorBlock interval.
- The browser's `exportYouTubeTranscript()` helper incorrectly reported no
  transcript for this sample. Do not use that error as evidence of absence.
- The successful path read rendered `transcript-segment-view-model` elements.
  It did **not** capture a network response or recover exact cue durations.
- The UI exposes whole-second starts. Existing `validate_pair()` requires actual
  cue durations to calculate caption-time and sponsor-region coverage. Filling
  every interval up to the next start would manufacture coverage and is prohibited.
- The configured browser interface supports UI interaction and read-only DOM
  inspection, not a general network-response listener. Do not base delivery on
  unsupported network interception, hidden application state, or cookie extraction.

## 1. Freeze and safely hand off the queue

1. Ask the existing collector to stop gracefully, wait for its current operation
   to finish, and verify that its worker lock is released. Do not erase its
   service cooldowns or per-video errors.
2. Back up SQLite using its backup API and record the source database checksum,
   capture time, collector revision, and quality-policy version. Do not copy a
   live SQLite file without accounting for its WAL.
3. Write an immutable, hashed backlog manifest containing each unique video ID,
   show memberships, cached duration, eligible SponsorBlock UUIDs, and annotation
   payload checksum. Include only rows still pending with valid cached eligibility.
4. Make browser orchestration use the same exclusive acquisition lock. During
   this phase the API collector must not process these rows or overwrite artifacts.
   Reject concurrent starts with a clear message. Status inspection stays usable.
5. Preserve the original API states. Store browser job states in an additive table,
   so a stop or rollback cannot lose or silently reclassify the existing queue.

Suggested table: `browser_jobs(video_id PRIMARY KEY, snapshot_id, state, attempts,
next_try, lease_owner, lease_expires, artifact_path, artifact_sha256, last_error,
updated_at)`. Suggested states: pending, in_progress, captured, accepted_exact,
captured_coarse, unavailable, needs_review, retry_wait, blocked.

## 2. Build a supported browser adapter and local queue bridge

Separate responsibilities:

- **Local Python bridge:** snapshot creation, exclusive lock/leases, job selection,
  file validation, atomic persistence, deduplication, status, and audit.
- **Browser adapter:** obtain a connected Chrome handle using the browser skill;
  create one task-owned tab; navigate, reveal the transcript, and read rendered
  content using documented browser operations.
- **Batch orchestrator:** request one leased job, perform browser steps, and pass
  only the transcript payload and non-sensitive provenance back to the bridge.

Do not assume the Chrome skill runs inside a detached Python process. Initially
run explicit, bounded batches through the supported browser session. Checkpoints
must survive an ended agent turn, closed tab, browser restart, or disconnected
extension. Reacquire a connected browser and fresh tab when needed; do not persist
browser handles as if they were durable identifiers.

Provide local bridge operations for `snapshot`, `claim`, `complete`, `fail`,
`status`, and `audit`, plus a documented stop/resume procedure. Pass artifacts via
local files or tool results, not via an external web service or public upload.
Do not hold a database transaction open during browser interaction.

## 3. Implement the extraction path demonstrated by the PoC

For each leased video:

1. Recheck manifest membership and cached SponsorBlock eligibility before opening
   YouTube. Skip an already completed, hash-verified artifact.
2. Navigate to the canonical watch URL in the task-owned tab. Verify its video ID,
   visible title, and player duration against the cached metadata. Avoid collecting
   an unrelated page after navigation drift. Pause playback when practical.
3. Expand the description using the visible **...more** control. Scroll until
   **Show transcript** is actually in view, obtain a fresh locator/visible-node
   reference, and click it. The PoC experienced layout movement and an unintended
   navigation; never rely on stale coordinates or blindly repeat a failed click.
4. Wait for the transcript panel and populated rows using bounded, observable
   conditions. Distinguish a loading panel from an empty or unavailable transcript.
5. Prefer original, manually authored English if the UI offers it, otherwise
   original generated English. Record the exact visible language/track label.
   If original versus translated status cannot be established, retain the capture
   with unknown provenance and quarantine it from training-ready acceptance.
6. Read only rendered transcript rows: displayed timestamps, segment text, and
   visible chapter/track labels where relevant. Treat chapter headings separately
   from spoken transcript text. Do not collect comments or recommendation panels.
7. Determine whether the panel is fully rendered or virtualized. If virtualized,
   scroll the panel incrementally, accumulating rows until its bottom is reached
   and no new rows arrive. Use bounded scans, preserve order, and deduplicate only
   repeated observations of the same row—not genuinely repeated dialogue.
8. Verify the active video again and save the capture atomically before committing
   its completion state. Do not require continuous video playback to obtain text.

The normal transcript UI is the primary path. The export helper is optional only
if a separate test proves it works and its output retains the required provenance.
Do not repeatedly call the known-failing helper on every video.

## 4. Preserve timing honestly and separate quality tiers

Introduce a versioned browser capture schema, separate from API caption files:

- Video ID, source URL, observed title/duration, show references, snapshot ID.
- Capture time, adapter version, visible track label, original/generated/translated
  status with explicit unknown values when not established.
- Ordered rows with `display_timestamp`, parsed `start_seconds`, and text.
- `timing_kind: display_start_seconds`; `end_seconds: null` unless genuine end
  timing is available through a supported, observed source.
- Source annotation hashes, normalized text hash, completeness observations,
  warnings, and quality classification. Never save cookies, session tokens, or
  authorization headers.

Two explicit outcomes:

**Exact timed caption tier:** If an available supported browser operation exposes
real cue starts/durations and reliable track provenance, preserve that source and
run the existing pair validator unchanged. Only passing records may enter the
existing `pairs/` directory and accepted-pair count. Adapt the audit to understand
the new source while preserving existing API audits.

**Coarse browser transcript tier:** Save successful DOM captures under
`data/browser-transcripts/`, mark them `captured_coarse`, and report them as useful
retrievals but not exact-timing accepted pairs. Validate timestamp parsing, finite
monotonic nonnegative starts, text presence, observed beginning/end of the panel,
and video identity/duration consistency. Flag large internal timestamp gaps,
missing sponsor-region text, unexpectedly short captures, and ambiguous language.
Boundary observations are not a substitute for measured time coverage.

Do not block all retrieval on discovering exact timing. Capture the backlog into
this honest coarse tier while investigating fidelity separately. A future
training design may accept coarse examples for text classification and mask
uncertain sponsor boundaries, but that is a separate reviewed policy—not an
implicit change to this collection task.

No relaxing SponsorBlock vote/lock requirements. Unmarked content remains unknown.
Keep precision flags through export so coarse samples cannot accidentally become
boundary-training gold or precise evaluation labels.

## 5. Resumability, failure handling, and privacy

- Claim jobs transactionally with bounded leases. Expired leases become eligible
  after verifying no active owner remains. A restart reconciles saved artifacts
  before making another browser request.
- Write unique temporary files, fsync, atomically rename, then commit the artifact
  hash/path. Handle crashes both before and after every persistence boundary.
- Use one tab and one acquisition operation at a time. Begin with a minimum of
  60 seconds between video navigations, plus jitter; this is a pilot setting,
  **not** an assertion that YouTube permits that rate.
- Bound each video's extraction time (initially three minutes) and each batch
  (initially 20 videos or 45 minutes). Preserve pending jobs when a budget expires.
- Retry transient UI/navigation errors at most twice per batch with increasing
  delays. Repeated failures across different videos pause the batch rather than
  quarantining every subsequent video.
- A sign-in challenge, CAPTCHA, account warning, or explicit access/rate block
  pauses browser collection and requests user intervention as required by the
  browser skill. Do not rotate accounts, extract cookies, or bypass challenges.
- Distinguish video unavailable, no transcript confirmed in UI, language unsupported,
  unknown language, partial capture, selector/schema change, browser disconnected,
  user interruption, and rate/access block. Unknown errors remain retry/review
  items rather than being mislabeled as permanently missing captions.
- Log job ID, stage, attempt, elapsed time, sanitized exception chain, and observed
  UI outcome. Capture HTTP status/endpoint only if the supported interface exposes
  them; do not invent network diagnostics from DOM results.
- Keep diagnostic snippets limited to the transcript/error panel. Screenshots
  should be exceptional and cropped to the relevant panel, not a dump of account
  details, recommendations, or browsing history. Keep everything local/gitignored.
- Stop closes/releases only task-owned browser resources, preserves artifacts and
  leases, and prevents another job from starting. Never close unrelated user tabs.

## 6. Pilot, tests, and rollout gates

### Offline tests

- Timestamp formats: m:ss and h:mm:ss; invalid/negative timestamps; equal displayed
  starts; discontinuities; chapters mixed with rows; repeated legitimate speech.
- Full versus virtualized panels, overlapping scroll windows, late-loading rows,
  stale navigation, missing language labels, and known export-helper false negatives.
- Quality-tier isolation: start-only data never passes the exact-duration validator
  by synthesizing next-start durations. Unknown language never becomes original
  English through a default value.
- Lease expiry, duplicate browser/API starts, interrupted writes, corrupt artifacts,
  restart reconciliation, retry budgets, stop requests, and preserved old cooldowns.
- Existing collector tests and accepted-pair audit continue passing.

### Live pilot

1. Reproduce the existing PoC through the new adapter.
2. Test 20 pending videos across at least 10 shows, including long episodes,
   multiple sponsor blocks, and videos previously blocked by the Python client.
3. Compare browser captures for up to five already accepted control videos against
   cached API captions, without redownloading those API captions. Account for
   different segmentation; compare content/order and timestamp drift, not row count.
4. Manually inspect beginning/end and sponsor transitions in a representative subset.
   Verify that every saved pilot artifact has a matching ID, hash, and outcome.
5. Gate broader rollout on at least 90% successful full captures among pilot videos
   whose transcript is actually available, no unhandled browser errors, no signs of
   truncated content, and successful stop/resume. Report the denominator and all
   exclusions; this small pilot is not a population accuracy guarantee.
6. If access blocks or critical fidelity errors appear, pause and report them rather
   than launching a larger batch. If exact timing remains unavailable, explicitly
   proceed only as coarse-tier acquisition, with the accepted-pair count unchanged.

### Backlog execution

Process in resumable batches, round-robin across shows: all jobs are already
SponsorBlock-qualified, so the prior annotation-discovery yield ranking is not
needed. Keep useful existing captures and avoid duplicate work.

Report after each batch: snapshot total, captures completed by quality tier,
training-ready additions, unavailable/review/blocked jobs, remaining jobs, shows
covered, last successful capture, current browser state, and next retry time.

Calculate ETA from measured completed captures/hour and the remaining eligible
backlog, separately from exact-pair acceptance. At a hypothetical 1–3 minutes per
video, 1,025 videos represent roughly 17–51 active browser-hours before interruptions.
This is a planning range, not a promise or a background-running capability. Browser
availability and active orchestration must be verified; document any user steps
needed to resume between sessions.

## Deliverables and acceptance criteria

- Versioned snapshot, additive queue migration, local bridge, supported browser
  adapter/orchestration recipe, tests, and start/stop/resume documentation.
- Pilot report with real success rates, fidelity findings, timing-tier decisions,
  measured throughput, and failure details.
- Locally saved, auditable captures for every retrievable snapshot entry; explicit
  outcomes for entries that cannot be retrieved. No silent disappearance of jobs.
- Existing accepted pairs unchanged unless a verified new exact-timing pair is
  deliberately added. Coarse captures never inflate the accepted 5,000-pair metric.
- Final report reconciles every snapshot ID to an outcome and lists any remaining
  external blockers. Do not call acquisition complete while retryable work remains
  without explaining what prevents it.

The API collector has been stopped and its queue preserved. Browser collection
must remain paused until the failed pilot is resolved; acquisition is not complete.
