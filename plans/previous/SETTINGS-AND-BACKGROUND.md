# ListenArc — settings overhaul, OPML repair, and background execution

**Status:** Implemented in `4cf4eae`; reviewed and repaired in the follow-up that archived this file · **Created:** 2026-08-27 · **Owner:** @mattcarrollcode

Baseline commit: `8c3e48f`. Scope: `app/` only.

### Review outcome

Every section landed. Build and the 79-test suite are green. The review found
one shipped regression and five smaller defects, all fixed in the follow-up:

| Where | Defect | Fix |
|---|---|---|
| §2 | **OPML import still did nothing on device.** The single importer's `isPresented` binding cleared `importing` on dismissal, and SwiftUI clears `isPresented` *before* delivering `onCompletion` — so the completion handler read `nil`, matched no case, and dropped the picked file. The picker opened; nothing imported. | Presentation state (`showingImporter`, SwiftUI's) split from the pending kind (`importing`, ours). Also: a count while importing, since a 10 s-per-feed sequential import otherwise looks dead, and non-cancellation picker errors now reach the alert instead of being swallowed. |
| §3.3.1 | Widening the floor to 3 h without exempting pending work: `scheduleAll` on every background transition replaced an ASAP processing request with one 3 h out, so queueing an episode and locking the phone delayed it by three hours. | `scheduleAll` submits immediately when `pendingEpisodes` is non-empty; an expired `handleProcessing` re-tightens its own successor. |
| §3.3.2 | The conditional GET could never fire. On the default cache policy URLSession answers a matching cache entry itself and returns a synthetic `200`, so the origin's `304` never reached `FeedService`. | `.reloadIgnoringLocalCacheData` whenever validators are sent. |
| §3.5 | `submitProcessingSoon()` ran once per episode inside `prepareQueuedEpisodes` — an XPC round trip per queued episode on the main actor at every foreground. | One submission per pass; `applyPodcastRules` gained the submission it was missing. |
| §3.6 | `prepareNow` depended on getting a continued-processing slot; a refused request left no successor. It also submitted for already-`.ready` episodes. | Guards on `.ready` and always leaves a `BGProcessing` successor queued. |
| §3.7 | `Pipeline.cancel` leaked the progress object for a job cancelled while still waiting for a slot — that path has no `finish` to clean up after it. | Cleanup on the never-started path only, so a running job's winding-down `mutate` cannot resurrect a stale object. |

Still outstanding, both needing hardware (§3.9 — background tasks do not run in
the simulator):

- §6.1 is unanswered: whether `BGContinuedProcessingTask` may run ANE/Core ML
  and `SpeechAnalyzer` work. The code assumes it can. If a device says
  otherwise, the documented fallback stands — keep the continued task for
  download and detection, leave transcription to `BGProcessingTask`.
- The overnight device run.

One deliberate trade-off left as written: when the system expires a continued
processing task, the pipeline job is cancelled even if the app is in the
foreground. The work is checkpointed, resumable, and has a successor queued, so
this is consistent with §5's stance that background execution is an
optimisation — but a user watching the progress will see it stop.

Three pieces of work, in increasing order of size: a settings reorganisation (§1), a one-line-class bug that broke OPML import (§2), and a background-execution overhaul (§3) that is the real work. §1 and §2 turn out to be connected — see §2.2.

Every claim below is grounded in the code at `8c3e48f`, with file and line. Where I could not verify something, §6 says so rather than guessing.

---

## 0. Root causes, ranked

| # | Finding | Severity | Where |
|---|---|---|---|
| **BG1** | `BGTaskScheduler` handlers are registered from a **SwiftUI view's `.task`**, which runs after launch completes. A background relaunch for a task can find no handler. | **Critical** | §3.1.1 |
| **BG2** | `pendingEpisodes` is **empty on a fresh install** — both selection paths default to off. Even a perfect background task would do nothing. | **Critical** | §3.1.2 |
| **BG3** | The refresh handler does **unbounded work in a ~30 s budget**, so it expires, reports failure, and iOS schedules it less often. Self-reinforcing. | **High** | §3.1.3 |
| **BG4** | Processing requires **external power**, so it only ever runs while charging. | **High** | §3.1.4 |
| **BG5** | Feeds are **never refreshed outside a manual pull** — no refresh on launch or foreground. This is the symptom the user actually feels. | **High** | §3.1.5 |
| **BG6** | No `beginBackgroundTask` assertion anywhere, so work in flight is **suspended the instant the user leaves**. | **Medium** | §3.1.6 |
| **O1** | Two `.fileImporter` modifiers on one view; the second shadows the first, so **Import OPML never presents**. | **High** | §2 |
| **S1** | Settings sections are ordered by accident of when they were added; model-detected ads sits under Playback, away from ad skipping. | **Low** | §1 |

