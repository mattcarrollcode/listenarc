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

## Later

- A "Prepare Up Next" App Intent for a Shortcuts automation (for example, when
  connected to power).
- A continued-processing task (with its Live Activity) for explicit Prepare
  now / Add to Up Next, if the invisible windows above prove insufficient.
