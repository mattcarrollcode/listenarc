# Silent background preparation

Date: 2026-09-13, revised the same day. Scope: downloading, transcription, ad
detection, and chapters as one system. Builds on the guarantees in
[BACKGROUND-PREPARATION.md](previous/BACKGROUND-PREPARATION.md) and reverses its
§3.5: the app no longer uses continued-processing tasks at all.

## Goal

- Opening the app finds what you asked for fully ready: audio, transcript, ads,
  and chapters.
- Background work never shows a notification or Live Activity. That includes
  **Prepare now**, even if you leave the app before it finishes.
- The app prepares only what you asked for, directly or through your settings.
  It does not guess.
- The measure is **ready at open**: the share of requested episodes fully ready
  when the app becomes active.

## What happens today

- **Queueing an episode triggers a Live Activity.**
  - `EpisodeAutomation.queue`, `BackgroundWork.prepareNow`, and
    `Pipeline.reprocess` all call
    `continueForegroundPreparations(userInitiated: true)`. That submits the
    slot-0 continued "drainer" task, which then prepares every pending episode.
  - `prepareNow` also submits the slot-1 direct task.
  - So "Preparing episodes" appears whenever you leave the app with queued work.
  - This was a deliberate earlier choice (previous plan §3.5).
- **The visible mechanism did all the background work, and failed visibly.**
  - The Sep 5 capture covers about 3 hours. The app asked for 15 processing
    tasks and 4 refresh tasks; iOS accepted all of them and launched none.
  - All four background launches were continued tasks, and three ended as
    failures (your "Background task failed" markers).
- **Leaving the app throws away free runtime.**
  - `ListenArcApp` calls `BackgroundRuntime.pauseUnownedStages()` on
    `.background`, which stops every stage immediately.
  - Each stage already holds a UIKit background assertion, which iOS usually
    honours for about 30 seconds.
  - At ~40× realtime, 30 seconds is ~20 minutes of audio transcribed. It is
    currently discarded.
- **Chapters never run in the background.** `ChapterWorker` pauses whenever the
  app is not in the foreground, so even an overnight processing task cannot
  produce them.
- **The app cannot tell whether it is charging.**
  - `isBatteryMonitoringEnabled` is never set, so `UIDevice.batteryState` is
    always `.unknown`.
  - Every `charging` value in diagnostics has been `0` (unknown). Power-aware
    scheduling is impossible today.
- `Podcast.autoDownload` exists but nothing reads it.

Apple's constraints:
- Continued tasks always show a cancellable Live Activity and must start from a
  user action in the foreground. This plan does not use them.
- Processing tasks run only when the device is idle, can run for minutes, and
  stop when you pick up the phone.
- Foundation Models is rate-limited only in the background on battery.
- Core ML cannot use the GPU in the background; the app is already CPU-only.

## Design

### Guarantees

Keep G1–G3 from the previous plan:
- **G1:** losing runtime never destroys work.
- **G2:** every window works through everything by priority.
- **G3:** every event chains a successor.

Add two:
- **G4 — invisible, always.** No path submits a continued-processing task or
  posts a notification. Background work uses only windows the user never sees.
- **G5 — the right work for each window.** A window starts only stages it can
  finish or checkpoint within its budget.

### What gets prepared

Only episodes someone asked for:
- episodes on the queue, including new ones a show's **Add new episodes to
  queue** setting puts there (queued episodes are prepared when **Automatically
  prepare queued episodes** is on);
- episodes with an explicit **Prepare now**;
- the episode playing now;
- the newest episodes of a show whose existing **Prepare latest episodes**
  setting is on. This setting is unchanged; it is already opt-in, per show, and
  off by default.

There is no predictive preparation and no new default that prepares new
episodes by itself. `Podcast.autoDownload` is removed, since nothing reads it.

### One scheduler

Today three pieces each decide what to do next:
- `Pipeline` admission;
- `BackgroundWork.pendingEpisodes`;
- `ChapterWorker`'s own queue.

A main-actor `PreparationScheduler` becomes the single owner of that decision.
The pipeline stages and `ChapterWorker` stay as executors.

- **Work item:** an (episode, stage) pair. The stages are download,
  transcribe, ads, and chapters.
- **Priority tiers**, highest first:
  1. The episode playing now (ads for the rest of it, then chapters).
  2. Prepare now.
  3. The queue, in order: ads ready for every queued episode first, then their
     chapters.
  4. Per-show latest-N episodes.
- **Windows** are the execution contexts. Each has a capability row:

