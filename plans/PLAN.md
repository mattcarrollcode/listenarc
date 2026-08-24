# Dop — a podcast app that skips ads

**Status:** Living plan · **Updated:** 2026-08-24 · **Owner:** @mattcarrollcode

This document explains what we're building, why, and what we've decided so far. Read it top to bottom — it's written to be understood in order, not sampled. Decisions are recorded as they arise and collected in §9; the work breakdown is in §10.

Claims about on-device performance in §4 are measured, not estimated — see `benchmarks/ASSESSMENT.md` for methodology and raw numbers. Where something is still unmeasured, it says so.

---

## 1. What we're building

**A free iOS podcast app that is as good as Overcast, and that automatically skips the ads.**

It transcribes every episode on the device, uses that transcript to find chapter boundaries and advertisement start/stop times, and then simply doesn't play the ads. Everything happens on the phone. No account, no server, no audio or transcript ever leaves the device.

That last part isn't just a privacy stance — it's what makes "free" sustainable. If every episode had to be processed in a datacenter, we'd have a per-listener-per-hour bill and we'd need to charge. Because the phone does the work, our marginal cost per user is zero, and we can give the whole thing away.

Transcription earns its keep twice over. It's how we find ads, and it's also a feature in its own right: search inside episodes, jump to where something was mentioned, read along, chapters for navigation. A user who never cared about ads still gets a better player.

---

## 2. Why this is worth doing

Podcast ads have gotten worse. Dynamic ad insertion — where the ad is stitched into the audio at download time rather than baked in by the host — means the same episode has different ads for different listeners, more of them over time, and ads freshly injected into episodes from years ago. Back-catalog listening is now full of spots for products that no longer exist.

**We are not first.** As of August 2026 there are at least five shipping iOS apps doing on-device podcast ad-skipping: Skipper, PodSkip, Herd, Podgy, and PurerPodcasts. Skipper in particular is close to a feature-for-feature match for this description — on-device detection, live transcripts, a user feedback loop — and has been in the App Store since January 2026.

So the honest question is why we'd build another one. Two answers.

**First: they all monetize early, and we won't.** Skipper gates unlimited podcasts behind a $9.99 purchase. PodSkip charges for auto-skip and offline listening. That pricing is now a promise they can't cheaply break. We give the whole thing away, and that's a durable position rather than a temporary undercut.

**Second: most of them are ad-skippers first and podcast apps second.** The thing that makes someone actually switch apps is not a 3% better ad-recall number — it's whether the app is pleasant to live in every day. CarPlay that works. A queue that behaves. Smart speed, sleep timer, a Watch app. If our wedge is "free and as good as Overcast," then a mediocre player with excellent ad-skipping fails on its own terms.

> **Decision D1 — The wedge is free.** Core app free forever, no paywall on ad-skipping. Player quality at parity with Overcast and Apple Podcasts. The ad-skipping is the differentiator; the player is table stakes, and it is the larger piece of work.

> **Decision D2 — Monetization comes later, from scale.** Direction: an Overcast-style first-party ad network once we have users, or an additive paid feature. Never a paywall on ad-skipping itself. See §7 for the awkward question this raises and how we answer it.

---

## 3. What using it feels like

Walk through it as a user, because the design decisions fall out of this.

