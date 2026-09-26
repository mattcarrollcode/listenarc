# Bug fix plan — playback, mini player, duration

**Status:** Ready to implement · **Created:** 2026-08-24 · Found in device testing, all fixable and verifiable in the Simulator

Eight reported issues. **Two of them are the same bug**, and that bug explains the "multiple podcasts" pattern — so it leads.

---

## 1. Episode duration is wrong, and it silently drops end-of-episode ads

**Reported as two issues:** an episode marked 8:30 kept playing past 8:30, and across multiple podcasts the ads at the end of the episode were never skipped. Same root cause.

### Why it happens

`Episode.duration` comes from the feed's `itunes:duration` tag. **Dynamic ad insertion makes that number wrong by construction** — ads are stitched in at download time, so the file on disk is always *longer* than what the publisher declared. That is the whole reason this app exists, and the player currently trusts the publisher's number anyway.

The failure chain, all in `Player.swift`:

1. `load()` sets `self.duration = validDuration(episode.duration)` — the feed's 510s.
2. `tick()` only adopts the real asset duration `if duration <= 0`. It is 510, so **the real duration is never read**.
3. `validPlaybackSegments` clamps each segment: `end = min(segment.end, duration)`. An ad detected at 650–700s in a genuinely 700s file becomes `end = 510`, which fails the `end > start` guard and is **dropped from the list entirely**.
4. `validTime` clamps `time = min(value, duration)`, so the playhead freezes at 8:30 while audio keeps playing.

Step 3 is the missed-ads bug: **every ad beyond the declared duration is discarded before playback starts.** Since DAI usually appends a post-roll, that is reliably the last ad break in the episode — matching "multiple podcasts, end of episode".

Step 4 is the visible symptom. 2.5× speed didn't cause any of this; it just reaches the end sooner, so it shows up faster.

### Fix

- **The asset is the authority on duration.** Load `AVAsset.load(.duration)` for the item and use it as soon as it resolves. Treat `episode.duration` as a placeholder for display only, until the real value arrives.
- Persist the measured duration back onto the episode once known, so lists and forecasts stop lying after first play.
- **Never clamp ad segments to a duration we aren't sure of.** Drop the `min(segment.end, duration)` clamp; only reject segments that are malformed on their own terms (`end > start`, both finite, `start >= 0`).
- Stop clamping `time` to a placeholder duration — clamp only once the asset duration is known.
- Have the pipeline record the true decoded duration at transcription time (it already opens `AVAudioFile`), so an episode that has been processed never carries a wrong duration.

### Verifying
A processed episode whose file is longer than its feed metadata: the scrubber should run to the true end, and the final ad break should skip. The benchmark corpus has real examples — several top-100 episodes have post-rolls past the declared duration.

---

## 2. User-annotated ads are not skipped

**Reported:** mark an ad by hand, hit play, it plays through the ad anyway.

### Why it happens

`load()` snapshots the ad list once into `playbackSegments`. Annotating an episode inserts a new `AdSegment` with `source: .user`, but the player is holding a stale array and never looks again. Pressing play on an already-loaded episode doesn't call `load()`, so the snapshot survives.

The snapshot exists for a good reason — `tick` runs four times a second and shouldn't touch SwiftData relationships that often — so the fix is to refresh it on change, not to remove it.

### Fix

- Recompute `playbackSegments` whenever the episode's segments change: on `load`, on `play`, and via an explicit `refreshSegments()` that the annotation UI calls after inserting or rejecting a segment.
- Also refresh after the pipeline finishes detection, so an episode processed while it is loaded starts skipping without a reload.
- Sanity-check the ordering: `activeAdSegments` already filters `.notAnAd`, so a rejected detector segment must disappear from playback too — same path, worth an explicit test.

### Verifying
Load an episode, annotate a span in the transcript view, press play, confirm the skip fires. Then reject a detected segment and confirm it stops skipping.

---

## 3. Mini player: no swipe to dismiss, tap target is unreliable

**Reported:** should be able to swipe the mini player away to stop playback, and tapping anywhere on it should open the full player.

### Why it happens

`MiniPlayer` sets `.contentShape(Rectangle())` and `.onTapGesture`, but the play/pause `Button` inside claims its own hit area, and the accessory's own gesture handling competes with the tap. There is no dismiss gesture at all.

### Fix

