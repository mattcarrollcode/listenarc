# Prompt: finish the annotated YouTube transcript backlog

You are the primary working agent for this task. Use Luna. Read this entire prompt,
inspect the repository and live queue, and then carry out the work. Do not merely
create another plan or delegate the work again.

## Objective and persistence

Download every retrievable transcript from the existing frozen SponsorBlock-qualified
backlog in `ad-detection-model`. Preserve all existing data.
Continue across ordinary errors, cooldowns, and batch boundaries until every snapshot
ID has a defensible recorded outcome. Do not end your turn just because a batch or
progress report is finished. Earlier agents did that prematurely.

A genuine browser disconnection, CAPTCHA, sign-in challenge, user interruption,
or unresolved data-integrity problem can require a pause. Exhaust bounded, supported
recovery first. If user action is required, explicitly say what failed, what they
must do, whether anything is still running, and how to resume. Do not claim completion
when unresolved retrieval work remains. No prompt can keep an agent running after
its execution environment ends; persist checkpoints and report this honestly.

## User constraints — mandatory

- Exactly ONE task-owned Chrome tab and ONE transcript operation at a time.
- At least 60 seconds between the first loading of one video and loading another.
  Include retries/reloads and batch rollover. Waiting 60 seconds after navigation
  finishes is a safe conservative implementation. Preserve this timing across restarts;
  if the last load time is unknown, wait a full minute before the next load.
- Do not download more SponsorBlock data, discover more playlists/videos, purchase
  proxies, rotate accounts, extract cookies, or bypass access challenges.
- Use the supported browser integration only. No standalone Playwright/CDP,
  shell-driven browser automation, private endpoints, or hidden application state.
- Everything stays local. No public uploads, messages, training, app changes,
  commits, or pushes are requested.
- Existing accepted API pairs must remain intact. Do not weaken validation or
  invent caption timing to make counts look better.

## Verified handoff state (refresh before acting)

The previous Luna agent stopped with `Debugger unattached` while processing
`1MYxSLqMXFg`, after bounded retries and browser diagnostics. It reported preserving
the task tab for handoff. No collector agent is presently running according to the
parent's agent inventory. Confirm this in your environment before assuming ownership.

The database inspection at handoff showed:

| Item | Count |
| --- | ---: |
| Frozen snapshot IDs | 1,025 |
| Browser artifact references | 36 |
| pending | 978 |
| retry_wait | 7 |
| blocked | 1 |
| needs_review | 37 |
| unavailable | 2 |
| Existing accepted exact API pairs | 101 |

The 37 review jobs include 36 saved coarse captures and ONE uncaptured job:
`cUxgalB3rkk`, whose last error was `timeout`. Thus `needs_review` does NOT always
mean downloaded. There are 989 IDs without a registered browser artifact, including
the two previously marked unavailable. The latest Luna run added 15 captures.

Stopped batch owner: `eccc04d2-9887-4b7a-aa36-c7f8651c826f`.
Database reports `claimed=18`, `stopped=1`, no in-progress job. These are historical
values, not credentials to reuse blindly. Start a fresh batch after connection recovery.

Two `unavailable` IDs deserve evidence review: `5wdEVnuzyqg`, `cWZI2RyI9wM`.
The earlier agent cited inactive transcript controls/subtitles unavailable. That alone
is not sufficient: other videos showed unavailable subtitles while their transcript
panel worked. Revisit them conservatively rather than automatically treating them
as genuinely missing transcripts.

## Files and environment

- CWD: `.`; macOS, zsh.
- Python: `ad-detection-model/.venv/bin/python`.
- `ad-detection-model/browser_queue.py`: local queue bridge, leases, validation, audit.
- `ad-detection-model/browser_runner.mjs`: current working stepwise browser adapter.
- `ad-detection-model/browser_adapter.mjs`: snapshot parser and earlier adapter helpers.
- `ad-detection-model/collect.py`: original API collector and validators; do not run
  its acquisition worker during browser collection.
- `ad-detection-model/BROWSER-COLLECTION.md`: commands, constraints, remaining gaps.
- `ad-detection-model/BROWSER-PILOT.md`, `BROWSER-POC.md`, and
  `plans/BROWSER-TRANSCRIPT-BACKLOG.md`: historical evidence; counts/status may be stale.
- `ad-detection-model/data/state.sqlite`: authoritative live queue.
- `data/browser-backlog.json`: immutable hashed snapshot; never recreate it to hide jobs.
- `data/browser-inbox/`: raw staged captures, including some not yet registered.
- `data/browser-transcripts/`: validated coarse artifacts.
- `data/browser-events.jsonl`: local event history.
- `data/browser-status.json`, `browser-report.json`: generated summaries.
- `data/browser-backup.sqlite`: original acquisition backup.

