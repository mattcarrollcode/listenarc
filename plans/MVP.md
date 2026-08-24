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
- **Ad annotation and correction** — mark missed ads, remove false ones, adjust boundaries
- **Annotation export** from Settings, so real listening becomes training data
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
                                      // source: .detector/.user
                                      // userOverride: .none/.notAnAd/.adjusted
@Model final class Annotation {       // episode, start, end, type, category,
                                      // source: .quickMark/.transcriptSelection,
                                      // needsReview, createdAt, detectorVersion
@Model final class PassiveSignal {    // episode, kind, at, createdAt
@Model final class Chapter {          // start, title
@Model final class Playlist {         // name, ordered episodes, rules?
```

**Keep `AdSegment` and `Annotation` separate.** The detector's output is regenerated whenever the parser version changes; the user's annotations must survive that untouched, because they're ground truth and the detector isn't. Storing a correction as a mutation of a prediction would lose the label the next time we reprocess.

`AdSegment.evidence` carries the matched phrases straight from the detector. Surfacing *why* something was skipped is what makes the feature debuggable by us and trustworthy for you.

---

## 5. Annotation and export

This is the data flywheel. The detector's remaining 4.8% recall gap lives in ads that don't announce themselves, and the only way to find those at scale is real listening on real subscriptions. Every correction is a labelled example.

### The design decision that makes this work: annotate on the transcript, not the timeline

Dragging time handles on a phone is fiddly and imprecise, and it produces annotations at a granularity the parser can't use. But we already have a timestamped transcript, and **the parser operates on transcript segments** — so let the user select *transcript lines*.

Tapping the first and last line of an ad is fast, accurate, and lands the annotation exactly on the boundary the parser reasons about. A dragged timestamp of `142.7s` has to be mapped back onto a segment anyway; a selected line already is one. Time handles stay available as a fallback for episodes without a transcript yet.

### Three annotation actions

| Action | When | Interaction |
|---|---|---|
| **Mark as ad** | Detector missed it (false negative) | Select transcript lines → *Mark as ad* |
| **Not an ad** | Detector was wrong (false positive) | *Undo* on the skip toast, or *Not an ad* on the segment |
| **Adjust** | Right ad, wrong edges | Drag the selection to extend or shorten |

Deleting an annotation restores the detector's original prediction, so a mis-tap is never destructive.

### Two capture modes, because listening and editing are different situations

**In the moment** — while playing, often in a pocket or a car. Two controls only: *that was an ad* and *that wasn't an ad*. The first drops a marker at the playhead and flags it **needs review**; it does not attempt precise boundaries, because the user isn't looking at the screen. Available on the lock screen.

**Sitting down** — the episode's annotation view, with the transcript, detector predictions inline, and each prediction's matched evidence phrases shown. Rough markers from listening appear here for refinement. Seeing *why* the detector fired is what makes disagreeing with it possible.

### Passive signals

Two behaviours are free labels, captured locally and included in the export, clearly marked as weak:

- **Scrubbing back right after a skip** — the skip was probably wrong.
- **Manually skipping forward through a span we didn't flag** — probably a missed ad.

Both are noisy and neither ever triggers a skip on its own. They're hypotheses for us to review, not decisions. Disclosed in Settings, with an off switch.

### Export

**Settings → Export annotation data**, producing a JSONL file via the share sheet.

**Export at episode granularity, not annotation granularity.** A file of only corrections tells us what we got wrong and nothing about what we got right, which makes it a bug list rather than an evaluation set. So exporting an annotated episode includes *every* detector prediction for it, annotated or not — true positives, false positives, misses, and untouched correct spans together. That is what lets us measure whether a parser change actually improved things instead of just moving errors around.

```jsonl
{"schema":1,"episode":{"show":"…","feedURL":"…","guid":"…","title":"…",
   "duration":4974.9,"format_hint":"conversational"},
 "detector":{"version":"lexical-v2","app":"0.3.1"},
 "predictions":[{"start":42.1,"end":118.4,"evidence":["this message comes from",
   "dot com slash"],"user":"confirmed"}],
 "annotations":[{"start":2210.0,"end":2287.5,"type":"missed_ad",
   "source":"transcript_selection","category":"host_read","confidence":"certain"}],
 "passive":[{"kind":"scrub_back_after_skip","at":118.4}],
 "transcript":[{"start":41.0,"end":44.2,"text":"…"}]}
```

**The transcript excerpts are the essential part.** Timestamps alone cannot improve a *lexical* parser — we need the words that should have matched. Export windows of transcript around each prediction and annotation (at least the parser's own context: `LOOKAHEAD=16` segments and a 60s evidence radius), not the whole episode.

### Privacy

This is the first thing in the app that sends data anywhere, so it has to be handled carefully or it undermines the core promise.

- **User-initiated only.** No automatic upload, no background sync, no telemetry. The app has no network destination of ours.
- **Show what's in it.** A preview before sharing — episode count, annotation count, and the fact that transcript excerpts are included.
- **Per-episode opt-out**, and a way to clear all annotation data.
- The promise in `PLAN.md` R6 is that nothing leaves the device *on its own*. A file the user deliberately exports and hands over is not a violation, but the distinction only holds if the app never blurs it.

---

## 6. Milestones

Each is independently runnable. Ship to the device at every step.

### M0 · Plumbing (~2 days)
Xcode project, SwiftData schema, hardcoded feed URL, RSS parse into the store, list episodes, stream one with AVPlayer. **Done when:** audio comes out of the phone.

### M1 · A real podcast app (~1 week)
Podcast Index search and subscribe. Show and episode browsing with artwork. Background downloads with progress and cancel. Full player: scrub, ±15/30s, speed (0.8–3.0×), sleep timer, lock screen and AirPods via `MPRemoteCommandCenter` and `MPNowPlayingInfoCenter`. Resume position per episode. Storage management.
**Done when:** you can subscribe to five shows and listen for a day without wanting the old app back.

### M2 · Ad skipping (~1 week)
Wrap `SpeechAnalyzer` as a service. **Port the lexical detector, with the golden test.** Concurrent download-and-transcribe, front-to-back, resumable. Playback skips segments; the scrubber marks them; a *skipped 62s · undo* toast appears; the head-start gate shows *checking for ads…* on unprocessed episodes. Processing state visible in the UI.
**Done when:** you play a fresh episode and don't hear the pre-roll.

### M3 · Living in it (~1.5 weeks)
Playlists and queue with drag-to-reorder. Per-show speed. Chapter generation with a reduce pass and ad exclusion; chapter list with tap-to-seek. **Annotation and export (§5)**: in-the-moment gestures, the transcript-selection annotation view, passive signals, JSONL export. Settings. Empty states, errors, offline behaviour.
**Done when:** you've used it for a week, the complaints are about features rather than bugs, and you can hand over an export.

### M4 · Iterate
Driven by what M3 turns up.

---

## 7. Risks

| Risk | Why it bites | Mitigation |
|---|---|---|
| **Port divergence** | Silently loses the precision we measured; invisible in the UI | Golden-file test, literal port, CI |
| **Background processing** | `BGProcessingTask` is restrictive; this is where on-device-ML apps quietly die | Process in foreground during playback too; checkpoint everything; never depend on background completion |
| **Memory kills** | Background tasks exceeding the ceiling get jetsammed | Benchmark showed 13 MB, so there's headroom — but measure on device, don't assume |
| **Head-start feels broken** | Users abandon a spinner | ~3s for two minutes of audio at measured speed. Show progress, allow play-anyway |
| **Feed parsing** | Real RSS is malformed in endless ways | Never crash on a bad feed; log and skip. AntennaPod's issue tracker is the reference |
| **SwiftData migration** | Deferred cost, not avoided | Trigger recorded in §3 |
| **Annotation feels like homework** | If correcting is tedious nobody does it, and the flywheel never spins | Two taps in the moment; refinement strictly optional; never prompt or nag |
| **Export leaks more than expected** | It contains transcript excerpts of copyrighted audio | User-initiated only, preview before sharing, export windows rather than whole transcripts |
| **Detection on unseen shows** | v2's vocabulary was iterated on four transcripts | Held-out numbers are good but the sample is small; your real subscriptions are the next test set — log misses |

---

## 8. What "usable" means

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

## 9. Open questions

1. **Auto-skip by default, or confirm-first?** Leaning auto-skip with undo — measured precision makes this defensible — but you'll know within a day of real use. (`PLAN.md` §8.5)
2. **Chapters in the MVP, or M4?** They work already and only need a reduce pass, but they're not why you'd switch apps. Suggest M3, cut without regret if M2 runs long.
3. **Processing policy** — every downloaded episode, or only queued ones? Every episode is simpler and the measured cost is low, but it burns battery on things you never play. Start with queued-only plus a "process all" toggle.
4. ~~Where do misses get logged?~~ **Answered — §5.** Real listening becomes the corpus.
5. **Should annotation ask for a category** (host-read / programmatic / promo / self-promo)? It's valuable for a future model and useless to the lexical parser, and every extra tap costs completion rate. Suggest: optional, never blocking, defaulted from the detector's own guess.
6. **How much transcript context to export?** At minimum the parser's own window (16 segments, 60s evidence radius). More context is more useful to a future encoder model and a larger privacy surface. Suggest starting at ±60s and revisiting once we see real exports.