**BG1 and BG2 are each independently sufficient** to produce "no background processing happens at all." Fixing one without the other changes nothing observable, which is worth knowing before anyone starts and concludes the first fix didn't work.

---

## 1. Settings overhaul

### 1.1 Today (`QueueSettings.swift:129–256`)

```
1  Ad skipping ......... Skip ads automatically · Detector version
2  Playback ............ Default speed · Skip model-detected ads
3  (unnamed) ........... Podcast specific settings →
4  Queue ............... Automatically prepare queued episodes · Queued count
5  Subscriptions ....... Import OPML
6  Training data ....... Export annotation data · Annotated count
7  Developer ........... Ad model status · Replace ad model · Load sample episode · Load large sample episode
8  About ............... Version · Commit
9  Storage ............. Remove played episodes · Episodes · Downloaded
```

### 1.2 Target

```
1  Ad skipping ......... Skip ads automatically · Skip model-detected ads · Detector version
2  Playback ............ Default speed
3  (unnamed) ........... Podcast specific settings →
4  Queue ............... Automatically prepare queued episodes · Queued count
5  Subscriptions ....... Import OPML
6  Storage ............. Remove played episodes · Episodes · Downloaded
7  About ............... Version · Commit · (background status, §3.8)
8  Developer ........... Export annotation data · Annotated count
```

Changes:

1. **Move `Skip model-detected ads`** (`:147`) out of Playback into Ad skipping, directly under `Skip ads automatically`. The two settings are the same decision at two levels of confidence and belong together; Playback keeps only Default speed. Move the footer text with it — it explains a model-only skip, not playback.
2. **Storage moves up**, between Subscriptions and About.
3. **Developer moves to the bottom**, below About.
4. **Delete `Load sample episode` and `Load large sample episode`** (`:221`, `:226`) and the `SampleData` entry points they call, if nothing else uses them.
5. **Delete `Replace ad model`** (`:216`) and its `showingAdModelImporter` state, the `.fileImporter` at `:277`, and `importAdModel`. See §2.2 — this is also the OPML fix.
6. **Fold `Training data` into Developer.** Export annotation data becomes the only action in the section, which is what Developer is for now that the sample loaders and model importer are gone.

`AdModelStore.installBundle` stays. It is exercised by tests and is the documented recovery path for a bad model release (`APP-AUDIT-FIXES.md` §10.6.8); only its Settings entry point goes. Say so in a comment so it does not read as dead code.

### 1.3 Copy that goes stale

The Developer footer (`:230`) describes the sample-episode loaders. Rewrite or delete it with them.

---

## 2. Import OPML no longer works

### 2.1 The cause

`QueueSettings.swift:274` and `:277` attach **two `.fileImporter` modifiers to the same view**:

```swift
.fileImporter(isPresented: $showingOPMLImporter, allowedContentTypes: [.xml, .data]) { … }
.fileImporter(isPresented: $showingAdModelImporter, allowedContentTypes: [.folder]) { … }
```

Both are `isPresented`-driven presentations competing for one presentation anchor. SwiftUI keeps the outermost and silently drops the inner one, so tapping Import OPML sets a flag nothing observes.

The history matches the symptom exactly — OPML worked, then stopped:

```
e3d4072  Add feed, OPML import, and episode automation      ← .fileImporter #1
34d1d54  MIV2-W1,W2: model store and a WordPiece tokenizer  ← .fileImporter #2 added
```

