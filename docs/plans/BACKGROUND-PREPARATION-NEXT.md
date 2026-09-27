# Background preparation: use the runtime iOS already gives

Status: active, September 26, 2026. Not started.

Problem: an episode you start preparing and then pocket often makes no
progress. Outside the foreground the app runs only in short windows, and
transcription and chapters are not allowed to start in most of them (see
[docs/app.md](../app.md#background-preparation)). This plan adds runtime
without a Live Activity: no continued-processing task, no notification.

## 1. Prepare while playing, on by default

Background audio playback keeps the app running. Use it.

- Turn the "Prepare while playing" experiment on by default.
- Prepare the **playing episode first** (today the playback window admits
  only the next queued episode, so the playing one never progresses in the
  background), then the next Up Next episodes in order.
- Detect ads as the transcript grows: transcription runs ~40x realtime, so ads
  ahead of the playhead are found before playback reaches them. Pre-roll ads in
  the first minute or two will often be missed on an unprepared episode.
- Keep the per-window CPU recording (`BackgroundWindowMeter`) and watch energy
  and thermal state on device.

## 2. Download before playing

With dynamic ad insertion, a stream and a separate download can carry
different ads at different times, and the app correctly refuses analysis of a
different asset. So an undownloaded episode downloads first and plays the
local file.

- Show download progress in the player while it fetches.
- Decide the fallback when the download is slow or fails (offer to stream,
  without ad skipping).

## 3. Start work in every short window

Transcription and detection both checkpoint, so starting them in a short
window banks progress instead of wasting it.

- **Leaving grace (~30 s):** admit transcription, not only download and ads.
  At ~40x that is ~20 minutes of audio per app switch.
- **Background app refresh (~30 s, a few times a day):** admit transcription
  and ads, not only downloads.
- **Download-delivery wakeups:** start the first transcription chunk after
  attaching the file.
- Chapters (Foundation Models calls) stay out of the short windows.

## 4. Check overnight charging on the phone

Processing tasks while charging are the main background path, but the last
capture analyzed (September 5, before later fixes) showed 15 requests accepted
and none launched. Before changing anything there:

- Read Settings → Developer → background history (and a diagnostic export)
  after a night on the charger.
- If processing tasks still never launch, investigate the request policy
  (`BackgroundWork.submitProcessingRequests`), network requirements, and
  whether iOS is deprioritizing the app.

## 5. Faster chapters

Chapter generation is the slowest stage: ~19 Foundation Models calls for a
60-minute episode at ~5.7 s each on a Mac (archived benchmark, tag
`archive/benchmarks`, ASSESSMENT.md §4–§8), each a fresh session reading
~1,600 tokens and writing up to six topics.

1. **Bigger chunks.** Raise the body budget from 3,500 to ~6,000 characters.
   3,500 was sized for the retired combined ads+chapters prompt; the
   chapters-only prompt still fits the 4,096-token window at ~6,000 with
   ~1,500 tokens left for output (measured worst case 3.12 characters per
   token). ~19 calls become ~11, and each chunk sees more of the episode.
2. **Leave ad lines out of the chapter input.** Ads are detected first; drop
   their lines from what the model reads instead of filtering ad chapters
   afterwards. Chapter boundaries do not need to line up with ad boundaries.
3. **Fewer topics per chunk.** Ask for up to three instead of six. Output
   length drives latency, and six per ~3-minute chunk over-splits (the
   benchmark saw a chapter every 1.7 minutes); the reducer merges the rest.
4. **Less overlap, prewarmed session.** Replay ~600 characters of the previous
   chunk instead of 1,200, and prewarm the model before the first chunk.

Measure each change in the simulator (Foundation Models runs there) for
seconds per episode, chapter count and title quality before changing defaults.

## Later

- A "Prepare Up Next" App Intent for a Shortcuts automation (for example, when
  connected to power).
- A continued-processing task (with its Live Activity) for explicit Prepare
  now / Add to Up Next, if the invisible windows above prove insufficient.
