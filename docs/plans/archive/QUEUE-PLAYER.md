# ListenArc — implementation plan: queue auto-advance, player detail, reprocessing

**Status:** Ready to implement · **Updated:** 2026-08-25 · **Owner:** @mattcarrollcode

Self-contained work order. Every design decision is already made — implement, don't re-litigate. Four items: one bugfix (W1) and three features (W2–W4), plus one small adjacent fix (W5) that W1 makes load-bearing.

**Do not touch `ad-detection-model/`** — another agent is working there. All changes here are inside `app/Dop`.

---

## 1. Orientation

Current shipping state is commit `fcf4a17` (chapters, transcript view, played lifecycle, background pipeline). Files this plan touches:

| File | What's there now |
|---|---|
| `Sources/Player.swift` | `PlayerService` (@MainActor @Observable). `load(_:autoplay:) -> Bool` (falls back to streaming `enclosureURL` when not downloaded), `play/pause/seek/skip/stop`, `tick(_:)` at 4 Hz doing ad skips, `persistPosition(force:)` (also sets `isPlayed`/`playedAt` at 90%), `configureRemoteCommands()`, `attach(modelContext:)`. Holds `assetDuration`, `playbackSegments`, `playbackGeneration`, `observerBox`. |
| `Sources/Pipeline.swift` | `process(_:)` (download → transcribe → detect; **skips the download when `episode.localURL != nil`**), `processAndWait(_:)`, `redetect(_:)` (re-runs the detector on the stored transcript, ~31 ms), `generateChaptersIfNeeded(_:)`, `forecast(for:)`, `progress(for:)`, `isRunning(_:)`, private `running: Set<String>` guard. |
| `Views/QueueSettings.swift` | `QueueView` — `@Query(filter: addedToQueueAt != nil, sort: \Episode.addedToQueueAt)` ascending; rows are `QueueRow` (artwork + title + play button + pipeline steps). `.onDelete` unqueues; **`.onMove { _, _ in }` is a no-op** (see W5). Also `SettingsView`, `PodcastSettingsListView`, `PodcastSettingsView`. |
| `Views/PlayerView.swift` | `MiniPlayer`; `PlayerView` sheet — artwork, titles, `scrubber` (`AdTimeline`), current-chapter row linking to `TranscriptView`, `controls`, `speedRow`, toolbar with scissors (`AnnotationView`) and text.quote (`TranscriptView`), skip toast. Fixed `VStack`, not scrollable. |
| `Views/AnnotationView.swift` | `AnnotationView` (collapsed ad-annotation transcript) and **`EpisodeDetailView`** — the "podcast information page" reached from Feed and Show pages. Sections: header, Preparation (`PipelineStepsView` + "Prepare episode"), actions (Play / queue toggle / Ads and transcript / Transcript & chapters). |
| `Views/FeedView.swift` | The pattern to copy for W2: `NavigationLink(value: episode)` wrapping only the left content, action buttons outside it, `.navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }` on the container. |
| `Views/ProgressViews.swift` | `PipelineStepsView(progress:compact:)` and `PipelineInlineStatus(progress:)` — reuse both, don't write new progress UI. |

**Conventions that must hold** (all already established in this codebase):

- **Segment snapshotting.** `tick` runs 4×/sec against the `playbackSegments` snapshot, never SwiftData relationships. Anything that changes segments must call `player.refreshSegments()` or post `.listenArcEpisodeSegmentsDidChange`.
- **SwiftData lightweight migration.** Any new model property must be optional. This plan needs no new stored properties.
- **Swift 6 strict concurrency.** Notification handlers follow the existing pattern: `@objc private nonisolated func handleX(_:)` that hops via `Task { @MainActor in … }` — copy `handleInterruption` / `handleSegmentsChanged` exactly.
- **Never delete audio out from under `AVPlayer`.** W4 depends on this.
- **Precision asymmetry.** Never skip or discard real content to make a flow tidier.

### Build & verify