The parser and the import logic are both fine. `OPMLParser` (`OPML.swift`) handles `xmlUrl`/`xmlURL`/`xmlurl` and dedupes, and `importOPML` (`:317`) already brackets the read with `startAccessingSecurityScopedResource()`, which is the other common cause of this bug and is *not* what is wrong here.

### 2.2 The fix

Deleting the ad-model importer (§1.2.5) removes the second `fileImporter` and OPML import starts working again with no other change.

That is a fix by coincidence, so make it a fix by construction as well: drive file import from **one** `.fileImporter` with an enum state, so adding a second importer later cannot silently break the first.

```swift
private enum ImportKind: Identifiable { case opml; var id: Self { self } }
@State private var importing: ImportKind?
```

### 2.3 Verify

A UI test is overkill here. Verify by hand on device and simulator: Settings → Import OPML presents the picker, a real `.opml` export from Overcast/Pocket Casts imports, and the result alert reports non-zero added. Then confirm `allowedContentTypes: [.xml, .data]` actually admits a `.opml` file — `.opml` has no system UTI, so it resolves to a dynamic type under `public.data`, which `.data` covers. Keep `.data` for that reason and add a comment, or it will look over-broad and get "tidied".

---

## 3. Background execution

### 3.1 Why nothing runs today

Six independent causes. Each is real; the first two are each sufficient on their own.

#### 3.1.1 Handlers are registered too late — BG1

`DopApp.swift:51–59` registers inside the `RootView`'s `.task`:

```swift
RootView()
    .task {
        BackgroundWork.register(pipeline: { pipeline }, context: { sharedContext })
        BackgroundDownloader.shared.activate()
    }
```

`BGTaskScheduler` requires every launch handler to be registered before `application(_:didFinishLaunchingWithOptions:)` returns. A SwiftUI view's `.task` runs when the view appears — after launch has finished. When iOS relaunches the app **into the background** to run a submitted task, the window scene need not activate at all, so `.task` may never fire, so no handler exists and the launch is spent for nothing.

The comment directly above the call states the requirement correctly. The code does not meet it.

An `AppDelegate` already exists — `BackgroundWork.swift:429` — and implements only `handleEventsForBackgroundURLSession`. It has no `didFinishLaunchingWithOptions`. Moving registration there is a small change to code that is already present.

#### 3.1.2 There is nothing for a background task to do — BG2

`BackgroundWork.pendingEpisodes(in:)` (`:337`) selects work from exactly two sources:

```swift
let autoPrepareQueued = UserDefaults.standard.bool(forKey: "autoPrepareQueuedEpisodes")
…
for podcast in podcasts where podcast.preparesLatestCount > 0 { … }
```

- `autoPrepareQueuedEpisodes` has **no registered default**. `Models.swift:37` registers only `skipModelBlocks`, so `UserDefaults.standard.bool` returns **`false`**.
- `preparesLatestCount` is `max(0, autoPrepareEpisodeCount ?? 0)` (`Models.swift:105`), and `autoPrepareEpisodeCount` defaults to `nil` → **`0`**.

So on a fresh install both paths are off and `pendingEpisodes` returns `[]`. Background processing, foreground catch-up (`RootView.swift:124`), and the refresh task's download pass all iterate that empty array.

**This is why "nothing happens" survives every other fix.** Decide the default deliberately: queued episodes auto-preparing is the behaviour the Queue section's own footer already promises ("any episode added to the queue is downloaded, transcribed, and analyzed automatically"), so registering `autoPrepareQueuedEpisodes: true` matches what the UI claims. Per-podcast latest-N should stay opt-in.

#### 3.1.3 The refresh handler cannot fit in its budget — BG3

`handleRefresh` (`:293`) refreshes **every** podcast serially, each with a 10-second timeout (`fetchFeedWithTimeout`, `:380`), then runs `cleanupPlayed`, `reconcileDownloads`, starts downloads for every pending episode, and submits a processing request.

`BGAppRefreshTask` gets roughly 30 seconds of CPU. A library of ten podcasts can spend 100 seconds in feed fetches alone. The task expires, `work.cancel()` fires, and `task.setTaskCompleted(success: false)` reports failure.

That failure is not free: iOS uses success and usage signals to decide how often to schedule an app. An over-scoped refresh that always fails teaches the system to run it less, which makes the next one later and no smaller.

