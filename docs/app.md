# How the app works

Behavior reference for ListenArc on iPhone and Apple Watch. For building and
testing, see [testing.md](testing.md); for the visual system, see
[design-system.md](design-system.md).

## Browsing and preparation

There is one screen, Home (`HomeView`): the pinned playlist's first few episodes, the playlists, and the followed shows. Everything else — a playlist, a show, an episode, search, settings, Now Playing — opens as a sheet over it and is dismissed by pulling down.

An episode has one screen (`EpisodeScreen`) with one layout: the header, Play, Queue and Playlist, then readiness, chapters, transcript, Apple Watch and show notes. While it is the episode loaded in the player, the player takes the action row's place: where it is playing from, the timeline with its ads, and speed, back 15, play/pause, forward 30 and sleep in one row; AirPlay sits in the toolbar, and Queue and Playlist move into ⋯. The readiness card shows its steps when tapped. The episode's ⋯ menu has "Don't skip ads for this episode" (`Episode.skipsAds`), separate from the show's switch in its settings; ads are skipped only where Settings, the show and the episode all allow it, and the setting travels with backup and sync. Play adds the player in place; nothing else on the page moves. Now Playing is this screen for the playing episode.

While something is loaded, the mini player sits at the bottom of Home, of every sheet and of every screen pushed inside one, except a screen showing the playing episode. Tapping it opens Now Playing over whatever is showing: Root and every sheet each present their own (`openNowPlaying` in `Views/Sheets.swift`), since a sheet cannot be presented from a level that is already presenting one.

- **Playlists** (`Playlists.swift`): the Queue is built by hand (episodes with `addedToQueueAt`, reordered by dragging); every other playlist is built by rules (shows, played state, age, length, downloaded, priority shows, order) and evaluated when shown. All Episodes is the built-in rules playlist (every unplayed episode of the last 30 days, newest first). Playlists and the pin are preferences in `PlaylistStore` and travel with backup and sync.
- **Pinning:** one playlist at a time sits at the top of Home with Play and as many of its first episodes as fit (2–4). Pinning another replaces it.
- **Playback continues through the list it started from** (`PlaybackSource`): the Queue live, a rules playlist in the order it had when playback started, never wrapping to the top. An episode played on its own (from a show page or search) stops when it ends. A finished episode sitting at its end is never restarted by a play from headphones, the lock screen or CarPlay; playback moves on instead.
- **Preparing ahead:** each rules playlist can prepare its first N episodes (All Episodes: 3), alongside the Queue.

Search opens from Home: your shows and episodes by title, or new shows from the directory. Open a directory result to browse its episodes without following. Only followed shows appear in playlists or receive automatic feed refreshes. Following a browsed show later preserves its queued episodes and their prepared artifacts.

Preparation has four visible stages: Download, Transcribe, Ads, and Chapters. Chapter progress and retry controls live inside the same preparation card, and the queue, player, widgets, and Watch transfer eligibility use the fourth stage. If Apple Intelligence is unavailable, that stage says "Unavailable" rather than preventing listening indefinitely.

## Background preparation

