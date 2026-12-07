# How the app works

Behavior reference for ListenArc on iPhone and Apple Watch. For building and
testing, see [testing.md](testing.md); for the visual system, see
[design-system.md](design-system.md).

## Browsing and preparation

There is one screen, Home (`HomeView`): the pinned playlist's first few episodes, the playlists, and the followed shows. Everything else — a playlist, a show, an episode, search, settings, Now Playing — opens as a sheet over it and is dismissed by pulling down.

An episode has one screen (`EpisodeScreen`) with one layout: the header, Play, Queue and Playlist, then readiness, chapters, transcript, Apple Watch and show notes. While it is the episode loaded in the player, the player takes the action row's place: where it is playing from, the timeline with the episode's structure, the current chapter between previous and next, and speed, back 15, play/pause, forward 30 and sleep in one row; AirPlay sits in the toolbar, and Queue and Playlist move into ⋯. The readiness card shows its steps when tapped. The episode's ⋯ menu has **Skip in this episode…**, which overrides the show's skip choices for that episode (see [Chapters and ads](#chapters-and-ads)). Play adds the player in place; nothing else on the page moves. Now Playing is this screen for the playing episode.

While something is loaded, the mini player sits at the bottom of Home, of every sheet and of every screen pushed inside one, except a screen showing the playing episode. Tapping it opens Now Playing over whatever is showing: Root and every sheet each present their own (`openNowPlaying` in `Views/Sheets.swift`), since a sheet cannot be presented from a level that is already presenting one.

- **Playlists** (`Playlists.swift`): the Queue is built by hand (episodes with `addedToQueueAt`, reordered by dragging); every other playlist is built by rules (shows, played state, age, length, downloaded, priority shows, order) and evaluated when shown. All Episodes is the built-in rules playlist (every unplayed episode of the last 30 days, newest first). Playlists and the pin are preferences in `PlaylistStore` and travel with backup and sync.
- **Pinning:** one playlist at a time sits at the top of Home with Play and as many of its first episodes as fit (2–4). Pinning another replaces it.
- **Playback continues through the list it started from** (`PlaybackSource`): the Queue live, a rules playlist in the order it had when playback started, never wrapping to the top. An episode played on its own (from a show page or search) stops when it ends. A finished episode sitting at its end is never restarted by a play from headphones, the lock screen or CarPlay; playback moves on instead.
- **Preparing ahead:** each rules playlist can prepare its first N episodes (All Episodes: 3), alongside the Queue.

Search opens from Home: your shows and episodes by title, or new shows from the directory. Open a directory result to browse its episodes without following. Only followed shows appear in playlists or receive automatic feed refreshes. Following a browsed show later preserves its queued episodes and their prepared artifacts.

Preparation has three visible steps: Download, Transcribe, and Chapters (the model's pass, which finds the ads too, then the chapter titles). While titles are still being written the step says "Chapters ready, titles coming"; the episode is ready and its ads skip. Chapter progress and retry controls live inside the same preparation card.

## Background preparation

ListenArc prepares only what was asked for: the episode playing, **Prepare now**, the queue when **Automatically prepare queued episodes** is on (including episodes a show's **Add new episodes to queue** puts there), and a show's **Prepare latest episodes**. `PreparationScheduler` orders that work in those tiers and starts, in each window, what the window admits. Every stage saves progress as it goes, so short windows start work too:

- **Foreground and processing tasks** (`BGProcessingTask`s; one requires power, one does not, and **Only run background processing while charging** withdraws the second): everything.
- **The ~30 seconds after leaving the app, and background app refresh (~30 s):** download, transcription, the model's pass (one window at a time) and chapter titles.
- **Download deliveries:** attach the file, start the next download, and begin transcribing.
- **While playing in the background** (**Prepare while playing**, on by default): the playing episode first, then Up Next in order.

Nothing shows system UI — there are no continued-processing tasks or notifications — so an episode left mid-way finishes in these windows or at the next open. Settings → Advanced → Background history shows the last 20 background windows, and Advanced shows how much was ready at the last open. Design and device acceptance: [plans/archive/SILENT-BACKGROUND-PREPARATION.md](plans/archive/SILENT-BACKGROUND-PREPARATION.md) and [plans/archive/BACKGROUND-PREPARATION-NEXT.md](plans/archive/BACKGROUND-PREPARATION-NEXT.md); the overnight-charging check is in the [launch plan](plans/APP-STORE-LAUNCH.md#4-testing).

## Playing an episode that is not downloaded

It plays from its own download while that download arrives (`ProgressiveDownload.swift`): playback starts after the first seconds of data, the player shows the download's progress, and the finished file becomes the episode's download. With dynamic ad insertion a separate stream could carry different ads, so this is what lets the episode's transcript, ads and chapters apply to what is heard. If the download fails, playback continues from the stream without ad skipping. An episode whose background download is already in flight streams as before.

## Chapters and ads

One on-device model finds an episode's structure: typed chapters that cover it
end to end, the ads among them, and a title for each chapter. It is T5Gemma 2
fine-tuned on 822 episodes (`app/ListenArc/Resources/StructureModel`, FP16;
its weights come from `scripts/fetch-model.sh`), training and grading in [ad-detection-model/](../ad-detection-model/README.md)
and the [first-run report](ad-model/2026-12-06-structure-model-first-run.md).
Detection is English-only: an episode whose transcript is in another language
gets publisher and embedded chapters only, and no ads.

- **Two passes.** The detection stage (`Pipeline.detectAndPersist`) runs the
  model's encoder over 4,096-token windows, checkpointing each window's raw
  scores in Caches so a short background window still makes progress. Per-word
  type probabilities become chapters (a start where the start score is at
  least 0.8, at most one per 30 s; a chapter's type is its mean type) and,
  through the semi-Markov decoder with the frozen calibration and duration
  prior, ad intervals. The ads are stored as ad segments and the chapters as
  the episode's structure record (`Episode.structureJSON`). The chapter stage
  (`ChapterWorker`) then commits the chapters at once, untitled (each reads as
  its type), and writes their titles one by one with the model's title
  decoder, saving after each.
- **Types:** teaser, intro, content, promo, housekeeping, outro and ad. The
  timeline draws three groups: content is the bare line, the types around the
  show are muted blocks, ads are solid. The chapter list shows each chapter's
  time, title, duration and a badge for any type but content; back-to-back ad
  chapters collapse into one "Ad break" row.
- **Skipping:** Settings has a Skip section with a toggle per type
  (`SkipTypes.app`, `SkipTypes` in `app/Shared/SkipPolicy.swift`); only ads
  are on by default. A show's settings can use the app's choices or their own
  (`Podcast.skipTypes`), and an episode's ⋯ → **Skip in this episode…** can
  override both (`Episode.skipTypes`).
- **What is skipped is what the chapter list shows** (`EpisodeOutline.plan`,
  read by the player, the timeline, the transcript and the Watch). With the
  model's chapters, each skipped row goes from its start to the next row's,
  and back-to-back ads are one row, so no audio plays between ads and none of
  an ad's edges is heard. The detector's segments then add only the
  listener's own marks, and a part marked "Not an ad" plays. Without the
  model's chapters (publisher chapters, other languages, older analyses), ads
  skip by their detected segments. A row's context menu has **Don't skip this
  one** (for the current playback) and **Skip <type> in this show**. The toast
  names what it skipped, and Undo plays it.
- **Compute:** the compiled model is cached in Caches, keyed by model hash and
  OS build. The foreground uses the GPU and the background the CPU; never the
  Neural Engine. The Simulator cannot load the multifunction model on the GPU
  and falls back to the CPU.
- **Sources of chapters,** in precedence order: the publisher's feed
  (`podcast:chapters` JSON or Podlove Simple Chapters), chapters muxed into the
  downloaded audio, then the model. Publisher and embedded chapters take their
  types from the model's chapters they overlap most.
- **Upgrading:** a ready, unplayed episode prepared by an earlier model is
  prepared again. A rescan keeps chapters that are current for the same
  transcript. Bump `StructureTitles.generatorVersion` when titling changes
  enough that existing titles should be rewritten.
- **Sync:** the structure record and skip choices travel with backup and
  sync; CloudKit stores them in its generic payload records, so no schema
  change was needed.

## Backup and sync

Full-library backup and restore is available under **Settings → Your data →
Transfer & backup**. It transfers exact downloaded audio, preparation artifacts,
queue/progress and portable settings in an encrypted `.listenarcbackup` file.
Save the recovery key separately; it is required to import the file. Files,
iCloud Drive and AirDrop can carry the archive.

**Settings → Your data → Device sync** adds opt-in iCloud or encrypted nearby
sync, including exact downloads and prepared results. Nearby pairing needs no
account; iCloud uses the same Apple Account across devices. Production CloudKit
schema deployment and two-phone qualification are still release gates; see
[docs/plans/SYNC-REMAINING.md](plans/SYNC-REMAINING.md) and the
[device acceptance procedure](device-acceptance.md).

## Apple Watch

The watch app (`app/Watch`) plays episodes offline and skips what the iPhone would skip (ads and chapters of skipped types, sent as one list of spans) by the same rule as the iPhone, `PlaybackSkipPolicy` in `app/Shared/SkipPolicy.swift`. The iPhone sends the exact file it prepared, with its ads, chapters, and position as the transfer's metadata (`WatchEpisode` in `app/Shared/WatchTransfer.swift`). The watch never downloads its own copy: with dynamic ad insertion, another download of the same episode can carry different ads at different times.

- **Getting episodes there:** Open **Up Next → Apple Watch** and explicitly select episodes. A Watch copy is a subset of Up Next; queueing an episode alone does not send it. Preparation finishes download, transcription, ads, and chapters (or records why chapters are unavailable) before transfer. Removing an episode from Up Next cancels its transfer and removes its Watch copy. "On Apple Watch" means the Watch has reported the saved file, not just that the phone finished sending it. Copies selected in earlier versions remain available while queued.
- **Back to the iPhone:** the watch reports its position on pause or seek and every 15 seconds during playback, and reports finished episodes. An episode playing on the iPhone at the time keeps the iPhone's position. Ad corrections made on the iPhone reach the watch copy at the next sync.
- **On the watch:** a scrollable list of downloaded episode cards opens a full-screen, nonscrolling player with offline artwork, a scrolling title, the current chapter's title with the time remaining, and 15-second back / 30-second forward controls. The top-right library button reopens the current or last episode without resuming paused audio. The player's ⋯ sheet has AirPlay and quarter-step playback speed (0.5–3×), with no Playing Next row. The crown controls system volume; its indicator briefly appears beside the cover. Ad skipping and Undo remain active. Artwork is attached to new audio transfers and backfilled separately for older downloads.
- **Audio output:** the AirPlay row opens an in-app output sheet, never a second system player. Connecting requests the public watchOS audio-session route prompt without starting playback. Apple does not expose its always-presentable Podcasts route picker to third-party Watch apps; switching an existing output uses **side button → Control Center → AirPlay**.
- **Code:** `WatchSync` on the iPhone; `WatchSession`, `WatchLibrary`, and `WatchPlayer` on the watch. Diagnostic events are `watch.*`.

Installing a development build on a Watch is covered in [testing.md](testing.md#apple-watch-development-builds).

## Diagnostic logging

Diagnostic logging is available in Settings beside Developer, **off by default**. Enable it to reproduce a problem, then explicitly export and choose Save/Share. Captures stay local and are never uploaded automatically. See [diagnostics.md](diagnostics.md) for privacy, annotation content, and the offline reader.

## Schema and export compatibility

Annotation exports retain the existing episode/prediction/annotation/transcript fields and add versioned run provenance. Consumers must tolerate additive fields. An untouched prediction and an explicit user confirmation are distinct states; do not infer confirmation from a missing field. Export writes are atomic and failures must be surfaced rather than returning a stale file.

Episode identity is feed-scoped. Code importing older stores or exports must preserve the legacy GUID while deriving the scoped identity; migration behavior belongs in on-disk persistence tests before schema removal. Detection results bind the model/config/tokenizer/policy/build identity that produced them so later model installation cannot rewrite history.
