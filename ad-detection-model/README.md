# Fresh podcast corpus

This directory was reset on 2026-09-08. It contains **data acquisition only**:
no previous datasets, checkpoints, trainers, or evaluation results are reused.
The app's existing bundled model is unchanged. Historical plans elsewhere in the
repository describe the retired pipeline, not this collector.

## Run and resume

```sh
cd ad-detection-model
uv sync --locked
uv run --no-sync python -m unittest -v
uv run --no-sync python collect.py chart
uv run --no-sync python manage.py start --target 5000
uv run --no-sync python collect.py status
uv run --no-sync python collect.py audit
uv run --no-sync python manage.py stop
# Resume exactly the same queue, cached data, and cooldowns:
uv run --no-sync python manage.py start --target 5000
```

The detached worker survives the launching shell. It needs the Mac to remain on
and connected; it does not install a login service, prevent sleep, or restart after
a reboot. Run `manage.py start` after a reboot. A lock prevents concurrent workers.
Default run budget is seven days (`--run-hours 168`); it stops earlier at 5,000
accepted unique pairs, playlist exhaustion, or a stop request. A runtime error is
visible in `data/worker.log`; fix it and resume rather than repeatedly hammering
an endpoint. `collect.py run` runs in the foreground instead.

## Source and scheduling

- Source: <https://charts.youtube.com/podcasts/us>. Freeze the **first successful
  full 100-show snapshot**, its actual chart date, playlist IDs, ranks, channel
  details, and retrieval timestamp. Never silently substitute another chart or
  supplement with non-chart channels. Initial live snapshot: week ending
  **2026-08-30**, retrieved 2026-09-08.
- Enumerate playlist pages with yt-dlp, caching every successful page before
  advancing its SQLite cursor. Process all shows' first pages before deeper pages.
  Captions and enumeration interleave. Four of every five SponsorBlock attempts
  favor shows with higher observed usable-pair yield; every fifth explores the
  least-sampled available show. A soft penalty after accumulating pairs limits
  concentration in prolific shows. Caption downloads favor underrepresented shows.
  Productive playlists are refilled when fewer than 20 pending videos remain.
  50/show is a useful aspiration, not a quota.
  A playlist may have no qualifying episodes; do not invent coverage.
- Deduplicate video IDs across playlists; deduplicate accepted full normalized
  transcript hashes across videos. Preserve memberships in SQLite (a pair file's
  show list is a snapshot at acceptance). Near-duplicate campaigns are not yet
  detected; future splitting must group channels and similar sponsor scripts.
- Query SponsorBlock **before** listing or downloading captions. Cache absence,
  rejected annotations, and complete API responses. No media files are downloaded.
  Negative lookups stay frozen for this acquisition; a later refresh should be a
  deliberate new dataset snapshot, not silently changing this one.
- Target counts only accepted unique pairs. Report exhausted playlists, failures,
  pending work, per-show coverage, and quality reasons in `data/status.json`.
  There may not be 5,000 qualifying available pairs in these playlists.

## Quality policy (version 1)

Only `sponsor` / `skip` annotations with at least **one positive vote or a locked
segment** qualify; negative-vote annotations are excluded even if locked. Keep
votes, UUIDs, lock state, excluded segments, source URLs, and submission duration.
Self-promotion, intros, outros, and interaction reminders are not ad positives.
SponsorBlock's API returns its selected visible annotations, not a full voting
history or independently reviewed ground truth.

Prefer original manually authored English captions, otherwise original generated
English captions. Never machine-translate captions or shift annotations from an RSS
audio edition onto a YouTube transcript. Save raw caption cues and acquisition
metadata. Reject missing video duration, episodes under 10 minutes, invalid timing,
fewer than 50 cues, captions beginning after 90 seconds or ending before 90% of
duration, caption time coverage below 65%, or sponsor-region coverage below 70%.
Require each retained SponsorBlock annotation's recorded video duration to match
the playlist's video duration within two seconds; unknown duration is quarantined.
If one eligible annotation is stale/misaligned, quarantine the pair, not silently
discard that ad. Overlapping caption cues are retained, with union-based coverage.