| Window | Started by | Budget | Runs |
|---|---|---|---|
| Foreground | App open | Unbounded | Everything, by priority |
| Leaving grace | UIKit assertion when backgrounding | ~30 s, not guaranteed | Finish the stage in flight and checkpoint; allow a short ad pass; no new transcription |
| Processing, on power | BGProcessing requiring power | Minutes while idle and charging, typically overnight | Everything, including chapters |
| Processing, on battery | BGProcessing without the power requirement | Minutes while idle | Download, transcribe, ads; chapters only if not rate-limited, never counted as a failure |
| Refresh | BGAppRefresh | ~30 s | Refresh feeds, apply show settings (auto-queue, latest N), start downloads, re-plan, submit processing |
| Download delivery | Background URLSession relaunch | Seconds | Attach the file, submit processing |
| Playback (experiment) | Audio background mode while playing | While playing | The next queued episode only; gated on the experiment below |

### Prepare now without a Live Activity

- Prepare now raises the episode to tier 2 and starts it in the foreground at
  once. It no longer submits any continued task.
- If you leave before it finishes:
  - the leaving grace window continues the stage in flight;
  - the episode then waits, checkpointed, for the next processing window (most
    likely the next charge) or the next time you open the app.
- The trade-off is explicit: without a Live Activity iOS grants no sustained
  runtime while you are away, so an episode you leave mid-way is not guaranteed
  to finish before you return.