- Add a downward `DragGesture` that, past a threshold, stops playback and clears `current` — with a new `stop()` on `PlayerService` that pauses, tears down the observer and player, persists the play position, and clears Now Playing info.
- Make the whole row a tap target that opens the full player, with the play/pause button as the only excluded region. Keep the button `.buttonStyle(.plain)` and give the row an explicit `simultaneousGesture` or move the tap onto a background layer so the button no longer competes.

### Verifying
Tap the artwork, the title, and the empty space between them — all three should open the player. Tap play/pause — it should toggle without opening. Swipe down — playback stops and the accessory disappears.

---

## 4. Focusing the app pauses whatever else is playing

**Reported:** bringing the app to the foreground stops background music even when the app isn't playing anything.

### Why it happens

`PlayerService.init()` calls `configureSession()`, which does `setCategory(.playback)` **and `setActive(true)` immediately**. `PlayerService` is constructed when `RootView` first appears, so simply opening the app seizes the audio session and interrupts whatever was playing.

### Fix

- Set the *category* at init (harmless, no interruption), but **only call `setActive(true)` when playback actually starts**, in `play()`.
- Call `setActive(false, options: .notifyOthersOnDeactivation)` when playback stops or the mini player is dismissed, so other apps resume rather than staying ducked.
- Add interruption handling (`AVAudioSession.interruptionNotification`) — currently a phone call leaves the player in a wrong state.

### Verifying
Start music in another app, launch ListenArc, confirm the music keeps playing. Then press play in ListenArc and confirm it takes over.

---

## 5. Library scrolling is choppy

**Reported:** the library section is sometimes choppy.

### Why it happens

Two compounding causes:

1. **`tick` writes `episode.playPosition` to SwiftData four times a second.** Every write invalidates the `@Query` that `LibraryView` observes, so the entire grid re-evaluates 4×/sec during playback. This is almost certainly the dominant cause, and it only happens while playing — matching "sometimes".
2. `Artwork` re-decodes on first appearance per cell; at 160pt in a grid the full-size images (1400×1400) are decoded on the main thread.

### Fix

- **Throttle position persistence.** Keep `time` updating in-memory at 4 Hz for the scrubber, but write `playPosition` to the model at most every ~5 seconds, plus immediately on pause, stop, seek, and backgrounding. Nothing needs second-accurate resume.
- Downsample artwork to the display size before caching, and decode off the main thread (`preparingThumbnail` on a background task), keyed by URL *and* target size.
- Confirm with Instruments' Time Profiler or a simple frame-drop check rather than by eye.

### Verifying
Scroll the library while an episode plays. Compare re-render counts before and after with a temporary body counter.

---

## 6. Random crash while playing

**Reported:** one crash during playback, not reproduced.

**No fix proposed yet — there is nothing to fix until it is identified.** Guessing here would mean changing working code on a hunch.

### How to find it

The last playback crash was solved by reading the actual report rather than theorising, and the same route works:

1. Reproduce in the Simulator, then parse the newest `~/Library/Logs/DiagnosticReports/ListenArc-*.ips` — it carries the faulting thread and symbolicated frames.
2. If it only appears on device, trigger it via `devicectl` with `--console` and pull the report.

### Candidate areas, in order of suspicion

- **Actor isolation in a callback.** `PlayerService` is `@MainActor`, so any closure handed to a framework that calls back on another queue traps under Swift 6. This exact bug caused the last crash (`MPMediaItemArtwork`). Audit remaining escaping closures: the remote-command handlers and the periodic time observer.
- **SwiftData access from `tick`** while the object is being deleted or its context is changing.
- **Player teardown races** — `stop()` (new in issue 3) will add another teardown path; make sure the observer, the artwork task and the player are torn down in one place.

Adding the fix for issue 5 (fewer SwiftData writes) also shrinks the window for the second candidate.

---

## Suggested order

1. **Duration + end-of-episode ads** — the actual product failing at its one job.
2. **User annotations not skipped** — same, and it makes annotation feel broken.
3. **Audio session** — hostile to other apps, small fix.
4. **Mini player gestures** — visible, cheap.
5. **Library choppiness** — also reduces crash surface.
6. **Crash** — ongoing; capture a report first.

Items 1, 2, 4 and 5 are fully verifiable in the Simulator. Item 3 is testable there too (play music on the Mac, launch the app). Item 6 needs a reproduction before it can be worked.