ListenArc prepares only what was asked for: the episode playing, **Prepare now**, the queue when **Automatically prepare queued episodes** is on (including episodes a show's **Add new episodes to queue** puts there), and a show's **Prepare latest episodes**. `PreparationScheduler` orders that work in those tiers and starts, in each window, what the window admits. Every stage saves progress as it goes, so short windows start work too:

- **Foreground and processing tasks** (`BGProcessingTask`s; one requires power, one does not, and **Only run background processing while charging** withdraws the second): everything.
- **The ~30 seconds after leaving the app, and background app refresh (~30 s):** download, transcription, ads and chapters. A chapter chunk starts only with at least 12 seconds left, and a background rate limit pauses chapters rather than failing them.
- **Download deliveries:** attach the file, start the next download, and begin transcribing.
- **While playing in the background** (**Prepare while playing**, on by default): the playing episode first, then Up Next in order.

Nothing shows system UI — there are no continued-processing tasks or notifications — so an episode left mid-way finishes in these windows or at the next open. Settings → Advanced → Background history shows the last 20 background windows, and Advanced shows how much was ready at the last open. Design and device acceptance: [plans/archive/SILENT-BACKGROUND-PREPARATION.md](plans/archive/SILENT-BACKGROUND-PREPARATION.md) and [plans/archive/BACKGROUND-PREPARATION-NEXT.md](plans/archive/BACKGROUND-PREPARATION-NEXT.md); the overnight-charging check is in the [launch plan](plans/APP-STORE-LAUNCH.md#4-testing).

## Playing an episode that is not downloaded

It plays from its own download while that download arrives (`ProgressiveDownload.swift`): playback starts after the first seconds of data, the player shows the download's progress, and the finished file becomes the episode's download. With dynamic ad insertion a separate stream could carry different ads, so this is what lets the episode's transcript, ads and chapters apply to what is heard. If the download fails, playback continues from the stream without ad skipping. An episode whose background download is already in flight streams as before.

## Ad detection

Detection runs on the stored transcript. The bundled timed ModernBERT model
(`app/ListenArc/Resources/AdModel/ModernBERT`, Git LFS) produces dense word
scores that a semi-Markov decoder turns into ad intervals. The engine in
`AdDetectionCore` then fuses them with the lexical rules under
`engine-policy.json`. If the model is missing, invalid or fails, the lexical
detector still produces a result. Two rules then clean up the final blocks
(`AdBlockCleanup`): ads less than 10 s apart become one ad, gap included, and
an ad shorter than 10 s is dropped unless it is within the first or last two
minutes. Each show has a **Skip ads** switch in its settings; with it off, the
show's ads are still found and marked but never skipped, on iPhone or Watch.

- **Install:** the app installs the bundled release into `Documents/models` and
  validates it against `manifest.json`. An installed release from a retired
  format is moved aside, not deleted. Activation and rollback keep the last
  working release.
- **Builds:** the model runs in every build, including the App Store. It meets
  the release gates in the [training spec](ad-model/training-spec.md), which
  were set just below its human32 grade.
- **Compute:** the model is FP16. The compiled model is cached in Caches,
  keyed by model hash and OS build. The foreground uses the GPU (loaded per
  episode, then released). The background uses the Neural Engine once its
  one-time Neural Engine compile, started after a foreground run, has
  succeeded on this device; until then it uses the CPU.
- **Rescans:** a rescan keeps chapters that are current for the same transcript.
- Training and grading live in [ad-detection-model/](../ad-detection-model/README.md).

## Chapters

Chapters come from three sources, in precedence order: the publisher's feed (`podcast:chapters` JSON or Podlove Simple Chapters), chapters muxed into the downloaded audio, and on-device Foundation Models generation from the transcript. `ChapterWorker` runs all of it: one episode at a time, checkpointed after every chunk, in the order `PreparationScheduler` gives it, and in every window except download deliveries (in the short ones a chunk starts only with at least 12 seconds left). Generation asks for structured topics first; a chunk the guardrails refuse gets one plain-text retry under permissive guardrails, accepted only if it names a few separated topic starts, and otherwise just that chunk is skipped. The model reads the transcript without skipped ads, with short lines merged into 15–30 s lines, in chunks sized by its own token count (about 2,800 tokens), and reports at most two new topics per chunk; a local pass keeps at most 12 chapters per hour. Bump `ChapterService.generatorVersion` when generation changes enough that existing generated chapters should be replaced.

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

The watch app (`app/Watch`) plays episodes offline and skips their ads by the same rule as the iPhone, `PlaybackSkipPolicy` in `app/Shared/SkipPolicy.swift`. The iPhone sends the exact file it prepared, with its ads, chapters, and position as the transfer's metadata (`WatchEpisode` in `app/Shared/WatchTransfer.swift`). The watch never downloads its own copy: with dynamic ad insertion, another download of the same episode can carry different ads at different times.

- **Getting episodes there:** Open **Up Next → Apple Watch** and explicitly select episodes. A Watch copy is a subset of Up Next; queueing an episode alone does not send it. Preparation finishes download, transcription, ads, and chapters (or records why chapters are unavailable) before transfer. Removing an episode from Up Next cancels its transfer and removes its Watch copy. "On Apple Watch" means the Watch has reported the saved file, not just that the phone finished sending it. Copies selected in earlier versions remain available while queued.
- **Back to the iPhone:** the watch reports its position on pause or seek and every 15 seconds during playback, and reports finished episodes. An episode playing on the iPhone at the time keeps the iPhone's position. Ad corrections made on the iPhone reach the watch copy at the next sync.
- **On the watch:** a scrollable list of downloaded episode cards opens a full-screen, nonscrolling player with offline artwork, a scrolling title, time remaining, and 15-second back / 30-second forward controls. The top-right library button reopens the current or last episode without resuming paused audio. The player's ⋯ sheet has AirPlay and quarter-step playback speed (0.5–3×), with no Playing Next row. The crown controls system volume; its indicator briefly appears beside the cover. Ad skipping and Undo remain active. Artwork is attached to new audio transfers and backfilled separately for older downloads.
- **Audio output:** the AirPlay row opens an in-app output sheet, never a second system player. Connecting requests the public watchOS audio-session route prompt without starting playback. Apple does not expose its always-presentable Podcasts route picker to third-party Watch apps; switching an existing output uses **side button → Control Center → AirPlay**.
- **Code:** `WatchSync` on the iPhone; `WatchSession`, `WatchLibrary`, and `WatchPlayer` on the watch. Diagnostic events are `watch.*`.

Installing a development build on a Watch is covered in [testing.md](testing.md#apple-watch-development-builds).

## Diagnostic logging

Diagnostic logging is available in Settings beside Developer, **off by default**. Enable it to reproduce a problem, then explicitly export and choose Save/Share. Captures stay local and are never uploaded automatically. See [diagnostics.md](diagnostics.md) for privacy, annotation content, and the offline reader.

## Schema and export compatibility

Annotation exports retain the existing episode/prediction/annotation/transcript fields and add versioned run provenance. Consumers must tolerate additive fields. An untouched prediction and an explicit user confirmation are distinct states; do not infer confirmation from a missing field. Export writes are atomic and failures must be surfaced rather than returning a stale file.

Episode identity is feed-scoped. Code importing older stores or exports must preserve the legacy GUID while deriving the scoped identity; migration behavior belongs in on-disk persistence tests before schema removal. Detection results bind the model/config/tokenizer/policy/build identity that produced them so later model installation cannot rewrite history.
