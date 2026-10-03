# Background preparation: use the runtime iOS already gives

Status: implemented September 27, 2026, except item 4 (needs the phone's
background history). The "ads as the transcript grows" part of item 1 is
not built: the playing episode is prepared in one pass, which finishes within
a few minutes of playback starting.

Problem: an episode you start preparing and then pocket often makes no
progress. Outside the foreground the app runs only in short windows, and
transcription and chapters are not allowed to start in most of them (see
[docs/app.md](../../app.md#background-preparation)). This plan adds runtime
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

## 2. Play from the download as it arrives

With dynamic ad insertion, a stream and a separate download can carry
different ads at different times, and the app correctly refuses analysis of a
different asset. So an undownloaded episode plays from its own download while
that download is still arriving, like a buffering stream, instead of from a
separate stream. Playback starts after the first seconds of data, and what you
hear is exactly the file that gets transcribed and analysed.

- Serve the partly downloaded file to the player (for example through
  `AVAssetResourceLoaderDelegate`), waiting for bytes past what has arrived.
- Seeking beyond the downloaded range must fetch that range or wait.
- Decide the fallback when the download fails (stream without ad skipping).

## 3. Start work in every short window

Transcription, detection and chapters all checkpoint, so starting them in a
short window banks progress instead of wasting it; an interrupted chapter call
loses only that chunk.

- **Leaving grace (~30 s):** admit transcription and chapters, not only
  download and ads. At ~40x that is ~20 minutes of audio per app switch.
- **Background app refresh (~30 s, a few times a day):** admit transcription,
  ads and chapters, not only downloads.
- In both, priority is transcription, then ads, then chapters, and a chapter
  chunk starts only with ~10–15 s left. A background rate limit pauses
  chapters rather than failing them.
- **Download-delivery wakeups:** start the first transcription chunk after
  attaching the file.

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
3. **Fewer topics per chunk.** Ask for at most two instead of six. Output
   length drives latency, and six per ~3-minute chunk over-splits (the
   benchmark saw a chapter every 1.7 minutes). A ~6,000-character chunk is
   ~6–7 minutes of speech, about one chapter at the target below.
4. **Less overlap, prewarmed session.** Replay ~600 characters of the previous
   chunk instead of 1,200, and prewarm the model before the first chunk.
5. **Size chunks by real tokens.** Fill each prompt to ~2,800 tokens using the
   model's token count instead of a conservative character budget: ~7–8 calls
   per hour instead of ~11, still leaving room for a two-topic answer.
6. **Merge short transcript lines.** Each line carries an `L123:` prefix and ASR
   lines are often short phrases; merge them into ~15–30 s lines. Chapter
   starts become ~15 s coarser, which is fine for chapters.
7. **Trim fixed prompt overhead.** Instructions plus schema cost ~270 tokens per
   call; shorten the field descriptions and cap titles at ~6 words.
8. **One call for short episodes.** An episode under ~12 minutes fits one
   chunk: one call for at most two topics, or none.

**Target: 8–12 chapters per hour.** After generation, a local pass (no model
call) trims to at most 12 per hour by merging the shortest sections into their
neighbours; it never splits to reach 8. Today the reducer only de-duplicates
starts within 45 s.

Estimated effect for a 60-minute episode, from the archived measurements (not
yet measured): ~19 calls at ~5.7 s (~110 s on a Mac) → ~7–8 calls at ~4 s
(~30 s). Measure in the simulator (Foundation Models runs there) for seconds
per episode, chapters per hour and title quality before changing defaults.