#### 3.1.4 Processing only runs while charging — BG4

`submitProcessing` (`:252`) sets `request.requiresExternalPower = true`. The comment is honest about the trade. The effect is that a user who does not charge overnight with the phone idle never sees background transcription at all.

#### 3.1.5 Feeds refresh only on a manual pull — BG5

The only refresh triggers in the app are `.refreshable` in `LibraryView.swift:49` and `FeedView.swift:37`, plus the background refresh task. Nothing refreshes on launch or on foreground: `catchUpForegroundWork` (`RootView.swift:113`) reconciles downloads, cleans up played episodes, and processes pending episodes — it never fetches a feed.

This is the complaint. It is also the cheapest thing on this list to fix, and it does not depend on background execution working at all (§3.4.1).

#### 3.1.6 No expiration grace — BG6

`beginBackgroundTask(withName:expirationHandler:)` appears nowhere in `app/`. When the user backgrounds the app mid-download or mid-transcription, the process is suspended at the next opportunity. A stage two seconds from completing loses those two seconds of work and restarts next time.

### 3.2 Which API for which workload

`UIBackgroundModes` is already `[audio, fetch, processing]` and `BGTaskSchedulerPermittedIdentifiers` already lists both identifiers, so the entitlement side is in place.

| Workload | API | Why |
|---|---|---|
| Feed refresh | `BGAppRefreshTask` | Short, network-bound, wants frequency. ~30 s budget. Scheduling adapts to how often the app is used. |
| Episode downloads | Background `URLSession` | Already correct (`BackgroundWork.swift:34`). Survives suspension *and* termination; the system picks the window. |
| Transcription + ad detection | `BGProcessingTask` | Minutes of sustained ANE/CPU. Runs when idle. |
| A user-initiated "prepare this now" that must survive leaving the app | **`BGContinuedProcessingTask`** (iOS 26) | Submitted in direct response to a tap; iOS shows a system progress UI and keeps the work alive. |

`BGContinuedProcessingTask` is the piece the app is missing and the one that most directly answers "I tapped Prepare and then left, and nothing happened." Constraints, from Apple's documentation and the WWDC25 session:

- Must be submitted **in direct response to a user action** — a tap or a gesture, not a timer.
- The identifier is your bundle id plus a suffix, and a **wildcard** entry must appear in `BGTaskSchedulerPermittedIdentifiers` (e.g. `app.listenarc.prepare.*`).
- `BGContinuedProcessingTaskRequest.strategy` is `.queue` (wait for a slot) or `.fail` (reject immediately when the per-app limit is hit).
- The task conforms to `ProgressReporting`; assign `task.progress` and update it. iOS renders a progress UI the user can tap to return to the app, and dismisses it on completion.
- Handle expiration by checking `Task.isCancelled` and checkpointing — the pipeline already checkpoints per stage, which is exactly the property this needs.

See §6.1 for the one thing about it I could not confirm.

### 3.3 Scheduling policy — the battery contract

The explicit ask is "as much as we can get, without killing battery or being annoying." That resolves into five rules; write them into the code as comments so they survive.

1. **Match the cadence to how fast the data actually changes.** Podcasts publish daily to weekly. A refresh floor of **2–4 hours** loses nothing a listener would notice. The current 60-minute floor (`:242`) is already more than needed; 15 minutes for processing (`:238`) is far more than needed.
2. **Make a no-op refresh nearly free.** Store `ETag` / `Last-Modified` per podcast and send conditional requests; a `304` costs one small round trip and no parse. Today `FeedService.fetch` (`Services.swift:47`) re-downloads and re-parses every feed every time. This is the single biggest battery lever in the whole plan, and it is also the polite thing to do to publishers.
3. **Never exceed the budget.** Give the refresh handler a hard wall-clock budget (~20 s), refresh in `lastRefreshedAt` order, stop when spent, persist the cursor, and report **success**. A partial refresh that reports success and continues next time is strictly better than a complete refresh that expires and reports failure (§3.1.3).
4. **Let the system choose the window.** Set `isDiscretionary = true` on the download session and leave `allowsExpensiveNetworkAccess` / `allowsConstrainedNetworkAccess` off, so iOS batches transfers into Wi-Fi-and-power windows. Confirm `sessionSendsLaunchEvents` is set so completion relaunches the app.
5. **Keep the heavy path opt-in, but not power-only.** Replace the hard `requiresExternalPower = true` with a user setting — *"Prepare episodes only while charging"*, default **on** — and submit accordingly. Users who want it always get it; the default stays conservative. This belongs in the Queue section from §1.2.

