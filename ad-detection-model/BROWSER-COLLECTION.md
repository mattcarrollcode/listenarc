# Browser backlog collection

Status: implemented queue bridge and experimental adapter; **pilot failed, rollout paused**.
This is not a detached downloader. A connected supported browser session and active
agent orchestration are required. No additional SponsorBlock data is downloaded.

## Local commands

From the repository root, use `ad-detection-model/.venv/bin/python
ad-detection-model/browser_queue.py COMMAND`:

- `snapshot`: freeze eligible pending videos, back up SQLite, disable API acquisition.
- `begin`: start a pilot batch (20 claims / 45 minutes), reconcile interrupted saves.
- `claim --owner OWNER`: claim one job, respecting persisted 60–70 second pacing.
- `checkpoint --owner OWNER --video ID --capture FILE`: save sanitized adapter phase.
- `complete --owner OWNER --video ID --capture FILE`: validate and atomically save capture.
- `recover --video ID --capture FILE`: register a preserved, validated staged capture
  after its browser lease expired; requires the batch to be stopped or expired.
- `fail --owner OWNER --video ID --kind timeout`: record a failed attempt.
- `requeue --video ID --reason reviewed_retry`: requeue one explicitly reviewed
  uncaptured job after stopping the batch; preserves attempts and error history.
- `stop`: prevent further claims; retains artifacts and the original API queue.
- `status`, `audit`, `report`: inspect outcomes, checksums, and rollout eligibility.
- `begin --rollout`: refuse bulk acquisition unless the pilot gate passes.

The API worker must be stopped before `snapshot`; its existing worker lock prevents
simultaneous acquisition. Browser mode also prevents later API worker restarts.
Do not remove cooldowns, manually change accepted states, or restart the API worker
to work around a browser failure.

An expired browser lease does not invalidate a staged capture. Stop the batch, then
use `recover` to revalidate it against the frozen job and register the normalized
artifact. Never bypass lease checks with `complete`, and never requeue a job that
already has a hash-verified artifact.

## Supported orchestration recipe

Read the browser skill and connect through its documented runtime. Create one
task-owned tab. Import `browser_adapter.mjs` in that runtime and invoke
`advanceWithRetry(tab, job, progress)` **once per tool invocation**, beginning with
`{phase:'navigate'}`. Persist its sanitized phase through `checkpoint`. Keep returned
row observations in the active session; after reconnecting, restart DOM observation
from navigation rather than treating saved handles or row windows as live state.

Each job has a three-minute lease. The orchestrator must enforce this deadline,
classify failures with `classifyError`, and call `fail` rather than repeatedly
extending a stalled operation. Transfer only the returned capture into a local
gitignored JSON file, then call `complete`. Never send files to an external service.
Wait for the bridge's cooldown before claiming another job. Stop after a challenge,
disconnect, three consecutive failures, the job cap, or the batch deadline.

For stop/resume: call `stop`, close only the task-owned tab, and later reconnect,
create a fresh tab, and call `begin`. Saved artifacts are reconciled before new
claims. An expired batch can be resumed; a live owner cannot be superseded without
an explicit stop. `data/BROWSER_STOP` is an additional operator stop flag; remove
that specific flag only when deliberately resuming.

### Single-tab pacing

Process exactly one claimed transcript at a time; complete or fail it before
claiming the next. Reuse the same task-owned tab throughout the browser runtime.
Both adapter entry points enforce a shared single-tab navigation gate in addition
to the persistent queue pacing. The gate waits at least 60 seconds after each
navigation finishes or fails before another video load may start. This is more
conservative than 60 seconds between load starts. A fresh runtime also waits a
minute, preventing restart from bypassing the interval. A `cooldown` response
means wait and retry the same navigation, not fail the transcript or open a new tab.
Do not issue direct watch-page `goto` calls outside this gate. Closing/replacing
the task tab requires a fresh runtime and its initial minute of cooldown.

## Data integrity and rollout

DOM captures live in `data/browser-transcripts`, separate from accepted API pairs.
Whole-second starts have null ends. Unknown language provenance remains unknown.
Captures are never automatically training-accepted. Hashes, annotation identity,
timestamp consistency, sponsor-region presence, gaps, and timing tier are audited.
Duplicate normalized transcripts are reported for review rather than merged.

`report` writes local `browser-report.json`. Bulk rollout requires 20 attempted
videos across 10 shows, at least 90% full captures excluding confirmed unavailable
videos, clean audit, no duplicate text, and an evidence-bound manual review file.
After actual control/boundary/stop-resume checks, an operator may create
`data/browser-pilot-review.json` with the report's `evidence_sha256` and true values
for `controls_passed`, `boundaries_inspected`, `stop_resume_passed`, and
`no_unhandled_errors`. Do not create this approval merely to bypass the gate.

Remaining implementation/validation gaps: virtualized-panel scrolling is not yet
proven; current full-span/stable-row checks do not prove no omitted internal rows.
Automatic control alignment, original-language selection, and end-to-end unattended
batch orchestration are not delivered. The older `captureTranscript` entry point
now fails explicitly; its timeout-prone implementation was removed. Empty panels
wait for another snapshot, never fall back to locator evaluation. Transient CDP
timeouts retry the current checkpoint twice without reloading the video; persist
the returned retry counter. Cooldown waiting must happen before claiming a job
where possible so it does not consume the three-minute extraction lease.

September 11 connection check: Chrome is running, but no browser connection is
available. The configured extension is not installed/enabled in the selected
profile and the native-host manifest is missing. Reinstall the Browser plugin
through the app UI and confirm its Chrome extension is installed and enabled.
No new captures were attempted during this disconnected session. The extraction
fix passes offline tests but still needs live verification after reconnection.

## Tests

```sh
ad-detection-model/.venv/bin/python -m unittest discover -s ad-detection-model -p 'test_*.py'
node --test ad-detection-model/test_browser_adapter.mjs
ad-detection-model/.venv/bin/python ad-detection-model/browser_queue.py audit
ad-detection-model/.venv/bin/python ad-detection-model/collect.py audit
```
