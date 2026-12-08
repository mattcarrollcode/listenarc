# One episode screen, and a mini player everywhere

Status: first version shipped November 23, 2026 (build 171); the second pass,
[one layout](#second-pass-one-layout), shipped in build 173; the third pass,
[vertical space](#third-pass-vertical-space), is implemented with option A.
Left (December 7): the device and accessibility checks under
[Still open](#progress) and the [third pass's](#third-pass-vertical-space) checks, and
recapturing screenshots 3 and 5.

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
   [LISTENING-MODEL](archive/LISTENING-MODEL.md) into step 7.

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
- From the [listening model](archive/LISTENING-MODEL.md) (December 7): on an
  SE and a Pro Max, how many episodes the pinned section shows, and whether
  Now Playing fits above its bar on small screens.

## Second pass: one layout

Feedback on build 171: Play still changes the page too much. The top
swaps to a full-screen player, the page drops below the fold, and a fixed bar
appears. Playing should keep the episode page exactly as it is and add the
controls into it.

### Layout

The same page in both states, top to bottom:

1. Toolbar: the show's title and ⋯ (no "Playing from" title).
2. Header: artwork (76 pt), show and date, title, "21 min · 2 ads · 19 min
   without".
3. Action row: Resume/Play, Queue, Playlist. While playing, Resume/Play
   leaves the row; the big play/pause button below replaces it.
4. **Player block, only while this episode is loaded**:
   - "Playing from Queue" eyebrow, with the "2 ads to skip / skipped" badge.
   - `ArcTimeline` (scrubber with ads), times, current chapter name.
   - Back 15, play/pause, forward 30, at today's sizes.
   - Buffering, progressive download and playback error notices.
   - Speed, Sleep, Transcript, AirPlay as an in-page row, not a fixed bar.
5. Readiness card ("Ready · downloaded"), then chapters, transcript, Apple
   Watch and show notes, unchanged. The playing chapter is marked.

Play inserts the player block below the action row, animated, without moving
the header or scroll position. Pause keeps it; it leaves only when another
episode loads or playback stops.

### Changes in `EpisodeScreen.swift`

- Remove `playerTop`, `episodeTop`, the frame-size tracking (`size`,
  `onGeometryChange`, `minHeight`), `detailsHint` and the `Anchor.page`
  scroll target.
- Always render `header` and `actions`; `actions` drops its Play button when
  `isCurrent`.
- New `playerBlock(episode)` built from today's `titleRow` badge,
  `ArcTimeline`, chapter label, `controls`, `notices` and the bar's four
  items; shown when `isCurrent`, with an opacity-and-move transition.
- Bottom bar: drop the `.safeAreaInset` bar; `BarItem`, `SleepTimerMenu`
  and `RoutePicker` move into the block as a row.
- Toolbar: drop the `.principal` "Playing from" item and keep
  `navigationTitle` as the show's title in both states.
- Keep: skip toast and haptic, `showsCurrentEpisode` (mini player stays
  hidden on this screen), chapter tap to play, ⋯ menu, Now Playing following
  the player.

### Other files

- `docs/app.md`: describe the single layout.
- App Store screenshots: shot 3 ("The arc over every ad") used the large
  artwork Now Playing. With the 76 pt header it becomes the episode page with
  the player block; recapture with `brand/app-store/capture.sh`, and decide
  whether the caption still fits.

### Checking it

Simulator, iPhone 17 and an SE-sized device if one renders, light and dark,
largest Dynamic Type:

- Not playing → Play: header and pills stay put; the block appears under
  them; readiness and chapters move down; no fixed bar.
- Mini player → Now Playing: the same layout, scrolled to the top.
- Pause, seek on the scrubber, skip ±, chapter tap, speed, sleep, transcript,
  AirPlay, ad skip toast and Undo, Stop playback.
- Playback moves to the next episode: Now Playing follows; a list-opened
  episode drops its block and shows Resume again.
- Hosted test suite; no new tests (layout only).

## Third pass: vertical space

Feedback on build 173: the layout is right, but it spends height on things
that repeat or look out of place.

1. **Action row while playing.** The Queued and Playlist pills under the
   header look out of place once the player is there. While this episode is
   loaded the row goes away; "Add to Queue / Remove from Queue" and "Add to
   Playlist" move into ⋯ (the same items `EpisodeContextMenu` already has).
   "Playing from Queue" above the timeline still says where it plays from.
   Not playing: Play, Queue, Playlist as now.
2. **Duplicate Transcript.** The bar's Transcript item goes; the Transcript
   card on the page stays.
3. **Speed, sleep, AirPlay** (choose one; A recommended):
   - **A. Flank the transport.** `1×` (opens the speed sheet) left of back
     15 and a sleep moon (the sleep menu; a countdown replaces the moon while
     it runs) right of forward 30, as 34 pt round buttons. AirPlay moves to
     the toolbar beside ⋯. Play shrinks to 72 pt and the skips to 48 pt so
     the five fit 335 pt (SE width less padding). No added height.
   - **B. One chip row** under the controls: `1×`, Sleep, AirPlay as
     single-line capsules, about 32 pt tall (the bar row is about 62).
4. **Readiness card.** No "Steps" row. A chevron at the trailing edge,
   centered on the title and meta lines; tapping the card toggles the steps
   inline and turns the chevron. Prepare/Retry, when shown, sits before the
   chevron. Not prepared: no chevron (there are no steps yet).

### Changes

- `EpisodeScreen.swift`: `actions` returns nothing while `isCurrent`;
  `moreMenu` gains the queue and playlist items while `isCurrent`
  (reuse `EpisodeQueueButton` and `AddToPlaylistMenu`); `barRow` and
  `BarItem` go; `controls` takes speed and sleep (A) or a chip row follows
  it (B); AirPlay `RoutePicker` moves into a `ToolbarItem` (A);
  `readinessCard` drops the `DisclosureGroup` for a tappable header and an
  `if showingSteps` block.
- `SleepTimerMenu` gets a compact label (icon, or countdown text).
- Screenshots 3 and 5: recapture.

### Checking it

iPhone 17 and the smallest simulator that renders, light and dark, largest
Dynamic Type (the transport row may need to wrap speed and sleep below it):
the five transport items fit without truncation; speed sheet, sleep menu and
countdown, AirPlay picker from the toolbar; queue and playlist from ⋯ while
playing; readiness card expands and collapses; Prepare still works on an
unprepared episode; VoiceOver labels on the new buttons.