### 3.4 Feed refresh

#### 3.4.1 Foreground refresh — do this first

Refresh on foreground when the library is stale, independent of any background machinery:

- In `catchUpForegroundWork` (`RootView.swift:113`), refresh podcasts whose `lastRefreshedAt` is older than a threshold (30 minutes is a reasonable start), newest-stale first, bounded in count so a cold launch with 50 subscriptions does not stall the UI.
- Run it off the main actor and let the existing `@Query` views update as podcasts are written.

This alone removes the "I have to pull to refresh" complaint for anyone who opens the app, and it works even when Background App Refresh is disabled by the user or the OS.

#### 3.4.2 Background refresh

Rewrite `handleRefresh` to the budget shape in §3.3.3:

- Hard wall-clock budget, checked between feeds.
- Conditional GET per feed.
- **Do not** also run cleanup, download kickoff, and a processing submission in the same handler. Refresh refreshes. Downloads are the session's job; processing is the processing task's job. Submitting the processing request stays, because it is cheap and it keeps a successor queued.
- Always `setTaskCompleted(success: true)` when the pass did useful work, including a partial pass.
- Re-submit the next request **at the start** of the handler, which `:294` already does correctly.

### 3.5 Downloads

The background session is the right mechanism and mostly correct already. What is missing:

- Nothing calls `BackgroundDownloader.start` outside `handleRefresh` (`:318`), which is gated by BG2's empty `pendingEpisodes`. Wire it to the queue: an episode added to the queue with auto-prepare on should get a download request immediately.
- `reconcileDownloads` runs on launch and foreground (`DopApp.swift:60`, `:67`) and re-attaches by recomputed filename. That is sound and now collision-free after the SHA-256 change in `dce4ba6`.
- Confirm `isDiscretionary` and `sessionSendsLaunchEvents` on the session configuration (`BackgroundWork.swift:42`).

### 3.6 Transcription and detection

- Keep `BGProcessingTask` for bulk work, with the charging preference from §3.3.5 rather than a hard requirement.
- Add `BGContinuedProcessingTask` for the user-initiated path: "Prepare now" (`QueueSettings.swift:91`) and auto-prepare-on-queue-add submit a continued-processing request so the work survives the user leaving the app, with the system progress UI showing it.
- `Pipeline` already admits at most `maxConcurrentJobs = 2` and `maxConcurrentTranscriptions = 1` (`Pipeline.swift:93–94`), which is the right shape for background work; do not raise it.
- Detection is already off the main actor after `dce4ba6` (`Pipeline.runDetection`), so the detection stage is background-safe as written.

### 3.7 Grace period

Wrap each pipeline stage in `UIApplication.shared.beginBackgroundTask(withName:expirationHandler:)` / `endBackgroundTask`, so a stage in flight when the user leaves gets the system's grace window to checkpoint instead of being cut off mid-write. Pair it with the existing per-stage checkpointing rather than trying to finish long work — this buys seconds, not minutes.

### 3.8 Making it observable

The reason this went unnoticed is that there is no way to tell. Record, in `UserDefaults`:

- `lastBackgroundRefreshAt`, `lastBackgroundRefreshOutcome`, feeds refreshed
- `lastBackgroundProcessingAt`, `lastBackgroundProcessingOutcome`, episodes advanced

Surface them as read-only rows in **About** (§1.2), and log each run through `Logger` with a dedicated category. `BGTaskScheduler.getPendingTaskRequests` is useful when debugging why nothing is queued.

### 3.9 Testing

Background tasks **do not run in the simulator** — this is why none of this is covered today and why CI cannot cover it either.

- On a device, background the app, pause in the debugger, and force a launch:
  `e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"app.listenarc.refresh"]`
  and the matching `_simulateExpirationForTaskWithIdentifier:` to exercise the expiration path.
