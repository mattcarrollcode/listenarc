# One episode screen, and a mini player everywhere

Status: implemented November 23, 2026; what is left is under [Progress](#progress).

## Why

An episode has two screens today, and they send you back and forth:

- **Now Playing** (`PlayerView`), a sheet from Root: artwork, timeline,
  controls, the speed/sleep/transcript/AirPlay bar. Its ⋯ menu pushes
  **Episode details** inside it.
- **Episode details** (`EpisodeDetailView`, in `EpisodeSheet`), a sheet
  from a show, a playlist or Home: header, Play/Queue/Playlist, readiness,
  chapters, transcript link, Watch, show notes. Its Play opens Now Playing as
  another sheet on top.

So "play from an episode" stacks Now Playing over Episode details, which can
push Episode details again. The two screens show the same episode, and the
same transcript, chapters and readiness, in two layouts.

The mini player (`MiniPlayer`) is only inset at the bottom of Home. Every
sheet (a playlist, a show, an episode, search, settings) covers it, so the
way back to what is playing is to dismiss sheets until Home shows.

## What changes

1. **One screen per episode, `EpisodeScreen`.** It replaces `PlayerView`,
   `EpisodeDetailView` and `EpisodeSheet`. When its episode is the one
   loaded in the player, the top is the player; otherwise the top is the
   episode with Play. Below the top, both are the same page.
2. **Now Playing is that screen for the current episode.** The mini player
   opens it, and it follows the player: when playback moves to the next
   episode, the screen moves with it. An episode opened from a list stays
   on that episode; if playback moves away, its top turns back into Play.
3. **Play turns the screen into Now Playing in place.** No second sheet.
4. **The mini player is on every screen while something is loaded**, at the
   bottom of Home, of every sheet and of every screen pushed inside one,
   except a screen that is showing the current episode.

## The screen

Top, when this episode is loaded (today's Now Playing, unchanged in
behavior):

- Toolbar: "Playing from <source>"; ⋯.
- Artwork, title and show, skipped-ads badge, `ArcTimeline`, current chapter
  (tap: jump to the chapter list below), back 15 / play / forward 30,
  buffering, progressive download, playback error.
- The fixed bottom bar: speed, sleep, transcript, AirPlay.
- The skip toast and haptic.
- It still fits above the bar without scrolling; the artwork gives way on
  short screens as now. The page below starts under the fold.

Top, when it is not loaded (today's Episode details header):

- Toolbar: the show's title; ⋯.
- Artwork (smaller), date, title, "38 min · 2 ads · 34 min without".
- Play/Resume, Queue, Playlist.
- No bottom bar.

The page below, in both cases:

- Readiness card with Prepare/Retry and the steps (replaces the player's
  `PlayerReadiness`; collapsed to one line once ready).
- Chapters (tap: play from there; replaces `ChapterListSheet`).
- Transcript; "Mark a missed ad".
- Send to Apple Watch.
- Show notes.

One ⋯ menu: Skip ads for this show, Find ads again, Transcribe again…,
Download again…, Go to show, and Stop playback when loaded. "Episode
details" goes away.

Switching the top between the two states animates in place (matched
artwork), so Play feels like the page opening up rather than a new screen.

## Mini player everywhere

Every sheet is presented through `appSheet` (`Views/Sheets.swift`), so the
inset goes there once, around the sheet's `NavigationStack`, which also
covers screens pushed inside it (for example search → episode). Home keeps
its own inset.

- **Hidden on the current episode's screen.** `EpisodeScreen` reports
  "showing the current episode" with a preference; the inset hides when it
  is set. Check that a preference from a pushed destination reaches the
  stack's container; if not, the screen sets it through an environment
  binding the inset provides.
- **Opening Now Playing from inside a sheet.** A sheet cannot be presented
  from Root while another is up, so each presentation level (Root and each
  `appSheet`) gets its own Now Playing presentation and passes an
  `openNowPlaying` action down the environment. The mini player and the
  list Play buttons (Home's pinned Play, playlist Play, show and playlist
  swipe Play, `EpisodeActionButtons`) call it instead of setting
  `app.showingPlayer`. The `listenarc://up-next/play` deep link keeps using
  Root's level after dismissing open sheets.
- **Small sheets are left alone**: speed, chapter and confirmation sheets
  with their own detents do not get the inset.
- Sheet content scrolls clear of it (a safe-area inset, not an overlay).

## Steps

Each its own commit; simulator only.

1. **Check today's behavior** on the simulator: from a playlist → episode →
   Play, does Now Playing appear over two sheets, or does SwiftUI refuse
   the presentation? It decides whether step 3 also fixes a bug.
2. **`EpisodeScreen`**: move `EpisodeDetailView`'s page and `PlayerView`'s
   top into one view with the two top states; delete `PlayerRoute`,
   `EpisodeSheet`, `ChapterListSheet` and the `.details` route.
3. **Presentation**: `openNowPlaying` per level; replace every
   `app.showingPlayer = true`; Play on an episode's own screen loads it
   without presenting anything.
4. **Mini player inset** in `appSheet`, the hide preference, Home unchanged.
5. **Debug and screenshots**: `-debugScreen player` and `episode` open
   `EpisodeScreen` in each state; recapture `player-*` and `episode-*` with
   `brand/app-store/capture.sh`.
6. **Docs**: `docs/app.md` (browsing paragraph), `docs/design-system.md`;
   drop the "Now Playing fitting above its bar" check from
   [LISTENING-MODEL](LISTENING-MODEL.md) into step 7.

## Checking it

On the simulator, SE and Pro Max sizes, light and dark, largest Dynamic
Type, VoiceOver:

- Home → playlist → episode → Play: the same screen becomes Now Playing;
  no second sheet; no mini player on it.
- Pull it down: the playlist sheet shows the mini player; tap it: Now
  Playing over the playlist.
- Show → episode (not playing) while another plays: mini player at its
  bottom; Play switches the screen and hides it.
- Search → pushed episode; Settings: mini player present.
- Playback advances (Queue): Now Playing follows; a list-opened episode
  screen turns back to Play and shows the mini player.
- Stop playback from ⋯: mini player gone everywhere.
- Chapter tap, transcript, mark a missed ad, speed, sleep, AirPlay still
  work from the merged screen.

Unit tests only where logic moves out of views (which top state, whether
the mini player shows); the navigation is checked by hand as above.

## Not changing

Home's layout, the Watch app, CarPlay, widgets, `PlayerService`, and the
transcript screen.

## Progress

November 23, 2026:

- **Step 1**: confirmed. Before this change, Play on an episode opened from
  a playlist logged "only presenting a single sheet is supported" and Now
  Playing never appeared; this change fixes it.
- **Steps 2–4, 6** done. Checked on the iPhone 17 simulator: playlist →
  episode → Play becomes Now Playing in place; the mini player shows on the
  Queue, Home and Search sheets and opens Now Playing over them with no
  presentation warning; it is hidden on Now Playing, on a transcript pushed
  from it, and on the playing episode pushed from Search; Stop playback
  dismisses Now Playing and removes the mini player.
- Differences from the design above: the top switches with a cross-fade, not
  a matched artwork move; the `listenarc://up-next/play` link still opens
  Now Playing at Root without dismissing sheets.

Still open:

- An SE-sized check: the iPhone SE simulator on iOS 27 rendered nothing,
  even Home, so it was not checked.
- At the largest Dynamic Type sizes the Now Playing top (title row, badge,
  fixed bar) is cramped, as it was before this change.
- VoiceOver pass over the merged screen.
