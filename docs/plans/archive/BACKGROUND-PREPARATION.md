# ListenArc — make preparation continue when the app is not on screen

**Status:** Implemented · **Created:** 2026-09-02 · **Completed:** 2026-09-02 · **Owner:** @mattcarrollcode
**Baseline commit:** `107005c` · **Scope:** `app/` only.

### Implementation outcome

All of §3.1–§3.7 landed, along with every test in the §4 table (8 new cases in
`app/Tests/BackgroundPreparationTests.swift`). Debug and Release simulator
builds succeed with zero compiler warnings, and the suite is **109 tests, 1
skipped, 0 failures**. `AdDetector.swift` was not touched.

Four things worth recording, because they are decisions the plan did not settle:

- **`.paused` is a real `ProcessingState` case**, appended at raw value 7 so an
  existing library cannot reinterpret `ready` or `failed`. §3.2's "pick
  `.paused`" is now durable state, not just a display flag.
- **A pre-existing transcript with a `nil` checkpoint is treated as complete.**
  That is the compatibility contract for every transcript written before
  resumability existed; without it, the first launch after this change would
  re-transcribe the whole library.
- **The queue's preparation intent is gated on `autoPrepareQueuedEpisodes`.**
  §3.6 asks `EpisodeAutomation.queue` to set `preparationRequestedAt`, and
  `pendingEpisodes` reads that marker *outside* the auto-prepare gate — which is
  the entire point of it. Setting it unconditionally would have silently
  defeated that setting for everyone who turned it off.
- **`submitForegroundDrainer` tests for `!= .background`, not `== .active`.**
  The app reports `.inactive` while it is launching, which is exactly when
  `catchUpForegroundWork` starts the queued work the drainer exists to carry.

§5 remains outstanding: none of this is verified on hardware yet, and the two
findings that need a device (§1.1's expiry behaviour under a live `BGTask`, and
whether a stalled download bar is only the reporting gap it appears to be) are
still open. The `.info` line in `BackgroundRuntime.handleStageExpiration` is
what answers the first.

Self-contained work order. Every design decision below is made — implement, don't re-litigate.

---

## 0. The report, and what actually causes it

Two symptoms, reported from a device:

> **A.** Start preparing an episode, leave the app without closing it, come back: the download and transcript bars are exactly where they were.
>
> **B.** A download that runs to completion in the background stops there. Transcription and ad detection do not start until the app is opened again.

These are not one bug. Symptom A is *work being destroyed* about thirty seconds after the app leaves the screen. Symptom B is *the successor never being scheduled*, plus the same destruction happening again inside the brief window a delivered download buys.

