# Backlog

Open feature requests and bugs, triaged from the original
[feedback list](archive/FEEDBACK.md) on September 26, 2026. Remove an item when
it ships.

## Features

- **Playback sound options**: a Playback section in Settings (with playback
  speed) and two toggles: remove silences between words (default off) and voice
  enhancement / remastering (default on).
- **Send a whole show to Apple Watch automatically**: a per-show option to send
  every episode, in addition to the existing per-episode send. The Watch receives
  the exact prepared audio from the phone rather than downloading it itself, so
  skips match the transcript (see `app/ListenArc/Sources/WatchSync.swift`); the
  feedback's "download over Wi-Fi on the Watch" request was resolved that way.
- **Structure model: ads end 0.06 s early** (after 1.0). Nearly every
  predicted ad ends at its last word's end instead of the next word's start,
  so no ad break counts as complete on human32 (0% against the 7% gate; see
  the [first-run report](../ad-model/2026-12-06-structure-model-first-run.md#ads-on-human32)).
  Choose the end rule on the calibration role, freeze a new candidate and
  grade it once; its grade is benchmark-exposed.
- **Structure model in int8** (after 1.0). About 270 MB instead of 540 MB
  for both functions. On one held-out 4K window int8 kept 98.9% of type
  decisions (FP16 99.8%) and ran 30% slower on the GPU, about the same on the
  CPU. Compare decoded ads and chapters with FP16 on the parity episodes,
  measure `decode_title`, then grade it once on human32 as a new candidate.

## Done since the feedback list

- UI overhaul matching the website mock (brand, dark blue with orange accents).
- Apple Watch app with offline playback and state sync.
- Transcription beyond the concurrency limit is queued and shown as "Queued".
- The transcript opens at the current playback position.
- Chapters appear as an index at the top of "Transcript & chapters".
- A fully prepared episode showing only "Downloaded" on its detail page: the
  page was rewritten (October 1) and now derives its title from readiness
  ("Ready · downloaded"); there is no download-only label left. Reopen if a
  beta tester sees it.