**Subscribing.** Search a directory, add a feed. We use [Podcast Index](https://podcastindex.org) — free, open, ~4M feeds, no auth, and not tied to Apple's catalog, which matters when we eventually build for Android. Apple's iTunes Search API is a free fallback.

**Overnight.** New episodes download in the background. As each one lands, the phone transcribes it, works out the chapters, and marks the ad segments. By morning the episode is ready: not just downloaded, but understood.

**Pressing play.** Playback starts. When the episode reaches an ad, it doesn't play it — the player jumps the segment and shows a small, dismissible note: *skipped 62 seconds of ads · undo*. Tapping undo replays that segment and tells the model it got it wrong.

**The chapter list.** Every episode has one, whether or not the publisher provided chapters. Tap to jump. Search across your library finds the moment something was said and takes you there.

**When it gets it wrong.** Two gestures: *that was an ad* and *that wasn't an ad*. Both take effect immediately on this episode, and both teach the local model. Because the same sponsor read recurs across episodes of a show, one correction tends to fix the whole series.

That last point deserves emphasis, because it's the design principle underneath everything:

> **Skipping real content is far worse than playing an ad.** A user who hears twenty seconds of a mattress ad is mildly annoyed. A user who loses the punchline of a story doesn't trust the app again. Every threshold, metric, and default in this project is tuned around that asymmetry — we would rather miss an ad than eat a sentence.

---

## 4. How it works

### The pipeline

Every episode goes through four stages:

```
  download ──► transcribe ──► chapters ──► ad start/stop
```

The transcript is the backbone. It never leaves the phone.

**Transcription** uses Apple's `SpeechAnalyzer` / `SpeechTranscriber`, introduced in iOS 26. The system manages the language assets, so we ship no model of our own. Choosing it over WhisperKit or whisper.cpp saves us about a gigabyte of app download and a pile of model-conversion work.

**This is now measured, not assumed** (see `/benchmarks`). Across 3h19m of real podcast audio it ran at **~50× realtime** — a 60-minute episode transcribes in about 72 seconds — using ~1.2 CPU cores and ~185 MB, with word-level timestamps that showed **no drift**, verified at t=4938s inside an 83-minute episode. The English model is a 139 MB one-time system download. Performance was flat across formats: a 10-minute news brief and an 83-minute panel show cost the same per second of audio. **Transcription is a solved problem for us.**

One caveat that matters: **named-entity accuracy is only 58.7%**. Sponsor brand names are precisely what breaks — Odoo becomes "Odu", Hims becomes "Hymns", Indeed.com becomes "ND.com". This has two consequences, and they pull in opposite directions:

- **Good news for ad detection.** Ad *structure* survives perfectly intact. "This message comes from", "dot com slash", "terms apply" all transcribe cleanly. So detection must key on structural and formulaic language, **never on recognising brand names**.
- **Bad news for transcripts as a feature.** 58.7% entity accuracy is too low for a search index a user would trust. Track F1 needs to account for this — seeding `AnalysisContext.contextualStrings` from RSS metadata (show name, host names, known sponsors) is the obvious first mitigation.

**Chapters and ad detection** use Apple's `SystemLanguageModel` — the ~3B on-device LLM behind Apple Intelligence, via the FoundationModels framework. It reads the timestamped transcript and returns structured output: chapter titles with start times, and ad segments with start, stop and category.

Because the model's context window is ~4k tokens, a 60-minute transcript doesn't fit; we chunk with overlap and stitch the results, keeping timestamps correct across boundaries. That stitching logic is **built and validated** — an oracle test reconstructed 13/13 ad blocks with 0.000s timestamp error, including 8 spans split across chunk boundaries. (Worth knowing: estimating tokens as `chars/4` underestimates this content by ~40%; real worst case is 3.12 chars/token.)

**The model's actual quality is still unmeasured** — see §8. What we do know is that **this stage, not transcription, is the performance risk.** A 60-minute episode needs ~19 model calls per pass. On published iPhone 15 Pro throughput that's roughly 180s for ads alone and ~275s for ads plus chapters, which on top of transcription is at or over our five-minute budget. Decode dominates at ~85%, so the levers are asking for less output, running chapters lazily rather than in the playback path, and — most promising — **lexically prefiltering chunks that cannot contain an ad**, since ads occupy only 6–22% of an episode and cluster in blocks.

**Ads arrive in blocks of 2–5 spots**, not as scattered individual placements. That reframes the task: roughly 4 boundary detections per episode rather than 13 independent classifications.

> **Decision D3 — Build against the on-device LLM.** It requires A17 Pro or later, which excludes part of the older fleet. We build against it anyway rather than maintaining a second detection path from day one.
>
> **D3 amended, 2026-08-24 — the benchmark surfaced a fact that changes the shape of this.** Apple Intelligence is not merely a hardware gate: it is **opt-in and off by default**. Our benchmark host is fully eligible hardware and still reported `unavailable(appleIntelligenceNotEnabled)`, with the model weights absent from disk. So the LLM is missing not just on older phones but on an unknown and probably large share of *eligible* ones. An app whose core promise silently fails for those users is not shippable.
>
> The benchmark also found the answer. Ad blocks in our sample open with formulaic language that survives transcription perfectly — "This message comes from" opened an ad block **with total reliability**. A cheap lexical detector needs no model, no Apple Intelligence, and no meaningful compute. **So: patterns are the floor, the LLM is the ceiling.** Ship pattern-based detection as the baseline that always works, and use the LLM to refine boundaries, categorise, and catch the host-read spots that don't announce themselves. This also happens to be the single largest performance optimisation available, since it removes most of the 19 model calls.

> **Decision D10 — Detection has two tiers: a model-free lexical baseline that always works, and LLM refinement where available.** This drops the hard dependency on Apple Intelligence without carrying a second full ML stack.

### The one genuinely hard timing problem

Pre-roll ads are at 0:00. That's the first thing a user hears. So it is not enough to process episodes eventually — **the beginning of an episode must be analyzed before the user can reach it.**

This rules out the obvious design (download fully, then process, then allow playback), which would leave a fresh episode unprotected for minutes. Three things follow:

**Process during the download, not after it.** A podcast download over wifi finishes in seconds; transcription is much slower. So there's no reason to wait — as soon as the first bytes of audio are on disk, transcription starts on that prefix. Download and analysis overlap, and download stops being on the critical path at all.

**Always process front to back.** Never out of order. The head of the episode is both what's needed first and where the pre-roll lives, so strict sequential processing is also priority processing. Analysis then stays ahead of the playhead for the rest of the episode by a growing margin.

**Hold playback briefly rather than skip late.** If a user hits play on an episode we haven't seen before, we analyze the first minute or two and show a brief *checking for ads…* state before starting. How brief depends on real numbers we don't have yet — if transcription runs at 20× realtime, two minutes of audio is about six seconds of work, plus a few seconds for the LLM pass. Around ten seconds is probably tolerable; thirty is not. **This is the single most important number the benchmark in `/benchmarks` is measuring.**

In practice the race rarely happens: most listening is of episodes that auto-downloaded hours earlier and were processed while the phone sat on a charger. The race only matters for download-and-play-immediately and for streaming, and those are exactly the cases the prefix-first design handles.

> **Decision D4 — Prefix-first, download-concurrent processing.** Transcription begins on partial audio while the file is still downloading, always in order from 0:00, and playback of an unanalyzed episode waits on a short head-start window rather than starting unprotected.

### Refining the boundaries

The LLM gives us approximate ad boundaries from the transcript. Cutting exactly there would clip words. So a final pass snaps each boundary to a real acoustic edge — silence, a music-bed transition, a speaker change — and deliberately under-skips at the edges, preferring to leave half a second of ad in rather than take half a second of content out. Segments shorter than about five seconds aren't skipped at all; the jump is more jarring than the ad.

### Remembering ads we've already seen

The same sponsor read appears in episode after episode. Rather than re-analyzing it every time, we keep a local fingerprint cache: an acoustic signature of each ad we've identified, matched against new episodes. A recognized creative is marked instantly, with no LLM pass, and — crucially — **it's found wherever it lands**, which is what makes this work under dynamic insertion where timestamps shift between downloads.

This is purely a local optimization: your library teaches your phone. It's also the piece that would one day let devices share ad knowledge with each other, which brings us to what we're not building.

---

## 5. What we're deliberately not building

Three things we considered seriously and set aside. Each is here because the reasoning matters later.

### No backend, no crowd-sourced database

The obvious extension is SponsorBlock's model: users report ads, everyone benefits. We designed it, and then cut it.

The problem is that dynamic ad insertion breaks the naive version. SponsorBlock keys segments to an immutable YouTube video ID, so "ad at 4:12" is true for everyone. In podcasting, your copy and mine have different ads at different offsets, so shared timestamps are worthless. The fix is to share *ad fingerprints* rather than timestamps — identify the creative, let each device locate it in its own copy — which works, but requires a service, a trust model to stop poisoned records skipping real content on thousands of phones, and an anti-abuse story that doesn't depend on user identity.

That's a lot of machinery for something that isn't the wedge.

> **Decision D5 — No crowd layer in v1. The app is fully local.** No backend at all. If it returns later it will be **metadata only** — episode duration, chapter names and timestamps, ad start/stop times. **Never transcripts.**

That second sentence is doing real work. An earlier draft had the service caching transcripts so users wouldn't each pay the transcription cost. It was a genuinely better product — instant transcripts for popular shows — but transcripts are derivative works of copyrighted audio, and distributing them at scale is a legal question we'd have to answer. Timings, chapter titles and durations are *facts about* a work, and facts aren't copyrightable. Restricting any future service to metadata keeps it in the same safe category SponsorBlock has always occupied, and means we never have to have that conversation.

The v1 consequence: **no server, no server bill, no legal exposure, and nothing to secure.**

### Not forking Pocket Casts

[Pocket Casts' iOS app](https://github.com/Automattic/pocket-casts-ios) is open source under MPL-2.0, is a real shipping player, and would hand us years of polish. MPL-2.0 permits commercial use — it's file-level copyleft, so modified MPL files stay MPL and must be published, while new files we author are ours, and unlike GPL there's no App Store conflict. Licensing was never the blocker.

The blocker is architectural: it's a *client for Automattic's servers*. Sync, discovery, and refresh all run through their `pocketcasts-api` over protobuf, which we have no right to use. Forking means replacing the app's entire data spine and maintaining that divergence forever.

> **Decision D6 — Greenfield the app; use Pocket Casts as a reference implementation.** We read it to learn how to do the hard iOS integration work — CarPlay, Watch, Siri, background downloads, `AVAudioSession` interruptions, `MPNowPlayingInfoCenter` — and reimplement. Reading source to learn an API creates no licensing obligation; copying expression does. So: understand it, never paste it, and keep a published register of anything we knowingly do lift.

### YouTube support, parked

A tempting idea: let users add YouTube channels, pull the audio with `yt-dlp`, and run the same pipeline. Many podcasts are now YouTube-first, and their video ads and sponsor reads are exactly what we're built to remove.

We're not doing it for iOS v1, for one blunt reason: **it's the fastest way to get pulled from the App Store.** Downloading YouTube audio violates YouTube's terms, and Apple has a long record of removing apps that do it. There's also no clean way to ship it — `yt-dlp` is Python, iOS can't run it, and YouTube extraction breaks constantly, which a two-week App Store review cycle can't track.

> **Decision D7 — YouTube ingestion is parked, not rejected.** It's a strong fit for a future desktop version, where none of the distribution constraints apply. Worth revisiting then. Not on the iOS path.

---

## 6. Requirements

| # | Requirement | Class |
|---|---|---|
| R1 | Full podcast client: subscribe, download, queue, play | Must |
| R2 | Player quality at parity with Overcast / Apple Podcasts | Must — this is the wedge |
| R3 | Automatic ad detection and skipping | Must |
| R4 | Per-episode pipeline: download → transcribe → chapters → ad start/stop | Must |
| R5 | Chapters are a first-class feature for navigation and search, not a by-product | Must |
| R6 | **All processing on-device.** No server-side inference, no audio or transcripts leaving the phone | Must — architectural invariant |
| R7 | Analysis begins during download and runs front-to-back, so the head of an episode is protected before playback reaches it | Must |
| R8 | Content-preservation is the primary quality metric; never skip real content | Must |
| R9 | Free forever. No paywall on ad-skipping | Must |
| R10 | iOS only for v1. Android and desktop are later targets; don't foreclose them | Must |
| R11 | Runs well on the last three years of iPhones. Older devices supported, slower is acceptable | Must |
| R12 | User corrections take effect immediately and generalize across a show's episodes | Should |
| R13 | If we ever run a service, it carries metadata only — never transcripts | Constraint on future work |
| R14 | If we ever sell ads, our detector skips them by the same rules as everyone else's | Must |

**Non-goals for v1:** no backend of any kind; no accounts or cross-device sync; no video; no YouTube ingestion; no social features; no analytics SDKs; no Android or desktop code in this repo.

---

## 7. The uncomfortable questions

Three things worth confronting rather than discovering later.

**We plan to skip ads and then sell ads.** Overcast did exactly this and survived, so it's defensible, but it needs an answer before launch. The only credible one: **our detector skips our own ads, by the same rules as everyone else's.** An exemption is the moment the product becomes a lie, and users would find it within a day. That means our inventory has to be worth buying despite being skippable — which probably points at in-app display placements rather than injected audio. Decide before selling anything, not after.

**Ad-skipping itself is legally settled, despite sounding risky.** *Sony v. Universal* established time-shifting as fair use; in *Fox v. Dish* the court declined to enjoin AutoHop ad-skipping largely because the user performs the skip. We never modify the audio file, never rehost a feed, never proxy. This is user-controlled playback, and it's fine.

**The player, not the ML, is the schedule risk.** "As good as Overcast" is a decade of someone else's accumulated polish — CarPlay, Watch, Siri, widgets, chapters, streaming, robust background downloads, per-podcast settings, OPML. Building that greenfield is the bulk of v1. The ad detection is the interesting part and the smaller part.

---

## 8. What we don't know yet

Ordered by how much they'd change the plan.

**Answered by the benchmark (2026-08-24):** transcription speed and accuracy (~50× realtime, no timestamp drift, 58.7% entity accuracy); chunk sizing and timestamp stitching (built and validated); that ads cluster in blocks; and that the LLM stage, not transcription, is the performance risk. Full detail in `benchmarks/ASSESSMENT.md`.

**Still open:**

1. **Is the on-device LLM actually good at this?** Unmeasured and blocking — Apple Intelligence is disabled on the benchmark host, so no chapter or ad-detection quality number exists yet. **This needs Apple Intelligence enabled on the Mac (a Settings toggle plus a multi-GB download), or deployment to the paired iPhone 15 Pro Max.** Until then, every quality claim about ad detection is a hypothesis.
2. **What is the guardrail refusal rate on real podcast content?** An unquantified risk that could cause silent per-chunk failures. Health-product sponsor reads, political news, and profanity in chatty shows are all plausible triggers. The harness already records failed chunks; measure this the moment the model is live.
3. **How long can the head-start window be** before "checking for ads…" feels broken? Transcription of a two-minute prefix is now known to cost ~2.4s, so this is dominated by the analysis pass — which is exactly what the lexical baseline (D10) makes nearly free.
4. **Minimum iOS version.** Recommending **iOS 26+**, which gets us `SpeechAnalyzer` with nothing to ship, at the cost of pre-iPhone-11 hardware.
5. **Are chapters and ads one problem or two?** Both are "segment the episode into labelled spans," and one pass emitting typed spans may be cheaper and more accurate than two. Prompts for both approaches are built and waiting on model access. Note the timing argument now favours splitting them regardless: ads gate playback and are needed immediately; chapters are a browse affordance that can be generated lazily.
6. **Skip default:** silent auto-skip from install, or confirm-first until trust is earned? Leaning auto-skip with a persistent undo affordance, since it has to feel automatic to be worth switching apps for.
7. **Can we use a frontier model off-device to build evaluation data?** R6 binds *inference*, not our development process. Labelling a corpus on a workstation involves no user data and would accelerate evaluation considerably.

---

## 9. Decision log

| # | Decision | Rationale |
|---|---|---|
| D1 | The wedge is free; player at Overcast parity | Every competitor monetizes early; that's a promise they can't cheaply break |
| D2 | Monetize later from scale, never a paywall on skipping | Free is the wedge; gating it would forfeit it |
| D3 | Assume Apple's on-device LLM is available | Avoids maintaining a second detection path; revisit if install base disagrees |
| D4 | Prefix-first, download-concurrent processing | Pre-rolls are at 0:00; eventual processing is too late |
| D5 | No crowd layer, no backend in v1; any future service is metadata-only | Not the wedge; and metadata-only sidesteps transcript copyright entirely |
| D6 | Greenfield the app, Pocket Casts as reference only | Its backend coupling, not its licence, is the blocker |
| D7 | YouTube ingestion parked for a future desktop version | App Store risk and an unshippable extraction stack on iOS |
| D8 | Apple `SpeechAnalyzer` as the transcription engine | No model to ship, ANE-optimised; WhisperKit is the fallback |
| D9 | Podcast Index as the directory | Free, open, cross-platform; iTunes Search as fallback |
| D10 | Two-tier detection: lexical baseline always, LLM refinement where available | Apple Intelligence is opt-in and off by default, so an LLM-only product silently fails for many eligible users |

---

## 10. The work

Six tracks. Detailed plans get written per item as we reach them; this is the map.

### Track A — The player (the big one)
- **A1 · Core client.** Feed parsing and the long tail of malformed RSS, Podcast Index integration, background downloads, storage management, playback engine, queue semantics. Podcasting 2.0 tags — `podcast:transcript` and `podcast:chapters` let us skip work entirely when publishers provide them.
- **A2 · Platform integration.** CarPlay, Watch, Siri and App Intents, widgets, lock screen, `AVAudioSession` edge cases, Spotlight indexing. Pocket Casts and AntennaPod as references. Includes the question no reference app answers: what does an ad-skip look like on a car screen, where there's no room for an undo toast?
- **A3 · Parity checklist.** Write down explicitly what "as good as Overcast" means — smart speed, voice boost, per-podcast settings, sleep timer, chapters, streaming, OPML — and treat completion as a launch gate.
- **A4 · Data model and storage.** SQLite/GRDB with FTS5 for transcript search. Transcript, chapter, and segment schemas; versioning so a model upgrade can invalidate and recompute; migrations from day one.

### Track B — The pipeline
- **B1 · Transcription integration.** `SpeechAnalyzer` with word-level timings, asset management, partial-file/streaming input.
- **B2 · Lexical ad detection.** The model-free baseline from D10: formulaic ad-opening and closing patterns, block-boundary detection rather than per-spot classification. Cheap, always available, and the thing the whole product's reliability rests on. Also serves as the prefilter that makes B3 affordable.
- **B3 · LLM segmentation.** Chapters and ad refinement via `SystemLanguageModel`: chunking with overlap, timestamp stitching (already built and validated in `/benchmarks`), guided output, capability probing via a real generation rather than `availability`, and guardrail-failure handling. Ads in the playback path; chapters generated lazily.
- **B4 · Prefix-first scheduler.** The heart of R7 — concurrent download and analysis, strict in-order processing, head-start gating, staying ahead of the playhead, resumable checkpoints when the app is killed mid-episode.
- **B5 · Background execution.** `BGProcessingTask`, thermal and battery policy, graceful degradation. **This is where on-device-ML apps quietly die** — treat it as a first-class risk, not plumbing.
- **B6 · Boundary refinement.** Snap to silence, music-bed edges and speaker changes; deliberate under-skip padding; minimum segment length; the seam treatment at the cut.
- **B7 · Local ad fingerprint cache.** Chromaprint-style signatures so repeat sponsor reads are caught instantly and survive dynamic insertion.

### Track C — Quality
- **C1 · Evaluation corpus and harness.** Hand-labelled gold set across genres and formats, never used for tuning. Primary metric: content-preservation rate (target ≥99%). Secondary: ad recall (target ≥85%), boundary error p50/p95. Runs in CI on every prompt or model change.
- **C2 · Performance budget.** Real-time factor and memory per device tier; peak-memory ceilings, since a background task that exceeds them gets killed. Target: 60-minute episode fully processed in ≤5 minutes on current hardware, under 8% battery, no sustained throttling.
- **C3 · Correction loop.** The two gestures, immediate local effect, generalization across a show via B6.
- **C4 · Testing.** Malformed-feed corpus, audio interruption and route-change cases, CarPlay and Watch, long-soak battery and thermal runs, physical device matrix. **Note from the benchmark: the iOS Simulator reports `SystemLanguageModel` as `available` but is a stub — every generation fails with `guardrailViolation`.** Any LLM behaviour must be verified on real hardware, and the capability probe must be a real generation, not an availability check.

### Track D — Trust
- **D1 · Privacy.** Nothing leaves the device; privacy manifest and nutrition labels; no analytics, or strictly local with an in-app viewer; opt-in crash reporting only. With no backend, this is a claim we can actually make good on.
- **D2 · Legal and App Store.** Dependency licence register, the Pocket Casts borrowed-code register, App Store review posture, how we describe ad-skipping in metadata.

### Track E — Launch
- **E1 · Release and beta.** TestFlight cohorts, launch criteria, support with no support team, branding and naming.
- **E2 · Monetization.** The ad-network position including §7's "we skip our own ads" commitment, plus the minimal architectural seams v1 should keep open.

### Track F — Later
- **F1 · Transcript features.** Cross-library search, tap-to-seek, shareable clips, accessibility. What makes the app worth using even when detection is merely good.
- **F2 · Portability.** Android and desktop. Keep model artifacts, prompts, wire formats and detection logic framework-agnostic so the port is mechanical; no shared Rust/C++ core in v1.
- **F3 · Parked ideas.** YouTube ingestion on desktop (D7); a metadata-only shared index (D5).

---

## 11. Sequencing

| Phase | Focus | Exit gate |
|---|---|---|
| **0 · Feasibility** | The `/benchmarks` experiment; parity checklist; minimum iOS version | **Half met.** Transcription is measured and comfortable. Ad-detection quality is still unmeasured and blocked on enabling Apple Intelligence. Go/no-go on the LLM half remains open — though D10 means a negative result is survivable rather than fatal. |
| **1 · Skeleton** | A1, A4, B1, C1 started | A working podcast player that transcribes on-device. No ad detection yet. Gold set under construction. |
| **2 · Detection** | B2, B3, B4, B6, B7, C1, C2 | ≥99% content-preservation and ≥85% ad recall on the gold set, within the performance budget. Chapters for every episode. |
| **3 · Product** | A2, A3, B5, C3, C4, D1 | Platform integration complete, correction loop closed, survives long-soak testing. |
| **4 · Launch** | A3 signed off, D2, E1 | Parity checklist complete — it's the wedge, so it gates release. |

Phase 1 is the long one. Greenfield plus Overcast parity is the schedule, and it's measured in months, not weeks.

---

## Appendix — Landscape

**Competitors (iOS, shipping as of Aug 2026):** [Skipper](https://apps.apple.com/us/app/skipper-auto-skip-podcast-ads/id6757127240) — closest match; on-device, transcripts, feedback loop, free with $9.99 IAP, shipping since January 2026. [PodSkip](https://podskip.app/) — on-device, real-time, paid auto-skip. Herd, Podgy, PurerPodcasts — same category. **None has a crowd layer; all monetize early.**

**Server-side / open source:** [MinusPod](https://github.com/timothymiller/MinusPod) — self-hosted proxy doing Whisper → LLM detection → FFmpeg cut → clean RSS, with Chromaprint fingerprinting for dynamically-inserted ads. The closest architectural precedent to our pipeline, and worth reading. ZeroAds — commercial, server-side, claims ~97–98% of ad time caught; a quality benchmark to beat.

**Crowd-sourcing prior art:** SponsorBlock **does not support podcasts** — it's YouTube-only, keyed to video IDs. [Spot SponsorBlock](https://spotsponsorblock.org/) extends it to Spotify podcasts and runs on SponsorBlock's own server via its `service` parameter. No crowd-sourced database keyed to RSS podcast audio exists, because dynamic ad insertion makes shared timestamps meaningless — see D5. If we ever build one, SponsorBlock's k-anonymity lookup (query by hash prefix so the server never learns what you're listening to) is the design to copy.

**Reference implementations:** [pocket-casts-ios](https://github.com/Automattic/pocket-casts-ios) (MPL-2.0) for iOS integration; AntennaPod (GPLv3, Android) for feed-parsing robustness — study behaviour, don't copy code.

**Transcription alternatives:** WhisperKit (Swift/CoreML, ANE-optimised, word timestamps) is our fallback; whisper.cpp is the portable option that matters if we build for Android.