Nine defects are involved. Seven are provable by reading the code at `107005c` and are cited with file and line below. Two (§1.1's exact expiry behaviour under a live `BGTask`, and whether the transfer itself stalls) need a device to confirm, and §5 says how to confirm them rather than guessing.

The last background overhaul (`docs/plans/archive/SETTINGS-AND-BACKGROUND.md`, shipped in `4cf4eae`, repaired through `107005c`) built the right *pieces*. What it did not do is make them **chain**: each mechanism hands off to the next only in the one case its author was thinking about, and the app's own grace-period wrapper actively cancels the work the system tasks exist to finish.

---

## 1. Evidence

### 1.1 Every pipeline stage cancels itself ~30 s after the app backgrounds — including when a system task is paying for the runtime

`BackgroundWork.swift:413` — every stage of the pipeline runs inside `withBackgroundStage`, whose expiration handler is:

```swift
assertion.end()
stage.cancel()          // :430
```

`UIApplication.beginBackgroundTask` grants roughly thirty seconds once the app leaves the foreground. When that runs out, the handler cancels the stage. In `Pipeline.start` (`Pipeline.swift:359`) that surfaces as:

```swift
} catch is CancellationError {
    episode.processing = .none
    Persistence.save(self.context, operation: "Pause cancelled pipeline", …)
}
```

The two halves behave very differently, and the difference matters:

- **Download.** `BackgroundDownloader.download` parks on a `withCheckedThrowingContinuation` with no cancellation handler (`BackgroundWork.swift:165`). `stage.cancel()` is therefore a **no-op** — the task does not unwind, and the transfer is out-of-process anyway. Downloads genuinely survive. What does *not* survive is the `didWriteData` callback stream, which only flows while the app is running: the bar freezes because nobody is reporting, not because the bytes stopped.
- **Transcribe and detect.** `SpeechAnalyzer.analyzeSequence` and the Core ML pass *do* unwind on cancellation, and neither has written anything yet (§1.2). The stage is destroyed, `processing` is reset to `.none`, and the progress object is discarded.

So symptom A is: come back, and the transcript bar is where you left it because the transcription that was running was thrown away, and the download bar is where you left it because nothing reported the bytes that did arrive.

The comment at `:424` argues cancellation is correct because "already-persisted prior stages remain valid and the next pass resumes from them". That is true between stages and false within one. It is also the wrong instrument in the case that matters most: when a `BGContinuedProcessingTask` or `BGProcessingTask` is the thing holding the app alive, this UIKit assertion expiring says nothing about whether the app still has runtime — and cancelling on it destroys precisely the work the system task was granted in order to finish.

### 1.2 Transcription is all-or-nothing, so a short window can never make progress

`Transcription.swift:104` runs `analyzer.analyzeSequence(from: file)` across the entire file; the `collector` task at `:90` accumulates segments in memory, and `Pipeline.swift:322` writes `episode.transcriptJSON` only after the whole thing returns.

At the measured ~39x realtime, a 90-minute episode is ~2.3 minutes of compute. A thirty-second window cannot finish it, and a partial run leaves nothing behind, so every attempt starts from zero. Worse, each cancelled attempt that lands in the `catch` at `Pipeline.swift:359` resets state, and any attempt that lands in the failure branch calls `recordPreparationFailure()` — which under `Episode.needsPreparation` (`Models.swift:236`) doubles a retry backoff and gives up permanently after 8 attempts.

**This is the single most important fix in the plan.** Until a partial transcript is durable, no amount of extra background runtime is reliably enough.

### 1.3 A delivered background download does not schedule its own successor in the common case

`BackgroundWork.swift:674`:

```swift
static func resumeAfterBackgroundDownloads() {
    guard let context = contextProvider?() else { return }
    guard reconcileDownloads(in: context, pipeline: pipelineProvider?()) else {
        return                                   // :680
    }
    submitProcessingSoon()
}
```

Follow-on work is submitted **only if reconciliation attached a file**. Reconciliation reads `BackgroundDownloader.inFlightGUIDs`. But `finish(_:with:)` (`:202`) does this when a live continuation is waiting:

```swift
if let continuation {
    Self.clearInFlight(guid)                     // :212
    continuation.resume(with: result)
    return
}
```

So in the **suspended-but-alive** case — the common one, and exactly the one the user describes — the guid is cleared before `resumeAfterBackgroundDownloads` runs, reconciliation finds nothing, returns `false`, and **no processing pass is ever submitted.** The `false` branch only correctly means "nothing to do" when the batch was delivered to a relaunched process with no waiting continuation.

What happens instead: the resumed continuation lets the pipeline job walk straight into the transcribe stage inside the URLSession wake window, where §1.1 kills it seconds later. That is symptom B end to end — the download lands, transcription starts and is destroyed, `processing` goes back to `.none`, and the episode sits downloaded-but-untranscribed until someone opens the app.

### 1.4 Only *user-initiated* preparations get any background runtime at all

`Automation.swift:194`:

```swift
if userInitiated {
    BackgroundWork.prepareNow(episode, pipeline: pipeline)   // :203 — submits a continued task
} else {
    BackgroundDownloader.shared.start(guid:from:)            // download only
    pipeline.process(episode)                                // no continued task
}
```

`userInitiated: true` is passed from exactly one place: `EpisodeAutomation.queue` (`Automation.swift:114`). Every other automated path — `prepareQueuedEpisodes`, called on nearly every foreground from `RootView.swift:162`, and `applyPodcastRules`' prepare-latest-N at `Automation.swift:152` — starts a pipeline job with **no continued-processing task**, relying on a `BGProcessing` request that iOS runs when it feels like it.

So the ordinary case ("the app opened, noticed queued work, started downloading") has no mechanism whatsoever to keep running once you leave. That is the other half of symptom B.

### 1.5 A continued task drives one episode and then lets the app be suspended

`BackgroundWork.swift:871` — `handleContinuedProcessing` resolves the slot to a single guid, awaits `processAndWait` for that one episode, and completes. `submitContinuedProcessing` (`:712`) binds slot → guid, and the slot pool is `(0..<Pipeline.maxConcurrentJobs)` (`BackgroundWork.swift:38`), i.e. two.

Three consequences:

1. At most two episodes ever receive background runtime, regardless of how many are pending.
2. When episode A finishes, the task completes and the app is suspended — even with B and C pending and the system perfectly willing to keep going.
3. The pool size is tied to `Pipeline.maxConcurrentJobs` (`Pipeline.swift:106`) by coincidence. Job concurrency and "how many system progress UIs should exist" are unrelated questions.

### 1.6 Nothing submits a continued task on the way out

`ListenArcApp.swift:63` — `scenePhase == .background` calls only `BackgroundWork.scheduleAll()`, which submits a `BGProcessing` request (discretionary; the system may run it in hours or not at all) and a `BGAppRefresh` request. If no continued task happens to be live at that moment, leaving the app means being suspended.

A continued-processing request must be submitted in response to foreground user activity, so `.background` is the wrong moment to start trying. The fix is to have one already running (§2, G2) — not to submit later.

### 1.7 `BGProcessing` demands network for work that is entirely local

`BackgroundWork.swift:690` sets `requiresNetworkConnectivity = true` unconditionally. Once audio is on disk, transcription and detection touch no network. The constraint only narrows the windows in which iOS will run the task.

### 1.8 A manually prepared episode that gets paused is in no automated set

`BackgroundWork.pendingEpisodes` (`:971`) is built from two sources: queued episodes (gated on `autoPrepareQueuedEpisodes`) and each podcast's newest `preparesLatestCount`. Tap **Prepare** on an episode that is not queued, from a show with `preparesLatestCount == 0`, and it is in neither set.

If its job is then cancelled by §1.1, no background pass and no foreground catch-up will ever pick it up again. The user's explicit request is silently forgotten, and the episode is stranded until they tap Prepare a second time.

### 1.9 `prepareNow` can start two transfers for the same episode

`BackgroundWork.swift:700`:

```swift
BackgroundDownloader.shared.start(guid:from:)   // spawns a Task that awaits session.allTasks
submitContinuedProcessing(for: episode)
pipeline.process(episode)                       // job awaits session.allTasks, then may create its own
```

`start` (`:183`) defers its duplicate check into a `Task {}`, and `download` (`:165`) does the same check independently. Neither has run when `prepareNow` returns, so both can observe "no running task" and each create one. Two transfers, same destination, same bytes over cellular.

---

## 2. Design — three guarantees

Everything below serves exactly three properties. Write them into the code as comments so they survive the next refactor.

**G1 — Runtime loss never destroys work.**
Losing the app's runtime is normal, not exceptional. Every stage either checkpoints often enough that a lost window costs seconds, or is short enough that losing it costs nothing. Cancellation becomes *stop and keep what you have*, never *stop and discard*.

**G2 — Whenever the app has runtime, it works on everything pending.**
A grant of background time is scarce and unpredictable. Spending one on a single episode and then voluntarily suspending is waste. Both system handlers drain the pending queue.

**G3 — Every event that could yield runtime chains to the next one.**
Download delivery → reconcile → submit processing. Processing expiry → resubmit. Continued task ending with work left → submit processing. No branch may exit without either finishing the work or leaving a successor queued.

---

## 3. The work

Ordered by dependency. Items 1 and 2 are the ones that fix the reported symptoms; do them first and they are independently shippable.

### 3.1 Make transcription resumable (G1) — the big one

`Transcription.swift`, `Pipeline.swift`.

- Give `TranscriptionService.transcribe` a `resumingFrom: TimeInterval` parameter and a `checkpoint: @Sendable ([TranscriptSegment], TimeInterval) -> Void` callback alongside the existing `progress`.
- Rather than `analyzeSequence(from: file)` over the whole `AVAudioFile`, seek `file.framePosition` to the resume offset and feed the analyzer from there. The `collector` task at `:90` already receives segments incrementally; have it invoke `checkpoint` whenever the newest segment's `end` has advanced past the last checkpoint by ≥ 60 s of audio.
- In `Pipeline.start`, persist each checkpoint: append to `episode.transcriptJSON` and store the offset in a new `Episode.transcriptCompleteThrough: Double?`. Both writes in one `Persistence.save`.
- On entry, if `transcriptCompleteThrough` is set and less than `episode.duration`, resume from it instead of starting over; when the analyzer reports end of input, clear it and mark the transcript complete.
- Report `transcribe.fraction` from `transcriptCompleteThrough / duration` so a resumed run's bar starts where the last one stopped rather than at zero.

Sizing the checkpoint interval: at ~39x realtime, 60 s of audio is ~1.5 s of compute, so the write amortises to noise, and the worst case a lost window can cost is one minute of audio.

New model field, lightweight-migratable (optional, defaulted `nil`), same shape as the two added in `107005c`.

**Acceptance:** cancel a transcription at any point and re-run it; the second run starts from the last checkpoint and the final transcript is byte-identical to an uninterrupted run of the same file. This is testable in the simulator with a fixture and is the main new test.

### 3.2 Stop cancelling work that still has runtime (G1)

`BackgroundWork.swift:413`, `Pipeline.swift:359`.

- Add a main-actor `BackgroundRuntime` flag recording whether a system task (`BGContinuedProcessingTask` or `BGProcessingTask`) is currently live. `handleContinuedProcessing` and `handleProcessing` set it on entry and clear it in the same place they call `setTaskCompleted`.
- `withBackgroundStage`'s expiration handler ends the UIKit assertion — non-negotiable, UIKit terminates the app otherwise — but **only cancels the stage when no system task is live.** When one is, the assertion expiring carries no information: the BG task assertion is what is keeping the process alive, and cancelling here destroys exactly the work that task was granted to finish. Log the distinction at `.info` so §5 can read it back.
- In the `catch is CancellationError` branch, keep the checkpoint from 3.1 rather than resetting; set `processing` to a new `.paused` case (or leave `.none` and let the persisted checkpoint speak — pick `.paused`, since §3.6 needs it for the UI anyway) and do **not** call `recordPreparationFailure`. A cancellation is not a failure and must never consume a retry from the 8-attempt budget.

### 3.3 Chain the download-delivery event correctly (G3)

`BackgroundWork.swift:674`.

- Replace the `guard reconcileDownloads(…) else { return }` with: reconcile, then submit a processing pass whenever **either** reconciliation attached a file **or** `pendingEpisodes(in:)` is non-empty. The `false` return means "reconciliation had nothing to attach", which in the suspended case means the continuation already took delivery — the strongest possible signal that follow-on work exists, not the absence of one.
- Hold one `beginBackgroundTask` assertion across the whole of `urlSessionDidFinishEvents` — the store write, the pending scan, and the submit — and end it immediately before the system's completion handler. Today the reconciliation write and the XPC submit race the suspension that follows.
- Keep the scan cheap: `pendingEpisodes` is bounded per podcast (`:1003`), so this is a few fetches, not a library sweep.

### 3.4 Turn the continued task into a queue drainer (G2)

`BackgroundWork.swift:712`, `:871`.

- Repurpose **slot 0** as a pipeline-wide runner rather than a per-episode one. Its persisted assignment becomes a marker, not a guid. Its handler loops over `pendingEpisodes(in:)` — re-fetched each iteration, so episodes queued while it runs are picked up — calling `processAndWait` until the list is empty or the task expires.
- Progress is aggregate: `completedUnitCount` over total episodes in the pass, with `updateTitle` naming the current episode. Keep the 500 ms reporter and the `ContinuedTaskSession` exactly-once discipline as they are; they are correct.
- Keep **slot 1** as the per-episode jump-the-queue task that `prepareNow` submits, so tapping Prepare on a specific episode still gets its own system progress UI.
- Decouple `BackgroundIdentifiers.continuedSlots` (`:38`) from `Pipeline.maxConcurrentJobs`: make it an explicit `["\(prefix)0", "\(prefix)1"]` with a comment saying slot 0 is the drainer and slot 1 the direct request. The Info.plist list already permits exactly these two, so no plist change.
- Before completing, if `pendingEpisodes` is still non-empty, call `submitProcessingSoon()` (G3).

### 3.5 Give every foreground-started preparation a continued task (G2)

`Automation.swift:194`, `RootView.swift:162`.

- Delete the `userInitiated` branch's asymmetry. Any preparation started while the app is foregrounded submits the slot-0 drainer if it is not already live — opening the app, adding to the queue, and tapping Prepare are all foreground user activity, which is what the API requires.
- `prepareNow` keeps its slot-1 submission on top, so a specific tap still gets its own progress UI and jumps ahead.
- Submission remains best-effort: a refusal is a log line, because the `BGProcessing` successor is always queued anyway.

### 3.6 Persist the user's intent, and show a paused state (G1, §1.8)

- Add `Episode.preparationRequestedAt: Date?`, set by `prepareNow` and by `EpisodeAutomation.queue`, cleared when the episode reaches `.ready` or the user cancels.
- Include episodes with a non-nil `preparationRequestedAt` in `pendingEpisodes` (`:971`), independently of the queue and prepare-latest-N rules. This is what stops an explicit request being forgotten, and it is also what makes 3.4's drainer correct — the drainer's whole job is "everything someone asked for".
- Surface `.paused` in `PipelineProgress.currentLabel` (`Progress.swift:81`) as *"Paused — resumes in the background"*, so returning to a half-finished bar reads as intentional rather than broken.

### 3.7 The small ones

- **`requiresNetworkConnectivity`** (`:690`): set it from whether any pending episode still lacks its audio, instead of unconditionally `true`.
- **Duplicate transfers** (§1.9): give `BackgroundDownloader` a main-actor-checked `starting: Set<String>` claimed synchronously before either path spawns its `Task`, so `start` and `download` cannot both create a task for the same guid. Release it in `finish`.
- **`BackgroundRunHistory`**: record the continued-task drainer's passes too (episodes advanced, why it ended). Settings already renders this at `SettingsView.swift:335`; §5 depends on it being truthful.

---

## 4. Tests

Everything here is logic that can be tested without a device, and all of it belongs in the existing simulator suite (101 tests, 1 skipped at `107005c`).

| Area | Test |
|---|---|
| 3.1 | Transcript checkpoint/resume produces the identical segment array as an uninterrupted run over the same fixture; a resume from mid-file emits no duplicate or dropped segments at the seam. |
| 3.1 | `transcriptCompleteThrough` migrates lightweight against an existing store, as the two fields in `107005c` did. |
| 3.2 | A cancellation records **no** preparation failure and leaves the checkpoint intact — asserted against `needsPreparation`'s backoff, so a paused episode stays eligible. |
| 3.2 | With the system-task flag set, stage expiry does not cancel; with it clear, it does. |
| 3.3 | `resumeAfterBackgroundDownloads` submits a successor when reconciliation returns `false` but pending work exists — the §1.3 regression, stated directly. |
| 3.4 | The drainer's episode ordering matches `pendingEpisodes`; expiry mid-pass leaves the remainder pending and a successor queued. |
| 3.6 | An episode with `preparationRequestedAt` set, in no queue and from a `preparesLatestCount == 0` podcast, appears in `pendingEpisodes`. |
| 3.7 | Two concurrent `start`/`download` calls for one guid create one transfer. |

`BackgroundPrepareTests` already covers the identifier-registration hazard end to end; keep it as the guard on any change to the slot pool in 3.4.

---

## 5. Device verification — this cannot be signed off in the simulator

Background tasks do not launch in the simulator and background `URLSession` behaves differently there. Two of the nine findings (§1.1's exact expiry behaviour while a `BGTask` holds the process, and whether the download bar's stall is only the reporting gap it appears to be) are unresolved for that reason, and the whole plan is unverified until this runs on hardware.

Protocol, on a physical device, unplugged, with the app built for Release:

1. Queue three unprepared episodes of ≥ 60 minutes. Tap Prepare on the first.
2. Switch to another app. Wait 5 minutes. **Do not** return to ListenArc.
3. Lock the device. Wait 30 minutes.
4. Reopen ListenArc and read Settings → background activity.

**Pass:** episode 1 is `.ready`; episode 2 has at least a partial transcript with `transcriptCompleteThrough` advanced; the history shows a continued-task pass and at least one processing pass. **Fail on any resurfacing of `processing == .none` with a downloaded file and no transcript** — that is symptom B, and it is the specific state this plan exists to make impossible.

Read the Console log for the `.info` line added in 3.2 to answer §1.1 directly: if stage expiry never fires while a system task is live, the guard is belt-and-braces; if it fires often, the guard was load-bearing and should be recorded as such in the code comment.

The §6.1 question inherited from the previous plan — whether `BGContinuedProcessingTask` may run ANE/Core ML and `SpeechAnalyzer` work — is answered by step 2. If transcription cannot run under a continued task, the documented fallback stands unchanged: the drainer handles download and detection, `BGProcessingTask` handles transcription, and 3.1's checkpointing is what makes that split survivable. **3.1 is worth doing either way**, which is why it is first.

---

## 6. Out of scope

- Raising `Pipeline.maxConcurrentJobs` or `maxConcurrentTranscriptions`. Two and one are right for background work.
- Any use of the `audio` background mode to hold runtime for non-playback work. It would work and it is grounds for rejection.
- The passthrough ad-engine policy, the UI overhaul, and everything else in `docs/plans/FEEDBACK.md`.
- `AdDetector.swift`, which stays a literal port of the Python reference.
