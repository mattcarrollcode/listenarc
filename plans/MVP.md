# MVP implementation plan

**Status:** Ready to build · **Created:** 2026-08-24 · Implements `PLAN.md`

**Goal: an iOS app good enough that you use it as your actual podcast app for a week.** Not a demo, not a tech showcase. If it's annoying to live in, it has failed, however well the ad detection works.

Everything here is scoped to that. Parity with Overcast is the eventual bar (`PLAN.md` R2); this is the subset that makes daily use possible, plus the ad-skipping that makes it worth switching to.

---

## 1. What we already have

The benchmark work isn't throwaway — three components are validated and port directly:

| Component | State | Measured |
|---|---|---|
| **Transcription** — `SpeechAnalyzer`/`SpeechTranscriber` | Working Swift, needs wrapping | 39.5× realtime sustained on iPhone 15 Pro Max; 91s per 60-min episode; 13 MB; no timestamp drift |
| **Ad detection** — lexical detector v2 | 303 lines of Python, **needs a Swift port** | 1.000 precision, 1.0000 content preservation, 0.9521 held-out ad removal, 31 ms/episode |
| **Chapters** — `SystemLanguageModel` | Working, needs a reduce pass | Grounded titles, no hallucinations, granularity too fine |

Only 2 of 99 chart shows publish chapter metadata, so generated chapters are the norm rather than a fallback.

---

## 2. Scope

### In

- Search and subscribe to podcasts
- Episode list per show; download and delete
- Playback: play/pause, scrub, ±15/30s, **variable speed**, sleep timer
- Lock screen, Control Centre, AirPods controls
- **Playlists** and a play queue
- **Automatic ad skipping**, with visible segments and undo
- On-device transcription and chapter generation
- Background downloads and background processing
- Settings: skip on/off, default and per-show speed, download and storage policy

### Out — deliberately, for now

CarPlay, Apple Watch, Siri and App Intents, widgets, cross-device sync, transcript search UI, the fingerprint cache, OPML import, statistics. All are real parity requirements; none is needed to evaluate whether this app is pleasant to use.

---

## 3. Technical decisions

**iOS 26+, SwiftUI, Swift 6 strict concurrency.** iOS 26 is required for `SpeechAnalyzer` anyway, so there's nothing to gain from supporting less.

**SwiftData for persistence.** Faster to build than GRDB, and iteration speed is the point of an MVP. The known cost: `PLAN.md` A4 calls for SQLite with FTS5 for transcript search, which SwiftData can't do well. **Migration trigger: when we build transcript search.** Until then this is the right trade, and it is recorded here so nobody rediscovers it as a surprise.

**AVPlayer, not AVAudioEngine.** Speed control, remote commands, and background audio all come free. Silence trimming and voice boost would want AVAudioEngine, and both are out of scope. Revisit at parity.

**Podcast Index for search**, iTunes Search as fallback. Free, no auth, cross-platform (`PLAN.md` D9).

**One Swift package, one app target.** No premature modularisation. Split when something needs to be shared, not before.

### Porting the lexical detector — the one risky task

`scripts/lexical_detector.py` is our detection quality. A Swift port that silently diverges would quietly destroy the precision we measured, and we would not notice from the UI.

**Required: a golden-file test.** Run the Python and Swift implementations over the same transcripts and assert byte-identical segment output, wired into CI. Port the regexes, the evidence scoring, and the constants (`LOOKAHEAD=16`, `MERGE_GAP=3`, `MIN_SEC=8.0`) literally — no cleanup, no idiomatic rewriting, no "improvements" during the port. Improve it afterwards, against the score harness.

`NSRegularExpression` and Swift's `Regex` differ from Python's `re` on named groups, verbose mode, and Unicode word boundaries. Expect to fight this; the golden test is what makes the fight visible.

---

## 4. Architecture

```
┌── UI (SwiftUI) ────────────────────────────────────────────┐
│  Library · Show · Episode · Player · Queue · Settings       │
└────────────────────────────┬───────────────────────────────┘
                             │  observes
┌────────────────────────────▼───────────────────────────────┐
│  AppModel — subscriptions, queue, playback state            │
└──┬──────────────┬──────────────┬───────────────┬───────────┘
   │              │              │               │
┌──▼────────┐ ┌───▼────────┐ ┌───▼───────────┐ ┌─▼──────────┐
│ FeedStore │ │ Downloader │ │  Pipeline     │ │  Player    │
│ RSS+search│ │ background │ │ transcribe →  │ │ AVPlayer + │
│           │ │ URLSession │ │ ads → chapters│ │ skip logic │
└───────────┘ └────────────┘ └───────────────┘ └────────────┘
                             │
                    ┌────────▼─────────┐
                    │ SwiftData store  │
                    └──────────────────┘
```