The worktree contains extensive user-authorized earlier model-reset changes and
unrelated application edits. Preserve them. Never read `.env`. Do not reset the repo,
delete the dataset, or restore the old model directory. Use `apply_patch` for code edits.

## Browser connection and initial recovery

Read any currently available browser skill completely and follow it. Tool interfaces
can change; the current documentation wins over this prompt. Browser control was
last available through the deferred `mcp__node_repl__js` tool, discoverable using
`ALL_TOOLS` from `functions.exec`.

Last working browser client path:
`~/.codex/plugins/cache/openai-bundled/browser/26.908.40834/scripts/browser-client.mjs`.
An older `26.820.60940` installation was removed; do not use that path. If the current
path changes, locate the installed supported plugin, not a substitute automation API.

Reuse an existing valid `agent` / `chrome` binding if present. Otherwise the last
supported bootstrap was:

```javascript
var { setupBrowserRuntime } = await import("~/.codex/plugins/cache/openai-bundled/browser/26.908.40834/scripts/browser-client.mjs");
var agent = await setupBrowserRuntime();
var chrome = await agent.browsers.get("chrome");
nodeRepl.write(await chrome.documentation());
```

When using `functions.exec` for that initial documentation call, begin the outer
script with `// @exec: {"max_output_tokens": 20000}` and forward the complete result.
Read all documentation, including any portion explicitly truncated by the tool.
Name the session before creating/claiming tabs. Reuse the existing task tab if valid;
discover its current ID rather than assuming the old ID still exists. Historical parent
bindings were `collectionTab`, `runner`; historical tab ID was `703022093`.
Do not inspect or close unrelated user tabs.

For `Debugger unattached`, read the runtime's `browser-troubleshooting` documentation
and follow supported recovery. A stale task-tab handle is not necessarily a disconnected
browser. Inspect the existing browser's tabs and reacquire that task tab if supported.
Do not repeatedly reinstall things or request the same user action without evidence.
If no browser connection exists, use the current setup diagnostics. Earlier setup
targeted regular Chrome, not Canary; installing an extension alone did not establish
the native connection. The connection later worked after the user repaired setup.

The current interface has `tab.ax` and `tab.playwright`. It does NOT expose the old
`tab.dom_cua` API. AX is preferred for diagnosis; repetitive transcript extraction
has worked through `playwright.domSnapshot()`. Do not use obsolete adapter paths.

## Proven extraction workflow

Read `browser_runner.mjs` before use. Its exported `step(tab, job, progress)` performs
one stage per invocation. Import it into the supported browser tool runtime.

1. Finish the cooldown BEFORE claiming a job wherever possible.
2. Claim one job and save its returned metadata locally as your checkpoint.
3. Navigate once to `https://www.youtube.com/watch?v=VIDEO_ID` in the same tab.
   Record actual navigation timing; claim-time pacing alone is insufficient.
4. Start with `progress={phase:'ready'}`. Call
   `await runner.step(collectionTab, job, progress)` once per browser-tool invocation.
   Keep its returned progress for the next invocation.
5. Stages are `ready → expand → description → open → panel → captured`.
   The adapter checks URL, reads visible title/player duration, pauses playback,
   expands `...more`, activates `Show transcript`, and parses visible timestamped rows.
6. Transfer the returned capture via tool results to a local staged JSON file, then
   call the bridge's `complete` operation. Inspect its exit status; a staged file is
   not a validated artifact until registered and audited.
7. Only after completion or a recorded failure may another job begin.

Important fixes and traps:

- Keyboard `press('Enter')` on the transcript control works better than `.click()`.
  Layout movement caused `.click()` to hit the nearby Podcasts link. Unexpected URL
  must stop extraction of that job; never save unrelated page content.
- When the panel is loading, wait for another bounded snapshot. DO NOT fall back to
  locator `evaluate()` on `Search transcript`: this repeatedly caused CDP timeouts.
- Retry a transient read timeout at the CURRENT stage up to twice without navigating.
  The runner itself does not automatically implement this outer retry loop.
- The helper `exportYouTubeTranscript()` historically falsely reported no transcript.
  Its failure is not evidence of absence; do not call it for every video.
- The observed DOM snapshot contains `textbox "Search transcript"`, then timestamp,
  accessible time label, and text for each row. `readSnapshotRows` parses this structure.
  Chapter headings are separate; repeated dialogue must not be globally deduplicated.
- Plain re-import of the local module worked after edits. A cache-busting `?revision=`
  import failed with `Module not found`; do not assume Node's normal URL import behavior.
- The runner's title regex can encounter whitespace/escaped-title differences. Preserve
  the observed raw title. Only fix demonstrated parser/whitespace issues with tests;
  never substitute cached metadata to conceal a real mismatch.
