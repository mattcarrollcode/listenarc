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