- The episode screen says so plainly while it waits ("Paused — continues while
  charging or when you open ListenArc"). It never uses an alert.

### Scheduling requests

- **Two processing identifiers, both kept pending whenever there is work:**
  - `app.listenarc.processing.power`, with `requiresExternalPower = true`;
  - `app.listenarc.processing`, with no power requirement.
  Network is required only while the plan still needs downloads or speech
  assets. This needs a new permitted identifier in `project.yml`, registered at
  launch.
  - "Only run background processing while charging" becomes "don't submit the
    battery request".
- **Refresh:** earliest begin date of 1 hour instead of 3. iOS still decides
  the real cadence from how you use the app.
- **Battery:** enable battery monitoring at launch. Scheduling uses the state,
  and diagnostics record it truthfully.
- **Downloads** keep today's single non-discretionary background URLSession,
  with Low Data Mode respected. Every download is something you asked for, so
  none is speculative.

### Leaving the app

- Replace the immediate `pauseUnownedStages()` on `.background` with a drain:
  - stages that already hold an assertion keep running until its expiration
    handler fires;
  - they then pause at the last checkpoint.
- Transcription checkpoints every 60 seconds of audio, so the drain loses at
  most a few seconds of compute.
- No new transcription starts in this window. An ad pass or a chapter chunk
  already in flight may finish.
- Foundation Models on battery in the background may be rate-limited. A
  `rateLimited` error there means "pause until the next window", not a failure.
  Today `ChapterWorker` counts it toward its three-strike limit.

### Chapters in the background

`ChapterWorker` stops deciding its own queue and runs chapter items the
scheduler hands it:
- in the foreground and in processing windows on power, without restriction;
- on battery in the background, only when nothing else is pending, stopping
  quietly on a rate limit.

### Readiness without notifications

- **In the app only.** The Queue header says "Everything in your queue is ready"
  or "Preparing 2 episodes · about 3 min". Row badges stay as they are.
- **On open,** foreground catch-up runs the highest-priority unfinished work
  first, as today.
- **Measurement:**
  - Emit `readiness.at_open` each time the scene becomes active: how many
    tier 1–4 episodes are fully ready and how many are not.
  - Record every window: its kind, power state, runtime granted, and work
    completed.
  - `BackgroundRunHistory` becomes a rolling history of the last 20 windows,
    shown in Settings → Developer.

## Work, in order

1. **Measure first.**
   - Battery monitoring.
   - `readiness.at_open`.
   - Window history.

   Every later step is judged on device against these.
2. **Remove continued tasks.**
   - Delete both continued-processing paths: the slot-0 drainer and the slot-1
     direct task.
   - `continueForegroundPreparations` only submits processing requests.
   - Prepare now becomes a priority bump with a paused-state label.
   - At launch, cancel any pending `prepare.0`/`prepare.1` request from an
     older build. Keep both identifiers registered, with handlers that complete
     immediately, for one release, because a permitted but unregistered
     identifier can crash on launch. Then remove them from `project.yml`.
3. **Drain the leaving grace window** instead of pausing immediately.
4. **Build `PreparationScheduler`.**
   - Priority tiers and the capability matrix.
   - Pipeline admission and `ChapterWorker` both take their work from it.
   - The two processing identifiers.
5. **Chapters in processing windows on power**, and neutral handling of rate
   limits.
6. **Remove `Podcast.autoDownload`.**
7. **Playback-window experiment**, behind a flag and off by default.
   - Measure CPU and energy while playing, and whether iOS flags CPU use.
   - App Review guideline 2.5.4 limits background audio to playback, so ship
     it only if the gain is large and the risk acceptable.
8. **Delete superseded code:**
   - `handleContinuedProcessing`, `handleContinuedDrainer`,
     `ContinuedTaskSession`, `ContinuedDrainerProgress`,
     `submitForegroundDrainer`, and the continued-slot bookkeeping;
   - `PreparationBatchProgress`, if nothing else uses it.

## Tests (new logic only)

- **Scheduler:** priority order and which stages each window admits (pure).
- **No continued tasks:** Prepare now, queue additions, catch-up, and
  reprocessing submit only processing requests, through an injected
  scheduler seam.
- **Selection:** only queued (including auto-queued), Prepare now, playing,
  and latest-N episodes are ever scheduled.
- **Grace drain:** backgrounding lets an in-flight stage finish and pauses at
  the checkpoint when the assertion expires. Follow the existing
  `BackgroundRuntime` test pattern.
- Update the identifier tests for the new processing identifier and the
  retired continued slots.

## Device acceptance

1. **Overnight.** Queue five episodes, plug in, lock the phone overnight.
   - In the morning, all five are ready, including chapters.
   - No Live Activity appeared.
   - Window history shows the processing launches.
2. **Queue and leave.** Queue three episodes and leave the app at once.
   - No Live Activity.
   - They finish at the next open or the next charge.
3. **Prepare now and leave.**
   - No Live Activity.
   - The grace window advances it; it finishes at the next charge or open.
4. **Auto-queue.** A show with **Add new episodes to queue** on publishes an
   episode: it is downloaded and prepared silently.
   - An episode from a show without that setting (and without latest-N) is not
     downloaded.
5. **Leave mid-transcription.** Diagnostics show the grace window advancing the
   transcript by minutes of audio before it pauses.
6. **A normal day of use.** Compare `readiness.at_open` before and after the
   change.

## Out of scope

- **Push-triggered refresh.** Silent pushes to learn of new episodes promptly
  need a server.
- **Guaranteed timing.** iOS decides when processing and refresh tasks run.
  This plan maximises the chances and measures the result.

## Implementation status (September 13, 2026)

Work items 1–8 are implemented. The plan was closed on September 14, 2026.
The phone checks listed under **Follow-up** are yours to run.

**Done**

1. **Measure first.** Battery monitoring is enabled at launch (`ListenArcApp`).
   `readiness.at_open` is emitted, by tier, at launch and on every return from
   the background, and the last result shows in Settings → Developer ("Ready at
   last open"). `BackgroundRunHistory` keeps the last 20 windows, each with its
   kind, power state, duration, CPU seconds, stages, chapter runs, episodes
   advanced, and outcome (Settings → Developer → Background history).
2. **Continued tasks removed.** Nothing submits a continued-processing request.
   Prepare now is a priority bump (`explicitPreparationAt`, tier 2) with the
   label "Paused — continues while charging or when you open ListenArc".
   `prepare.0`/`prepare.1` stay permitted and registered with handlers that
   complete at once; pending requests for them are cancelled at launch.
3. **Grace drain.** `.background` no longer pauses anything. Stages in flight
   keep their assertions (`BackgroundRuntime.enterBackground`); the leaving
   grace window starts only downloads and ad passes; an assertion expiring
   with no grant pauses at the checkpoint.
4. **`PreparationScheduler`** owns the plan: tiers, the window capability
   matrix (`PreparationWindow`), pipeline admission by priority, and chapter
   work. Two processing identifiers, `app.listenarc.processing.power`
   (requires power) and `app.listenarc.processing`; the second is withdrawn by
   "Only run background processing while charging". Network is required only
   for downloads, transcription (speech assets), or a publisher chapter
   fetch. Refresh earliest begin is 1 hour.
5. **Chapters in processing windows**, each chunk under a stage assertion. A
   rate limit outside the foreground holds the worker until the next window
   without counting a failure.
6. **`Podcast.autoDownload` removed.**
7. **Playback experiment** behind "Prepare next episode while playing"
   (Settings → Developer, off by default): while audio plays in the
   background, it prepares the next queued episode only, and records the
   window's CPU time.
8. **Superseded code deleted:** both continued handlers, `ContinuedTaskSession`,
   `ContinuedDrainerProgress`, `submitForegroundDrainer`, slot bookkeeping,
   `PreparationBatchProgress`, `BackgroundTaskCompletionGate`,
   `ChapterWorker.backfill`, and the per-path preparation helpers in
   `EpisodeAutomation`.

**Decisions made while implementing**

- A fifth tier, *finishing*: chapters for ready, unplayed episodes prepared
  earlier (for example after a generator change), at most 20. It replaces
  `ChapterWorker.backfill` and never downloads or transcribes anything.
- Outside the foreground, chapters start only once download, transcription,
  and ad work is done, so a short window is spent on ads first.
- Prepare now still starts an episode inside its failure backoff, as the tap
  always has; the queue and automatic tiers honour the backoff. The Prepare
  now button also appears for an episode waiting its turn, and moves it ahead
  of the queue. Taking an episode off the queue keeps a Prepare now request.
- Readiness counts chapters unless the device cannot make them (Apple
  Intelligence unavailable).
- `readiness.at_open` is not recorded for inactive → active (Control Center,
  alerts), which would inflate the count.
- A grace window whose stages all finish is recorded as ending with its last
  stage, not when the app returns.
- The Queue header appears only when queued episodes are prepared
  automatically.

**Verification**

- Simulator: 223 tests, 0 failures (2 device-only benchmarks skipped); no
  compiler warnings. New tests are in `PreparationSchedulerTests` (selection
  and order, window matrix, reconcile per window with silent requests only,
  grace drain, rate limit on battery, priority admission) and
  `BackgroundPrepareTests` (identifiers, and Prepare now, queueing, and
  reprocessing submit only processing requests). The changed classes pass
  ten consecutive runs.
- `scripts/verify.sh fast` passes. `docs/diagnostics.md` is regenerated.

**Acceptance so far (September 14, 2026)**

On the phone. Diagnostic logging was off there, so the evidence is the window
history, readiness at open, and the library store:
- The retired continued-slot record was removed at launch.
- Readiness at open was recorded at each return to the app. It rose from 4
  to 13 of 16 requested episodes over three opens in eight minutes, mostly
  from foreground work.
- Check 5, in part. After leaving mid-transcription, a grace window ran for
  26.6 s (6.3 s of CPU), completed a stage, and expired. The episode paused
  at its 23.6-minute checkpoint and finished from there at the next open.
  Three later exits with a chapter or ad stage in flight drained in 0.4–4.2 s,
  and nothing new started. How much audio the grace window itself
  transcribed was not measured.
- Forcing a processing launch through the debugger did not work: the first
  attach did not stop the process. At your request, testing then moved to
  the simulator.

On the simulator (iPhone 17 Pro, diagnostic logging on):
- All launch handlers register, including the two retired slots.
- Check 4, foreground refresh. A show with **Add new episodes to queue** had
  its newest episode queued and downloaded. A show without the setting had
  its new episode left alone.
- Leaving mid-download, the download half of checks 2 and 3. The grace
  window held the download for 26.6 s and expired. The background session
  finished the 87 MB transfer while the app was suspended, and the file was
  attached. Transcription was refused outside an admitted window, so the
  episode paused without a failure. In this path iOS delivered the transfer
  to the live app without a download-delivery wake, so no delivery window
  was recorded. The processing requests submitted on leaving are the
  successor.
- Every submission was a processing or refresh request, never a
  continued-processing request.
- The simulator can't run BGTaskScheduler (every submission fails as
  unavailable) or transcription. Checks 1, 2, 3, 6, and the
  transcription part of 5 therefore still need the phone.

**Follow-up**

- Yours, on the phone: checks 1 and 6; the transcription, ad, and chapter
  half of checks 2 and 3; and how much audio the grace window transcribes
  in check 5. These need someone to use the phone: overnight charging,
  leaving the app, and a day of normal use. Turn on diagnostic logging first
  so the runs can be read afterwards.
- The release after this one: remove `prepare.0`/`prepare.1` from
  `project.yml` and their no-op handlers.
- Decide on the playback experiment from its window history on device.

## Sources

- [BGContinuedProcessingTask](https://developer.apple.com/documentation/backgroundtasks/bgcontinuedprocessingtask)
- [Performing long-running tasks on iOS and iPadOS](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados)
- [BGProcessingTask](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask)
- [Foundation Models rate limiting (Apple Developer Forums)](https://developer.apple.com/forums/thread/789788)