**Pipeline ordering matters** (`PLAN.md` D4): analysis starts while the download is still running, processes strictly front-to-back, and produces ad segments before chapters. Chapters never block playback.

### Model sketch

```swift
@Model final class Podcast {          // feedURL, title, author, artworkURL,
                                      // playbackRate?, autoDownload
@Model final class Episode {          // guid, title, pubDate, duration, enclosureURL
                                      // localPath?, playPosition, isPlayed
                                      // processingState, transcriptPath?
@Model final class AdSegment {        // start, end, confidence, evidence,
                                      // userOverride: .none/.notAnAd/.isAnAd
@Model final class Chapter {          // start, title
@Model final class Playlist {         // name, ordered episodes, rules?
```

`AdSegment.evidence` carries the matched phrases straight from the detector. Surfacing *why* something was skipped is what makes the feature debuggable by us and trustworthy for you.

---

## 5. Milestones

Each is independently runnable. Ship to the device at every step.

### M0 · Plumbing (~2 days)
Xcode project, SwiftData schema, hardcoded feed URL, RSS parse into the store, list episodes, stream one with AVPlayer. **Done when:** audio comes out of the phone.

### M1 · A real podcast app (~1 week)
Podcast Index search and subscribe. Show and episode browsing with artwork. Background downloads with progress and cancel. Full player: scrub, ±15/30s, speed (0.8–3.0×), sleep timer, lock screen and AirPods via `MPRemoteCommandCenter` and `MPNowPlayingInfoCenter`. Resume position per episode. Storage management.
**Done when:** you can subscribe to five shows and listen for a day without wanting the old app back.

### M2 · Ad skipping (~1 week)
Wrap `SpeechAnalyzer` as a service. **Port the lexical detector, with the golden test.** Concurrent download-and-transcribe, front-to-back, resumable. Playback skips segments; the scrubber marks them; a *skipped 62s · undo* toast appears; the head-start gate shows *checking for ads…* on unprocessed episodes. Processing state visible in the UI.
**Done when:** you play a fresh episode and don't hear the pre-roll.

### M3 · Living in it (~1 week)
Playlists and queue with drag-to-reorder. Per-show speed. Chapter generation with a reduce pass and ad exclusion; chapter list with tap-to-seek. The two correction gestures, applied locally. Settings. Empty states, errors, offline behaviour.
**Done when:** you've used it for a week and the complaints are about features, not bugs.

### M4 · Iterate
Driven by what M3 turns up.

---

## 6. Risks

| Risk | Why it bites | Mitigation |
|---|---|---|
| **Port divergence** | Silently loses the precision we measured; invisible in the UI | Golden-file test, literal port, CI |
| **Background processing** | `BGProcessingTask` is restrictive; this is where on-device-ML apps quietly die | Process in foreground during playback too; checkpoint everything; never depend on background completion |
| **Memory kills** | Background tasks exceeding the ceiling get jetsammed | Benchmark showed 13 MB, so there's headroom — but measure on device, don't assume |
| **Head-start feels broken** | Users abandon a spinner | ~3s for two minutes of audio at measured speed. Show progress, allow play-anyway |
| **Feed parsing** | Real RSS is malformed in endless ways | Never crash on a bad feed; log and skip. AntennaPod's issue tracker is the reference |
| **SwiftData migration** | Deferred cost, not avoided | Trigger recorded in §3 |
| **Detection on unseen shows** | v2's vocabulary was iterated on four transcripts | Held-out numbers are good but the sample is small; your real subscriptions are the next test set — log misses |

---

## 7. What "usable" means

Concretely, so we can tell whether M3 is done:

- Cold launch to audio in **under 3 seconds**
- Playback never stutters when the pipeline is running
- A skip is **inaudible as a glitch** — no clipped words, no jarring cut
- No lost play positions, ever
- Every long operation is cancellable and shows progress
- The app never blocks on the network to play something already downloaded
- Nothing crashes on a malformed feed

**And the one that matters most: it must never skip real content.** Perfect precision is what we measured and what we shipped the design around. If you hear a sentence disappear, that's a P0 — treat it as more urgent than any missed ad.

---

## 8. Open questions

1. **Auto-skip by default, or confirm-first?** Leaning auto-skip with undo — measured precision makes this defensible — but you'll know within a day of real use. (`PLAN.md` §8.5)
2. **Chapters in the MVP, or M4?** They work already and only need a reduce pass, but they're not why you'd switch apps. Suggest M3, cut without regret if M2 runs long.
3. **Processing policy** — every downloaded episode, or only queued ones? Every episode is simpler and the measured cost is low, but it burns battery on things you never play. Start with queued-only plus a "process all" toggle.
4. **Where do misses get logged** so your real listening becomes the next evaluation corpus? Even a local JSON we pull off the device would work, and it's the cheapest path to a bigger test set.