```sh
cd app && xcodegen generate --spec project.yml --project . --quiet
xcodebuild -project ListenArc.xcodeproj -scheme ListenArc \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Runtime checks use the Simulator (no speech models there, so use sample data): install the built `.app`, then `xcrun simctl launch <sim> app.listenarc -autoProcess 1 -openSample 1`, or Settings → Developer → "Load sample episode". `-startTab 2` opens the Queue directly, `-seedQueue 1` fills the queue with unprepared episodes.

---

## 2. Root cause of the queue bug

**There is no end-of-playback handling anywhere in the app.** `PlayerService` never observes `AVPlayerItem.didPlayToEndTimeNotification`, never sets `actionAtItemEnd`, and `tick` has no end-of-episode branch. When an episode reaches its end, `AVPlayer` simply stops at the final frame: `isPlaying` stays `true`, the mini player keeps showing the finished episode, and nothing consults the queue. The queue is a list the app reads *when you tap a row* and never again — it has never been a playback sequence.

So W1 is not a fix to broken advance logic; it is building the advance path that was never there.

---

## 3. Decisions (already made)

1. **"Next" = the queue's own order:** the oldest `addedToQueueAt` among queued episodes that are not `isCompleted`, excluding the one that just finished. This matches `QueueView`'s existing ascending sort and `BackgroundWork.pendingEpisodes`.
2. **Finishing an episode removes it from the queue** (`addedToQueueAt = nil`) and marks it played (`isPlayed = true`, `playedAt = .now`). It stays in the Feed, dimmed with the "Played" badge, until its retention window lapses — that lifecycle is already built and must not be duplicated.
3. **The 90% mark does *not* unqueue.** `persistPosition` already flips `isPlayed` at 90% for feed ordering; yanking a row out of the queue while the user is still listening would be surprising. Only actual completion (end of item, or an ad skip that lands at the end) unqueues.
4. **Replaying a finished episode starts from 0.** Without this, `load` would seek to a stored position at the very end, immediately fire end-of-item, and auto-advance again — an infinite skip through the queue. This guard is mandatory, not optional polish.
5. **Auto-advance never triggers processing.** `PlayerService` stays free of any `Pipeline` dependency; `RootView`'s foreground catch-up and the background tasks already prepare queued episodes.
6. **Reprocessing preserves user ground truth.** Re-running any stage deletes detector `AdSegment`s and `Chapter`s only. User segments (`source == .user`) and every `Annotation` survive — they are the training data the export feature exists to collect (`docs/plans/MVP.md` §5).

---

## 4. Work items

### W1 — Bugfix: the queue plays through

**Goal.** Finishing an episode marks it played, removes it from the queue, and starts the next queued episode automatically. Works from the lock screen and while backgrounded (the audio session is already configured for background playback).

**Where.** `Sources/Player.swift` only.

**Steps.**

1. **Observe end of item.** Add a stored `private var endObserverItem: AVPlayerItem?`. In `load(_:autoplay:)`, after creating `item`: remove any previous registration (`NotificationCenter.default.removeObserver(self, name: AVPlayerItem.didPlayToEndTimeNotification, object: endObserverItem)`), then `addObserver(self, selector: #selector(handleItemDidEnd), name: AVPlayerItem.didPlayToEndTimeNotification, object: item)` and store `endObserverItem = item`. Also set `player.actionAtItemEnd = .pause`. Tear the registration down in `stop()` and in `deinit` (the existing `deinit` already calls `NotificationCenter.default.removeObserver(self)`, which covers it — just clear `endObserverItem`).

2. **Handler**, following the file's existing isolation pattern:
   ```swift
   @objc private nonisolated func handleItemDidEnd(_ note: Notification) {
       Task { @MainActor [weak self] in self?.finishAndAdvance() }
   }
   ```
   Guard inside `finishAndAdvance` that the notification's item is still the current one by comparing `playbackGeneration` captured at load time — a stale notification from a replaced item must not advance the queue.

3. **`finishAndAdvance()`** (main-actor, on `PlayerService`):
   - Re-entrancy guard: `private var isAdvancing = false`; return early if set, clear on exit.
   - Mark the finished episode: `isPlayed = true`, `playedAt = .now` (only if not already set), `playPosition = assetDuration ?? episode.duration`, `addedToQueueAt = nil`. Save through `modelContext`.
   - Find the next episode (below). If none: call `stop()` — it releases the audio session and clears `current`, so the mini player disappears. Do not leave a finished episode loaded.
   - If found: `load(next, autoplay: true)`. If `load` returns `false` (unplayable URL), try the following candidate, continuing until the list is exhausted, then `stop()`.

4. **Next-episode query** — a small private helper using the attached `modelContext`:
   ```swift
   FetchDescriptor<Episode>(predicate: #Predicate { $0.addedToQueueAt != nil },
                            sortBy: [SortDescriptor(\.addedToQueueAt)])
   ```
   then filter out the finished episode's `guid` and anything `isCompleted`. If `modelContext` is nil, stop cleanly.

5. **Skip-to-end path.** In `tick`, after an ad skip seeks to `segment.end`, `AVPlayer` may never post end-of-item because the seek landed at (or past) the end. Immediately after the existing seek, if `segment.end >= (assetDuration ?? .infinity) - 0.5`, call `finishAndAdvance()` instead of continuing. This is the post-roll case and it is the common one — most episodes end with an ad block.

6. **Backstop.** Also in `tick`: if `assetDuration` is known and `safeTime >= assetDuration - 0.25` while `isPlaying`, call `finishAndAdvance()`. The re-entrancy guard makes this harmless when the notification also fires.

7. **Replay guard** (decision 4). In `load`, when computing the initial `time`: if `episode.isPlayed` and `episode.playPosition >= 0.95 * max(episode.duration, 1)`, start at 0 instead of the stored position.

8. **Lock screen.** In `configureRemoteCommands`, add `nextTrackCommand` calling `finishAndAdvance()`. Set `nextTrackCommand.isEnabled` in `load`/`finishAndAdvance` according to whether a next episode exists.

**Acceptance.**
- Build clean.
- Queue two episodes (`-seedQueue 1`), play the first, and seek to a few seconds before the end: playback continues into the second episode without a tap; the first leaves the queue, appears dimmed with "Played" in the Feed, and its `Annotation`s are untouched.
- With sample data, an episode whose final ad segment runs to the end advances at the skip rather than stalling.
- Playing the *last* queued episode to the end stops cleanly: no audio, mini player gone, audio session released (music from another app can resume).
- Tapping play on an already-finished episode starts it from 0:00 and does **not** immediately jump to another episode.
- The lock-screen next-track control advances, and is disabled when the queue is empty.

---

### W2 — Tapping a queue row opens the episode page

**Goal.** A queue row behaves like a Feed row: tapping the artwork/title area pushes `EpisodeDetailView`; the play button still plays.

**Where.** `Views/QueueSettings.swift` (`QueueView`, `QueueRow`).

**Steps.** Copy the `FeedEpisodeRow` structure exactly: wrap only the artwork + text block in `NavigationLink(value: episode)`, leave the play button and the pipeline-progress area outside it, and add `.navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }` to the `List` inside `QueueView`'s existing `NavigationStack`. Keep `.onDelete` and `EditButton` working — verify in the Simulator that swipe-to-delete and Edit mode still function with the links in place.

**Acceptance.** Build clean; tapping a queue row opens the same page the Feed opens; the play button plays without navigating; swipe-to-delete still unqueues.

---

### W3 — The expanded player shows episode state and where to go next

**Goal.** Expanding the mini player gives status (download/processing), quick facts (ads, chapters, downloaded vs streaming), and navigation to the transcript, the ad editor, and the episode page.

**Where.** `Views/PlayerView.swift`.

**Steps.**

1. Add `@Environment(Pipeline.self) private var pipeline` — `RootView` already injects it at the sheet boundary, so nothing else is needed.
2. **Make the sheet scrollable.** The current fixed `VStack` has no room left. Wrap the stack in a `ScrollView`, keep the artwork at its current size, and let the new content live below the speed row.
3. **Status block**, directly under the speed row:
   - When `episode.processing != .ready`: `PipelineStepsView(progress: pipeline.progress(for: guid) ?? Pipeline.forecast(for: episode))`, plus a "Prepare now" button when `!(live?.isWorking ?? false)` calling `pipeline.process(episode)` — same conditions `QueueRow` uses.
   - When `.ready`: a single compact line — `Ready · N ads · M chapters` (`episode.activeAdSegments.count`, `episode.chapters.count`), plus `Downloaded` or `Streaming` from `episode.isDownloaded`.
   - Show `PipelineInlineStatus` when `progress.failure != nil` so a failed episode says so in the player instead of looking merely unprepared.
4. **Navigation rows** below the status block, as plain `NavigationLink`s with labels (the toolbar icons stay; these are the discoverable versions):
   - "Transcript & chapters" → `TranscriptView(episode:)` (`text.quote`)
   - "Ads and transcript" → `AnnotationView(episode:)` (`scissors`)
   - "Episode details" → `EpisodeDetailView(episode:)` (`info.circle`)
5. Keep the existing current-chapter row under the scrubber; it stays the fastest path to the transcript.

**Acceptance.** Build clean. With sample data, expanding the player shows "Ready · 2 ads · 3 chapters · Downloaded" and three working navigation rows. On an unprepared episode it shows the three-stage progress and a working "Prepare now". The sheet scrolls on the smallest supported device without clipping the controls.

---

### W4 — Re-download and reprocess from the episode page

**Goal.** `EpisodeDetailView` can re-run any stage of the pipeline: re-detect ads (instant), re-transcribe (keeps the audio), or re-download the audio and start over.

**Where.** `Sources/Pipeline.swift` (new API), `Views/AnnotationView.swift` (`EpisodeDetailView`).

**Steps.**

1. **`Pipeline.reprocess(_ episode: Episode, from stage: ReprocessStage)`** with
   ```swift
   enum ReprocessStage { case adDetection, transcription, download }
   ```
   Behavior, in all cases guarded by `guard !isRunning(episode.guid)`:
   - **`.adDetection`** — call the existing `redetect(_:)`. It already deletes detector segments, re-runs `AdDetector`, saves, and posts `.listenArcEpisodeSegmentsDidChange`. Nothing else to do.
   - **`.transcription`** — delete detector `AdSegment`s (`source == .detector`) and all `Chapter`s, set `transcriptJSON = nil`, set `processing = .none`, save, then call `process(episode)`. Because the audio file is still on disk, `process` skips the download and starts at transcription.
   - **`.download`** — everything `.transcription` does, plus: delete the audio file at `episode.localURL` and set `localFileName = nil` **before** calling `process(episode)`.
   - In every case, post `.listenArcEpisodeSegmentsDidChange` (and `.listenArcEpisodeChaptersDidChange` where chapters were deleted) so a live player refreshes its snapshot.
2. **Never delete audio under the player.** In `.download`, if the episode is currently loaded, the caller must stop playback first — see step 3. Belt and braces: `reprocess` itself asserts nothing about the player, so the guard lives in the view where the player is available.
3. **UI** — a new "Reprocess" section in `EpisodeDetailView`, below the existing actions:
   - "Re-run ad detection" (`arrow.triangle.2.circlepath`) — no confirmation, it is instantaneous and non-destructive.
   - "Re-transcribe episode" (`waveform.badge.magnifyingglass`) — `.confirmationDialog` warning that transcription takes about `Estimates.format(Estimates.transcriptionSeconds(audioDuration:))`.
   - "Re-download audio" (`arrow.down.circle`) — `.confirmationDialog`; only shown when `episode.isDownloaded`.
   - For both destructive actions: if `player.current?.guid == episode.guid`, call `player.stop()` before invoking `reprocess`, and say so in the dialog ("This will stop playback.").
   - Disable all three while `pipeline.isRunning(episode.guid)`.
   - Footer: "Your ad corrections are kept." — true by decision 6, and worth saying.
4. Existing "Prepare episode" button stays as-is for never-processed episodes.

**Acceptance.** Build clean.
- With sample data: "Re-run ad detection" leaves the same segments (the detector is deterministic) and the view refreshes without a restart.
- On a real device with a prepared episode: "Re-transcribe" clears and rebuilds the transcript, ad segments, and chapters; the audio file on disk is not re-fetched (verify the download stage reports "done" immediately).
- "Re-download audio" removes the file, re-downloads, and runs the full pipeline; if that episode was playing, playback stops first and no crash occurs.
- User annotations and any user-created ad segments survive all three.

---

### W5 — Adjacent: make queue reordering real (small)

**Flagged, not requested.** `QueueView` shows an `EditButton` and attaches `.onMove { _, _ in }` — the app offers drag-to-reorder and silently discards it. W1 makes queue order determine what plays next, so a no-op reorder becomes a real correctness problem rather than a cosmetic one.

**Fix.** Implement the closure by rewriting `addedToQueueAt` for the affected rows: take the sorted array, apply `move(fromOffsets:toOffset:)`, then reassign evenly spaced timestamps (e.g. `Date.now.addingTimeInterval(Double(index))` from a fixed base) so the ascending sort reproduces the new order, and save. If you would rather not touch ordering semantics, the alternative is to remove `.onMove` and the `EditButton`'s move affordance — but do one or the other, not neither.

**Acceptance.** Dragging a row in Edit mode changes the order, the order survives leaving and re-entering the tab, and the episode that plays next after a finish matches the visible top of the queue.

---

## 5. Sequencing

| Order | Item | Depends on |
|---|---|---|
| 1 | W1 auto-advance | — |
| 2 | W5 reorder | W1 (makes order meaningful) |
| 3 | W2 queue row navigation | — |
| 4 | W3 player detail | — |
| 5 | W4 reprocess | — |

W1 first: it is the reported bug and the only item with subtle failure modes. W2–W4 are independent and can land in any order after it.

Commit per work item, prefixed `W<n>:`. Each commit must build clean and pass the item's acceptance checks in the Simulator.
