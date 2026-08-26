# V3 corpus boundary

`admodel.v3_corpus` is the network/data boundary for the V3 YouTube corpus.
It only requests yt-dlp metadata/caption URLs and SponsorBlock JSON; it never
requests a media format and never downloads audio or video.

The candidate list is `data/manifests/v3-candidates.yaml`.  Every enabled row
must include a diagnosis.  `Waveform` is rejected before any network request,
and every other candidate is checked against all v2 dev/test show names and
labelled sponsor reads.  A name or read collision with a frozen test show is
fatal; dev collisions are retained in the report for review.

Raw response bodies live under `data/raw/v3/<kind>`.  The first response uses
`<youtube_id>.json`; `--force` appends a `refresh-<sha256>` response.  Existing
bytes are never replaced, and the active response is pinned by its SHA-256 in
the preflight/accepted manifests.

The command stages are:

```text
discover -> fetch -> preflight -> build -> freeze -> validate/report
```

`fetch` may require `yt-dlp` in the environment.  All transformation helpers
and the integration path are covered by the offline `test_v3_corpus.py` suite.
The default accepted floor is 100 videos; use `--min-accepted 0` only for a
fixture or diagnostic run, never as a release decision.