- What *can* be unit-tested, and should be: the refresh budget stops at the cap and persists its cursor; conditional-GET handling of a `304`; `pendingEpisodes` returns work for a default-configuration install (the regression test for BG2); handler registration happens during `didFinishLaunchingWithOptions` (assert the delegate method exists and calls it).
- Verify the whole path on a device overnight before believing any of it.

---

## 4. Order of work

**First — visible, cheap, no background dependency**
1. §2 — delete the ad-model importer, restructure to one `fileImporter`, verify OPML by hand.
2. §1 — settings reorganisation.
3. §3.4.1 — refresh on foreground when stale. *This is the fix the user actually feels.*

**Then — make background possible at all**
4. §3.1.1 — move `BGTaskScheduler.register` into `didFinishLaunchingWithOptions`.
5. §3.1.2 — register `autoPrepareQueuedEpisodes: true`, with a test that a default install yields non-empty `pendingEpisodes`.
6. §3.8 — the observability rows, *before* the rest, so every later change can be confirmed rather than assumed.

**Then — make it good**
7. §3.3.2 — conditional GET with stored `ETag`/`Last-Modified`.
8. §3.4.2 — rewrite `handleRefresh` to a bounded, resumable budget.
9. §3.3.5 — the charging preference replacing `requiresExternalPower`.
10. §3.3.1 — widen the scheduling floors to 2–4 h.
11. §3.5 — wire downloads to queue changes; confirm session flags.

**Then — the new capability**
12. §3.6 — `BGContinuedProcessingTask` for user-initiated prepares, after §6.1 is answered.
13. §3.7 — `beginBackgroundTask` grace around pipeline stages.

**Before believing any of it**
14. §3.9 — device testing, including an overnight run.

---

## 5. Non-goals

- **Do not add a "refresh every N minutes" timer.** Foreground-on-stale plus `BGAppRefreshTask` is the supported shape; polling is what makes an app a battery complaint.
- **Do not raise `Pipeline.maxConcurrentJobs`.** Background budgets are the constraint, not concurrency.
- **Do not remove `AdModelStore.installBundle`** — only its Settings entry point (§1.2).
- **Do not chase guaranteed background execution.** `BGProcessingTask` is discretionary by design; the app's existing stance that background work is an optimisation and everything is resumable is correct and should survive this plan.
- **Do not touch ad detection quality.** Nothing here changes what counts as an ad; that is `APP-AUDIT-FIXES.md`.

---

## 6. Open questions

1. **Can `BGContinuedProcessingTask` run ANE/Core ML and `SpeechAnalyzer` work?** Transcription is the main workload and it is ANE-heavy. Apple's documentation pages are JavaScript-rendered and could not be read directly here, and the secondary sources found do not state the resource policy; there are developer-forum reports of GPU-access restrictions under this task type. **Validate on a physical device before building §3.6 on it.** If ANE work is disallowed, the fallback is still valuable: use the continued-processing task for download and ad detection, and leave transcription to `BGProcessingTask`.
2. **Does the "Ad model" status row stay in Developer?** "Only have export annotated data" reads as removing it. I would keep it — it is read-only, and it is the surface that shows the shipped model is `experimental` (`APP-AUDIT-FIXES.md` §10.6.7), which matters while v3 ships ungated. Trivial to drop if not wanted.
3. **Refresh staleness threshold.** 30 minutes foreground / 2–4 hours background are starting points, not measurements. Revisit once §3.8 makes the actual refresh cadence visible.

---

## Sources

- [BGContinuedProcessingTask — Apple Developer Documentation](https://developer.apple.com/documentation/backgroundtasks/bgcontinuedprocessingtask)
- [Performing long-running tasks on iOS and iPadOS — Apple Developer Documentation](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados)
- [Finish tasks in the background — WWDC25 session 227](https://developer.apple.com/videos/play/wwdc2025/227/)
- [SwiftUI Background Tasks iOS 26 — Swift Crafted](https://swiftcrafted.dev/article/swiftui-background-tasks-ios-26-bgapprefreshtask-bgprocessingtask-bgcontinuedprocessingtask)
