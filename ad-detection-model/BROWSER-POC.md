# Browser transcript proof of concept

Test video: https://www.youtube.com/watch?v=cUxgalB3rkk

Result: successful extraction from the signed-in Chrome session's rendered
YouTube transcript panel, without copying cookies or credentials. This video was
selected from the collector's SponsorBlock-qualified pending transcript queue.

The browser automation's built-in `exportYouTubeTranscript` returned
`No transcript is available for this YouTube video`, including after opening
the page's transcript panel. The actual YouTube panel nevertheless loaded text.
Expanding the description, scrolling to the visible **Show transcript** button,
and reading its rendered `transcript-segment-view-model` elements recovered 235
segments, beginning at 0:00 and ending with a segment starting at 26:27, for a
video whose cached duration is 26:32.

Local artifact: `data/browser-poc/cUxgalB3rkk.json` (gitignored). It contains only
transcript text, displayed timestamps, video ID, and extraction provenance.
No cookies, authentication headers, or unrelated browser data were exported.

## Limits

- This is a DOM extraction PoC, **not** a captured network response. The available
  browser interface provides read-only rendered-page extraction, not a general
  network-response listener.
- The displayed timestamps are whole-second starts. Precise fractional starts,
  cue durations, and original caption-track metadata have not been recovered.
  Do not invent end times or claim existing coverage checks passed.
- The sample remains outside accepted `pairs/`; the queue and collector were not
  modified. No claim that Python access or the IP block has recovered.
- One successful browser sample does not establish throughput, reliability, or
  scalability to 5,000 episodes. The failed export helper also must not be used
  to conclude captions are absent.

Next step: test a small diverse batch with the same browser UI path, preserve
available language/provenance, and resolve timing fidelity before integrating a
browser fallback into corpus acceptance. Do not launch bulk browser collection
based solely on this one sample.