These are conservative mechanical filters, **not proof of transcript accuracy,
precise ad boundaries, or complete annotation coverage**. Music, unusually sparse
speech, and edited videos may be rejected. Full captions are preserved so future
boundary work is possible. Unmarked content is always `unknown`, never negative.
Zero-vote segments may describe additional ads even in accepted pairs; those remain
in raw data and must not be used as negative training examples.

`--min-votes` can be increased for a separate quality tier. Changing it on an
existing acquisition is rejected: use a separate `--data` directory. Do not relax
quality just to reach the numerical target. An independent evaluation set and
show/campaign-aware splits still need to be designed before training.

## Rate limits and failures

Single worker; default minimum intervals: YouTube operations 20 seconds,
SponsorBlock requests two seconds, plus jitter. A caption operation can entail
several HTTP requests inside the transcript library. Both playlist and caption
operations share the same persistent YouTube circuit breaker.

HTTP 429/403 and YouTube request/IP blocks pause the whole service for at least an
hour, doubling toward a day on repeated blocks, honoring longer `Retry-After`
headers when exposed by the client. Other transient failures start at one minute.
Requests have timeouts. Real blocks double the interval; transient server/network
errors pause the service without permanently raising its interval. Every five
consecutive successes reduce the interval by 25%, down to the configured minimum.
Recovery never erases a scheduled cooldown. Cooldowns, success streaks, scheduling
counters, and per-item retries survive restarts;
another service may progress while one cools down. No proxies, account/cookie
rotation, paid APIs, or CAPTCHA bypass. Permanent missing-caption outcomes are
recorded rather than endlessly retried. Unexpected playlist failures remain queued.

Raise `--youtube-interval` / `--sponsorblock-interval` when restarting to slow down
further. Restarting cannot erase an existing cooldown. `data/events.jsonl` contains
operational events; `data/worker.log` also includes unexpected tracebacks.

The September 8 scheduler revision fixes starvation of productive shows by the
original lowest-accepted-count rule, and ratcheting slowdown after transient
failures. It preserves all existing pairs, checks, votes, and quality thresholds.
No additional sources, proxies, parallel request bursts, or relaxed annotations
are used to increase throughput. Measured post-change throughput is needed before
giving a revised ETA; the initial chart-discovery rate was not representative.

## Files and reproducibility

`data/` is gitignored and local only. Keep the whole directory together when moving
machines (stop the worker first): `state.sqlite` plus WAL files, chart snapshot,
playlist pages, raw SponsorBlock responses, raw captions, accepted `pairs/`, status,
and event log. JSON files are atomically replaced; DB state advances only after
their writes complete. A saved caption survives a crash before pair acceptance.
`collect.py audit` rechecks accepted pairs against cached source data offline.

Python packages are pinned by `uv.lock`. Use `--locked`; future source-site changes
may require a reviewed dependency update. No training, uploads, or app deployment
are part of acquisition.

Repository verification now runs these collector tests and the offline pair audit.
Legacy W7 tests depend on the deleted `admodel` package; `LexicalEvaluatorTests`
and `ReplayCorpusTests` depend on deleted V2–V4 manifests. Those historical checks
are explicitly excluded from CI rather than recreating retired datasets. Other
independent shell, replay, and matrix helper tests remain enabled.

## Attribution and rights

SponsorBlock annotations: <https://sponsor.ajay.app/>, API documentation at
<https://wiki.sponsor.ajay.app/w/API_Docs>. The database is licensed **CC BY-NC-SA
4.0** (see <https://github.com/ajayyy/SponsorBlock/wiki/Database-and-API-License>).
Keep source attribution; do not assume permission for commercial model training or
distribution. Resolve licensing before using a resulting model commercially.
YouTube transcripts remain subject to their owners' rights and applicable terms;
public availability does not grant redistribution rights. This tool makes no
license compatibility claim and does not publish the corpus.

Clients: <https://github.com/yt-dlp/yt-dlp> and
<https://github.com/jdepoix/youtube-transcript-api>.