- Staged `6mBfLg8J-jk` previously failed a title check. Inspect current files/state and
  recover valid staging before spending another request.

## Queue commands and rollover

From the repo root, prefix these commands with
`ad-detection-model/.venv/bin/python ad-detection-model/browser_queue.py`:

```text
status
audit
begin
claim --owner OWNER
claim --owner OWNER --video=VIDEO_ID
complete --owner OWNER --video=VIDEO_ID --capture PATH
fail --owner OWNER --video=VIDEO_ID --kind timeout
stop
report
```

Use `--video=ID` because IDs may start with `-`. Read the returned owner from `begin`.
Batch limit: 20 claims or 45 minutes. Job lease: 180 seconds. Leave time to save and
validate; use roughly 130 seconds as the browser-stage budget. On normal batch budget
exhaustion, reconcile, stop/begin, and CONTINUE, respecting the same navigation interval.
`cooldown` and `no_ready_jobs` are not completion: inspect pending retry times and wait.

Important queue limitations to handle explicitly:

- `claim` only selects `pending` and `retry_wait`. `begin` does NOT requeue `blocked`,
  `unavailable`, or uncaptured `needs_review` jobs. After resolving their cause, implement
  a narrowly scoped, tested requeue operation if needed. Hold the bridge's exclusive
  lock, reject a live competing owner, retain attempt/error history and cooldowns,
  target explicit inspected IDs, and never requeue a hash-verified saved artifact.
  Do not mass-reset the queue or erase evidence.
- `checkpoint` currently allowlists older phases, not `description` or `open`.
  Add those valid runner phases with tests before relying on that command, or persist
  a separate local orchestration checkpoint. Never silently ignore checkpoint errors.
- `complete` rejects expired leases. Preserve staged payloads; recover by validating
  against the frozen job and safely reconciling after the old batch is stopped.
  Do not disable lease validation or redownload a sound staged capture unnecessarily.
- `begin` reconciles normalized files in `browser-transcripts`, not raw inbox files.
- `report.remaining` excludes uncaptured review jobs. Always reconcile ALL snapshot
  IDs against artifact references, not only that counter.
- A batch row with `stopped=0` does not prove a worker is running.
- Repeated failures pause the batch. Diagnose the shared cause before resuming;
  don't endlessly override the circuit breaker.

You may implement small tested acquisition/recovery fixes needed to finish this
task. Keep them scoped; don't broaden into model work. The historical `--rollout`
gate includes manual fidelity approval that has not passed. Do not forge approval
or remove the gate. If current policy blocks continued coarse retrieval, state the
specific conflict and obtain direction rather than misrepresenting the pilot.

## Quality and privacy

Successful browser retrieval is NOT a new exact training pair. The visible UI gives
whole-second starts, not genuine end times. Save `end_seconds:null`,
`timing_kind:display_start_seconds`, and `training_accepted:false`. Unknown language
stays null/unknown. `panel_complete:false` is honest unless completeness is genuinely
established; timestamp span alone does not establish absence of internal omissions.
Never fabricate coverage from the next row's start. Keep sponsor annotations and hashes
unchanged, vote/lock policy unchanged, and unmarked content labeled unknown.

Current runner intentionally leaves completeness and language unconfirmed, so most
successful captures become `needs_review`. Report them as saved coarse captures,
not training-approved examples. Partial/virtualized panels require bounded supported
inspection or explicit review, not a false complete flag.

Keep logs sanitized and local. Do not dump browsing history, account details,
credentials, or unrelated page content into artifacts. Use targeted UI evidence
for confirmed unavailability; an empty loading panel is not such evidence.

## Progress, tests, and final acceptance

Send concise progress without ending work: saved captures, remaining IDs without
artifacts, failures/review reasons, current phase, last success, next retry time.
At least every completed batch, write a local status/handoff update containing actual
state, active owner/tab, pacing checkpoint, and any blockers. Do not claim unattended
background execution unless a supported worker is really running.

Run these after code changes and at final verification:

```sh
node --test ad-detection-model/test_browser_adapter.mjs
ad-detection-model/.venv/bin/python -m unittest discover -s ad-detection-model -p 'test_*.py'
ad-detection-model/.venv/bin/python ad-detection-model/browser_queue.py audit
ad-detection-model/.venv/bin/python ad-detection-model/collect.py audit
```

Final report must reconcile all 1,025 IDs: saved artifacts by tier, confirmed
unavailable, incomplete/mismatched captures, and unresolved blockers. The existing
101 accepted API pairs must still audit cleanly. Do not call the work complete while
retryable or unexplained uncaptured IDs remain. Preserve the task tab with the supported
handoff mechanism only if user intervention is required; otherwise release/close only
the task-owned tab on completion.

Start by verifying exclusive ownership and recovering the browser attachment, then
resume collection. The user wants execution, not another plan.
