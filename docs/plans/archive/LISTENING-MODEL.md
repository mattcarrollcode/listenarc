# Listening model and playback fixes

Status: done October 1, 2026 (the guard in §1.1 and the single-screen design
in §2). Its last device checks moved to
[the episode screen plan](../EPISODE-SCREEN.md#progress) on December 7.

## 1. Bugs

### 1.1 Up Next replays the episode that just finished

**Guard shipped October 1:** a play on a finished episode at its end moves on
instead of restarting, and continuation never wraps (unit tested). The root
cause on the device is still to confirm with a diagnostics capture.

What the code does: when an episode ends, `PlayerService.finishAndAdvance`
reads Up Next, marks the episode played and removes it, then loads the first
unplayed episode *below* it, matched by episode ID, not by index. The
finished episode is filtered out. A simulator test of exactly this case (three
queued episodes, the middle one played to the end, Watch handoff delayed)
advances correctly to the third. So the fault is on the real-device path, not
in the queue order. Likely causes, in order:

1. **The end is missed, then a later "play" rewinds.** An episode is marked
   played at 90% (`checkpoint`), and `play()` restarts any played episode from
   0. If the end-of-item event does not advance (a progressive download whose
   reported length exceeds the audio, a post-roll skip to the very end), the
   player sits at the end; the next play from AirPods, the lock screen,
   CarPlay or an interruption ending restarts the same episode. That looks
   exactly like a replay.
2. **Duplicate episode rows** for the same audio (a browsed show later
   followed, a legacy GUID, a synced copy), so "next" is the same episode.
3. **A Watch or sync update reopening** the finished episode.

Steps:

- Reproduce on the phone with diagnostic logging on; export and read
  `playback.finish_advance`, `playback.load` and `playback.observation`.
- Add a simulator test with a real `AVPlayer` and three short local files:
  downloaded, progressive, and one whose last ad runs to the end.
- **Fix regardless of cause:** a generic play never restarts a finished
  episode. Play on a finished current episode advances to the next; only an
  explicit "Play again" restarts. End-of-item detection also fires when a
  skip or seek lands within the last second.

### 1.2 Crash while playing with the phone locked

**Found and fixed October 1** from TestFlight crash reports (builds 103 and
149, same signature): `EXC_BREAKPOINT` in libdispatch from closure #3 of
`WatchSync.requestHandoff`, called on WatchConnectivity's queue. The
`sendMessage` reply and error handlers, written inside the main-actor
`WatchSync`, inherited its isolation and trapped when WatchConnectivity
called them off the main thread. It fires when a new episode starts while
the Watch is reachable — the next episode after one ends (a Siri skip past
the end, or the end while locked), so likely the locked-playback crash too.
The handlers are now `@Sendable` (nonisolated) and hop to the main actor.
Confirm on device; the rest of this section is the earlier triage.

No crash logs are on this Mac and the phone was not connected, so the cause
is not known yet.

- **Collect evidence:** Xcode → Organizer → Crashes (TestFlight builds);
  on the phone, Settings → Privacy & Security → Analytics & Improvements →
  Analytics Data → `ListenArc-*.ips` and `JetsamEvent-*.ips` (memory kills do
  not show as crashes); a diagnostics export; Settings → Advanced →
  background history. Note the build and whether it started with the
  September 27 build.
- **Suspects:** Prepare while playing (on by default since September 27)
  runs transcription, the ad model and chapters while audio plays in the
  background, which can hit the background CPU limit (`EXC_RESOURCE`) or
  memory limit (jetsam); the progressive-download resource loader; a
  main-thread stall during audio session changes (watchdog).
- **Fix by cause.** If it is resource use: while backgrounded, run one stage
  at a time at utility priority, and pause on serious thermal state or Low
  Power Mode.
- **Catch the next one:** record MetricKit crash and hang diagnostics into
  the local diagnostics log at next launch (nothing uploaded).
- **Test:** two hours locked on headphones, Prepare while playing on and off.

### 1.3 Also open

A fully prepared episode once showed only "Downloaded" ([backlog](../BACKLOG.md)).

## 2. The listening model

**Implemented October 1, 2026** as the single-screen design (mocks:
the "Single screen" page of the design canvas): Home with a pinned playlist,
playlists and shows; everything else in sheets; the Queue built by hand and
rules playlists (All Episodes built in); playback continuing through the list
it started from, never wrapping; one episode on its own stops at its end; a
finished episode is never restarted by a generic play. How it works:
[docs/app.md](../../app.md#browsing-and-preparation).

Also done October 1: playlists in backup and sync (as preferences),
hand-built playlists ("Add to Playlist"), per-playlist CarPlay and Apple
Watch choices, Mark Played, Settings regrouped, AppTab retired.

Still to do: a device check of the pinned section's episode count on an SE
and a Pro Max, and of Now Playing fitting above its bar on small screens
(see [the episode screen plan](../EPISODE-SCREEN.md)).
