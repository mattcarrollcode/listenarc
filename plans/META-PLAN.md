# Dop — Meta-Plan (PRD-0)

**Status:** Draft for review · **Date:** 2026-08-23 · **Owner:** @mattcarrollcode
**Type:** Meta-plan. This document does *not* specify an implementation. It defines the product, fixes the constraints that every downstream plan must respect, and enumerates **the plans we need to write**, in the order we need to write them.

---

## 1. Product thesis

A **genuinely free** iOS podcast player that is as good as Overcast or Apple Podcasts as a *player*, and that also transcribes episodes **on the device** and **automatically skips the ads** — host-read sponsorships and dynamically-injected spots alike — with no paywall, no account, and no audio ever leaving the phone.

Transcription is not just a means to ad detection; it is a first-class feature (search inside episodes, jump-to-mention, readable transcript, shareable clips, accessibility).

**One-line pitch:** *SponsorBlock for podcasts, except the detector lives in your pocket.*

**Per-episode pipeline (R14):** download → transcribe → generate chapters → identify ad start/stop times. Chapters and ad boundaries are both durable, searchable episode structure — they make navigation and search good, not just playback clean.

### The wedge (decided)

Every shipping competitor monetizes early: Skipper gates unlimited podcasts behind $9.99, PodSkip charges for auto-skip and offline. **We give the whole thing away.** Free is the wedge, and it is a durable one, because their pricing is now a promise they cannot cheaply break.

Two consequences that bind every plan below:

1. **Player parity is not optional.** If the wedge is "free and as good as Overcast," then a mediocre player with great ad-skipping fails. P4 carries a hard parity bar, and it is the largest single chunk of v1.
2. **Monetization comes later, from scale, not from gates.** Direction: an Overcast-style first-party podcast ad network once we have users, or a paid feature that is genuinely additive. Never a paywall on ad-skipping itself. P19 owns this, and it now has an actual direction to plan against — plus two problems to solve, below.

**Explicitly not our wedge:** open source / self-hosting. MinusPod already serves the users who will stand up a server; that is a tiny population. Our code being open is a nice-to-have and a trust signal, not a reason anyone installs the app.

---

## 2. Requirements (as given, restated as binding constraints)

| # | Requirement | Class |
|---|---|---|
| R1 | Full podcast player: subscribe, download, play, queue | Must (v1) |
| R2 | Automatic ad detection + skip during playback | Must (v1) |
| R3 | Episode transcription, exposed to the user as a feature | Must (v1) |
| R4 | **All inference on-device.** No server-side audio processing. Zero recurring compute cost. | Must — architectural invariant |
| R5 | iOS only for v1; Android + desktop are explicit future targets | Must (v1 scope) / Later |
| R6 | AI/ML for both transcription and ad detection | Must |
| R7 | Crowd-sourced ad reporting, SponsorBlock-style | Should (v1.x) — see R8 |
| R8 | Crowd data **cannot be the primary mechanism**: dynamic ad insertion (DAI) means timestamps differ per listener per download | Must — design constraint |
| R9 | Runs acceptably on the last 3 years of iPhones (iPhone 15 / A16 → iPhone 17 / A19). Older devices supported, slower is OK | Must |
| R10 | App is free. Monetization deferred, but do not architect it away | Must |
| R11 | **Core app free forever, no paywall on ad-skipping.** Later monetization via a first-party ad network (Overcast model) at scale, or an additive paid feature | Must — this is the wedge |
| R12 | Player quality **at parity with Overcast / Apple Podcasts**. The ad-skipping is the differentiator; the player is table stakes | Must (v1) |
| R13 | **Our own backend**, keyed on RSS feed/episode identity, storing transcripts, chapters and ad timings. **No user data of any kind.** SponsorBlock is a design reference, not a fork | Must — see P13, P25 |
| R14 | **Every episode runs a 4-stage pipeline: download → transcribe → generate chapters → identify ad start/stop.** Chapters are a first-class output, for navigation and search, not just a by-product | Must (v1) |
| R15 | Our own ads (if/when we have them) are skipped by our own detector, same rules as everyone else's | Must — see P19 |

### Non-goals for v1
- No server-side transcription, no "clean RSS feed" proxy service, no re-hosting or redistribution of modified audio (legally and financially the wrong shape — see P3). The one server we *do* run is the **Episode Index** (P13): text, timings and hashes — no audio, no inference, and **no user data**.
- No self-hosting story as a user-facing feature (D4).
- No video, no YouTube, no music.
- No social feed, comments, or recommendations.
- No paid tier, no ads of our own, no analytics SDKs.
- No Android/desktop code in the v1 repo (but see P20 for what we keep portable).

---

## 3. Architecture sketch

Just enough shape for the plan boundaries below to make sense. **This is not the design** — P4 and P11 own it.

```
RSS feed ──► Feed/Episode store ──► Download ──► Audio file (local)
                                                     │
                        ┌────────────────────────────┤
                        ▼                            │
            ┌───────────────────────────┐            │  cache miss, or
            │  EPISODE INDEX (ours)     │            │  unseen DAI variant,
            │  key: feed+episode+       │            │  or local-only mode
            │       duration variant    │            │
            │  → transcript, chapters,  │            ▼
            │    ad start/stop          │      ┌─── full local pipeline ───┐
            │  k-anonymity lookup       │      │                           │
            │  NO user data             │      ▼                           │
            └───────────┬───────────────┘      │                           │
                cache hit → done in ms         │                           │
                        │                      │                           │
                    ┌────────────────────────────────┼──────────────────────┐
                    ▼                                ▼                      ▼
            Published transcript?          ASR (SpeechAnalyzer /     Audio fingerprint
            (podcast:transcript tag)        WhisperKit fallback)      (Chromaprint-like)
                    │                                │                      │
                    └──────────► Timed transcript ◄──┘                      │
                                        │                                   │
                                        ▼                                   │
                          ┌─────────────────────────────┐                   │
                          │  Segmentation pass (R14)    │                   │
                          │  · topic/chapter boundaries │                   │
                          │  · span labelling           │                   │
                          │  (shipped chapters win if   │                   │
                          │   podcast:chapters / ID3)   │                   │
                          └─────────────────────────────┘                   │
                                        │                                   │
                          ┌─────────────┴───────────────┐                   │
                          ▼                             ▼                   ▼
                    Chapter list              Text ad classifier    Match vs known-ad-creative DB
                    (navigation, search)      (windowed, w/ context)  (local + crowd-sourced)
                                                        │                   │
                                        ┌───────────────┴───────────────────┘
                                                     ▼
                                     Signal fusion + boundary refinement
                                     (VAD / silence / loudness / music bed)
                                                     ▼
                                          Ad segment list (per local file)
                                                     ▼
                                     Player skips ranges · UI shows why
                                                     ▼
                                    User correction ──► local truth + optional
                                                        anonymous crowd submission
```

**Two ideas that shape everything downstream:**

1. **Detection is just-in-time, not batch-only.** Processing must be able to run a look-ahead window in front of the playhead so a user can hit play on a fresh download immediately. Full-episode background processing is an optimization, not a prerequisite.
2. **Crowd data is keyed to ad *creatives*, not timestamps.** Because of DAI (R8), a shared record of "ad at 04:12–05:03" is worthless to the next listener. What generalizes is an *audio fingerprint of the ad itself* plus its *transcript text*, which can be located at any offset in anyone's copy. This makes the crowd layer a **precision booster** on top of the local model, never a dependency.

---

## 4. Strategic bets and top risks

| Bet / Risk | Why it matters | Which plan owns it |
|---|---|---|
| **On-device ASR is fast enough** for a 60-min episode on a 3-year-old phone at acceptable battery cost | If false, the entire product premise fails | P7, S1 |
| **Apple's SpeechAnalyzer (iOS 26+) is good enough** to be the default engine | Zero model download, no license questions, ANE-optimized, reportedly ~2× faster than Whisper large-v3-turbo. Would save us ~1GB of model shipping and a lot of engineering | P7, S1 |
| **Ad detection is a text problem first** | Transcript-based classification is cheap, portable, and debuggable; audio models are the fallback for music-bed / jingle-only spots | P8, P9 |
| **Apple's on-device LLM is unavailable on half our target fleet** | Foundation Models requires A17 Pro+ (iPhone 15 Pro and later). iPhone 15/16e/14 users get nothing. We need a small Core ML classifier that runs everywhere, with the LLM as a *quality upgrade* on capable devices, not the baseline | P8, P11 |
| **False positives are far more expensive than false negatives** | Clipping the punchline of a story loses the user forever; hearing 20s of an ad does not. Every metric and threshold must encode this asymmetry | P9, P12 |
| **The crowd layer needs a backend we swore not to run** | A shared DB implies *some* server. CloudKit public DB is the zero-ops answer for iOS but is a dead end for Android | P13, P20 |
| **App Store review + legal posture** | Local playback skipping is defensible (user-side time-shifting); modifying/redistributing audio is not. Stay on the right side of that line by construction | P3 |
| **The market is already contested, but everyone is charging** | At least five shipping iOS apps do on-device podcast ad-skipping (Skipper, PodSkip, Herd, Podgy, PurerPodcasts). We are not first — but all of them monetize early, and none has a crowd layer. Free + parity + crowd is an open lane | P22, P13 |
| **Player parity is the real cost** | "As good as Overcast" is years of accumulated polish in someone else's app. Underestimating P4 is the most likely way this ships late and mediocre | P4 |
| **We redistribute transcripts, not just timestamps** | Real but modest. Timings, chapters, durations and fingerprints are *facts* and carry no copyright exposure; only the transcript is a derivative work. Strong fair-use precedent, likely DMCA safe harbour, and the whole transcript industry operates unchallenged. Handle with three cheap mitigations, don't treat as a blocker | P3, P13 |
| **The index is empty on day one** | The "instant transcripts" advantage only exists once the index has content. Who is first for every episode, and does the bootstrap story work before we have users? | P13, P22 |
| **SponsorBlock's data is CC BY-NC-SA (non-commercial)** | Now mostly moot — one of several reasons we build our own rather than fork (D3). Still binding if we ever ingest their data: don't, without explicit permission | P3, P13 |
| **An ad-skipping app that later shows ads** | Overcast did exactly this, and it is defensible — but the trust and press risk is real, and it raises a question we must answer before we ever ship an ad: does our own detector skip our own ads? | P19 |

---

## 5. The plan inventory

Six tracks, 25 plans. Each entry: what it decides, what it must answer, what it depends on, what it produces, and when it lands.

Phases are defined in §6. Risk is my estimate of "chance this plan surfaces something that changes the product."

---

### Track A — Foundation & framing

#### P1 · Product definition & UX plan
- **Decides:** What the app *is* to a user beyond the ad-skip trick. Core listening flows, the skip experience, and how we build trust in an automated system that sometimes gets it wrong.
- **Must answer:** What happens visually/audibly at a skip (silent jump? a chime? a dismissible "skipped 62s of ads — undo" toast)? Is skipping automatic-by-default or confirm-first for the first N episodes? How does a user scrub *into* a skipped region deliberately? What does the transcript view look like and where does it live? What's the aggressiveness control (off / conservative / aggressive) and its default? What is the cold-start experience while episode 1 is still processing?
- **Depends on:** —
- **Produces:** Flows, wireframes, a written interaction spec for the skip moment, and the v1 feature cut line.
- **Phase:** 0 · **Risk:** Medium — the "undo/trust" model is the difference between delightful and infuriating.

#### P2 · Prior art & open-source leverage plan
- **Decides:** What we borrow versus build. (Findings so far in Appendix A.)
- **Must answer:** **Competitive teardown first** — install and instrument Skipper, PodSkip, Herd, Podgy, PurerPodcasts; measure their detection quality on our gold set, time-to-ready per episode, and where they feel bad. (Fork-vs-greenfield is settled by D5 — greenfield, with Pocket Casts as reference only. P24 owns extracting that knowledge.) What do we take from AntennaPod's feed-parsing edge cases? Which ASR runtime (SpeechAnalyzer / WhisperKit / whisper.cpp)? Which fingerprinting library, and does it have a usable Swift/C path? Is there anything reusable in the existing podcast-ad-stripping projects (MinusPod, ZeroAds, AdDetection) — code, labeled data, or just an approach to copy?
- **Depends on:** —
- **Produces:** An evaluation matrix (capability × license × maintenance health × Swift-friendliness) and a build/borrow decision per component.
- **Phase:** 0 · **Risk:** Low, high payoff.

#### P3 · Legal, licensing & App Store review plan
- **Decides:** Whether the thing we're building is shippable as designed.
- **Working verdict on MPL-2.0 / Pocket Casts (confirm with counsel before shipping):** **yes, we can build a commercial product on it.** MPL-2.0 is *file-level* weak copyleft — modified MPL files stay MPL and their source must be published; brand-new files we author carry no obligation and may be proprietary; the combined "Larger Work" ships under our own terms. Charging money is explicitly permitted. Two things it does **not** grant: **trademark** (§2.3 — no "Pocket Casts" name, logo, or branding, ever) and any right to Automattic's servers. Unlike GPL/AGPL, MPL-2.0 has **no known conflict with the App Store's terms**, so distribution is clean — worth stating plainly, because it's the reason MPL is a viable base where AGPL would not be. Obligations to operationalize: keep a manifest of which files are MPL-covered, publish our modifications to them, retain license headers, and honor the patent grant terms.
- **Must answer — the reference-code rule (D5):** *reading* MPL-2.0 source to learn how an API works is unrestricted and carries no obligation; what creates obligation is copying **expression**. For CarPlay/Watch/audio-session work the valuable content is mostly *which APIs to call in what order*, which is fact and technique, not protectable expression. Operating rule: **reimplement from understanding; never paste.** If we do knowingly lift a file or a substantial function, it stays MPL-2.0, keeps its header, and goes in a **borrowed-code register** we publish. Cheap to maintain from day one, expensive to reconstruct later.
- **Must answer — transcript redistribution (from D3). Scoped, because most of this is a non-issue:**
  - **No exposure at all:** ad start/stop times, chapter boundaries, durations, fingerprints. These are *facts about* a work, and facts aren't copyrightable (*Feist*). This is precisely why SponsorBlock has never had a copyright problem. A timings-and-chapters-only index is about as risky as a library catalogue.
  - **The only exposed piece is the transcript**, since verbatim transcription reproduces expressive content in another medium — implicating the reproduction and derivative-work rights.
  - **Why it's very likely fine anyway:** (1) *Authors Guild v. Google* upheld full scanning for a search index and *HathiTrust* upheld full-text search plus accessibility — search, navigation, and accessibility are exactly our purposes, and transcripts don't substitute for listening; (2) transcripts are submitted by users' devices, so **DMCA §512(c) safe harbour** likely applies with a registered agent and takedown process; (3) Podscribe, Listen Notes, Snipd, and Apple's and Spotify's own auto-transcripts all operate openly, with no litigation to speak of.
  - **The one caution:** *Fox News v. TVEyes* — a commercial indexer lost on its clip-viewing function partly because commerciality weakened fair use. R11's ad network makes us commercial, so stay tidy.
  - **Therefore, three cheap mitigations rather than a blocker:** register a DMCA agent and run a real takedown process; offer podcasters a per-feed opt-out (also a decent goodwill signal to creators); and keep full-transcript storage a **separable layer** that can be switched off per-feed or globally without breaking chapters or ad-skipping. All three are things we'd want regardless.
- **Note on the ad-skipping itself — this is the settled part, despite sounding like the risky one:** *Sony v. Universal* established time-shifting as fair use, and in *Fox v. Dish* the court declined to enjoin AutoHop ad-skipping largely because the *user* performs the skip. We never modify the audio file, never rehost a feed, never proxy. Squarely user-controlled playback.
- **Must answer:** Is client-side ad skipping legally distinct from modifying the feed? (Working assumption: yes — it's user-controlled playback of an unmodified file, closer to fast-forwarding a DVR than to redistributing an altered work. We never write a modified audio file, never rehost, never proxy a feed.) What are the App Store review risks (2.5.x, 5.2.x)? What are the license obligations of every dependency and every model weight (MPL-2.0 file-level copyleft, AGPL avoidance, Whisper weights, Apple model terms)? Do we need to avoid reproducing advertiser trademarks in UI ("skipped: Squarespace")? What does the crowd-submission flow imply for GDPR/CCPA if users can submit transcript snippets?
- **Depends on:** P2 (dependency list)
- **Produces:** A go/no-go memo, a dependency license register, and a set of "never do this" architectural rules.
- **Phase:** 0 · **Risk:** High impact if wrong, low probability of blocking.

#### P22 · Differentiation & positioning plan
- **Decides:** Why this exists given that Skipper, PodSkip, Herd, Podgy and PurerPodcasts already ship on-device podcast ad-skipping on iOS.
- **Wedge (decided, §1):** free forever + player parity with Overcast + the Episode Index nobody else has. Note the index gives us a *visible, immediate* advantage, not just a quality one: competitors all transcribe locally, so their users **wait** on every episode. Ours mostly don't. "Instant transcripts and chapters" demos in five seconds; "3% better ad recall" does not. Open source is a trust signal, not the pitch.
- **Must answer:** What do the incumbents actually get wrong (measured, from P2's teardown — detection quality on our gold set, latency to first play, skip feel, transcript quality, and *player* quality)? Where exactly is their paywall, and how many users hit it? What would make a Skipper user switch — is free enough on its own, or does it take free + visibly better detection? How fast can they respond by dropping their price, and what do we have left if they do? (Answer should be: the crowd layer, which they cannot copy quickly because it needs scale.)
- **Depends on:** P2, S2
- **Produces:** A positioning statement, a "what we do that they don't" list with evidence, and an explicit kill criterion.
- **Phase:** 0 · **Risk:** **High — and it's a Phase-0 gate.** Answer this before Phase 1 spend.

---

### Track B — The podcast app itself

#### P4 · Core client plan (feeds, downloads, playback)
- **Decides:** The unglamorous 80% that has to be excellent or the ML doesn't matter.
- **Must answer:** Feed discovery/search source — **Podcast Index** (free, open, ~4M feeds, cross-platform, survives our Android move) vs iTunes Search API (free, Apple catalog, zero auth) — or both. RSS parsing strategy and the long tail of malformed feeds. Podcasting 2.0 namespace support (`podcast:transcript`, `podcast:chapters`, `podcast:person`) — note `podcast:transcript` lets us **skip ASR entirely** on feeds that publish one. Download manager (background URLSession, retry, storage limits, auto-cleanup). Playback engine (AVPlayer vs AVAudioEngine — silence trimming and variable speed argue for the latter). Queue/continue-listening semantics. Cross-device sync: none in v1? iCloud/CloudKit private DB?
- **Approach (D5):** greenfield, with `pocket-casts-ios` and AntennaPod as reference implementations for platform integration (P24) and feed-parsing edge cases. We own the data layer from the start, which is the point — no Automattic API to excise, no upstream to diverge from.
- **Must also answer — the parity bar (R12):** write the explicit checklist we are held to, derived from Overcast and Apple Podcasts. Non-negotiables almost certainly include: smart speed / silence trimming, voice boost, per-podcast playback settings, robust queue and playlist logic, CarPlay, Apple Watch, AirPlay, Siri/Shortcuts, lock-screen and widget controls, sleep timer, chapters, streaming (not download-only), reliable background download, and OPML import/export. Which of these are v1 versus fast-follow? **This list, not the ML, is the schedule risk.**
- **Depends on:** P1
- **Produces:** Component design + API surface for the player and library layer, plus the signed-off parity checklist.
- **Phase:** 1 · **Risk:** **High in effort.** The biggest single chunk of v1 and the easiest to underestimate — "as good as Overcast" is a decade of someone else's polish.

#### P24 · iOS integration reference plan
- **Decides:** How we get Overcast-parity platform integration without the decade of trial and error, given D5 (no fork).
- **Must answer:** For each hard integration surface, what does a shipping app actually do? Read `pocket-casts-ios` (MPL-2.0, reference only — see P3's rule) and AntennaPod for: **CarPlay** (`CPTemplateApplicationScene`, list/now-playing templates, the driving-safety constraints, and what a *skip* should even look like on a car screen); **Apple Watch** (independent playback vs companion, complications); **Siri / App Intents / Shortcuts**; **background `URLSession` downloads** and their many failure modes; **`AVAudioSession`** interruption, route-change, and Bluetooth behavior; **`MPNowPlayingInfoCenter`** and remote-command handling; **widgets and Live Activities**; **Spotlight / Core Spotlight indexing** (which pairs well with our transcripts and chapters).
- **Must also answer:** Which of these are v1 versus fast-follow, feeding P4's parity checklist. And the one genuinely novel question no reference app can answer for us: **how do ad-skip and chapter navigation behave on CarPlay and Watch**, where there's no room for an "undo skip" toast and the user cannot look at the screen?
- **Produces:** A per-surface implementation brief with API sequences and known pitfalls, plus the borrowed-code register (P3).
- **Depends on:** P4
- **Phase:** 1 · **Risk:** Low individually, high in aggregate — this is the long tail that separates "a podcast app" from "a podcast app people switch to."

#### P5 · Data model & local storage plan
- **Decides:** How subscriptions, episodes, transcripts, segments, fingerprints, and user corrections are persisted and migrated.
- **Must answer:** SwiftData vs GRDB/SQLite (transcripts want full-text search → FTS5 argues for GRDB). Transcript representation (word-level vs segment-level timings; ~60KB/hour as JSON — cheap). How ad-segment results are versioned so a model upgrade can invalidate and recompute. Retention: do we keep transcripts after the audio is deleted? (Yes — they're tiny and they make search valuable.) Migration strategy from day one.
- **Depends on:** P4, P7, P8 (shapes of what gets stored)
- **Produces:** Schema, migration policy, storage budget.
- **Phase:** 1 · **Risk:** Medium — getting this wrong is expensive to unwind later.

#### P6 · Background processing & scheduling plan
- **Decides:** When the phone actually does the work, without wrecking battery or getting throttled by iOS.
- **Must answer:** `BGProcessingTaskRequest` (needs charging+idle in practice) vs processing during active playback vs foreground "prepare now" affordance. The look-ahead scheduler: how far ahead of the playhead must detection stay, and what happens when it can't keep up? Thermal state monitoring and graceful degradation (`ProcessInfo.thermalState`). Battery/data policy (Wi-Fi + charging defaults). What's the user-visible processing state machine (queued / transcribing 40% / analyzing / ready)? What happens when the app is killed mid-episode — resumable checkpoints?
- **Depends on:** P7, P11 (real perf numbers)
- **Produces:** Scheduling design, degradation ladder, state machine.
- **Phase:** 2 · **Risk:** **High.** iOS background execution is the classic place where an on-device-ML product quietly dies. Treat this as a first-class engineering risk, not plumbing.

---

### Track C — The ML core

#### P7 · Transcription engine plan
- **Decides:** Which ASR runs on which device, at what quality.
- **Must answer:** The bake-off — Apple **SpeechAnalyzer/SpeechTranscriber** (iOS 26+, on-device, ANE, no model to ship, system-managed language assets, reportedly ~2× faster than Whisper large-v3-turbo) vs **WhisperKit** (Core ML/ANE, word timestamps, streaming, model-size tiering) vs **whisper.cpp** (max portability, matters for P20). Measured on: real-time factor per device tier, WER on podcast audio (music beds, two hosts, crosstalk, accents), word-level timestamp accuracy (we need this for clean boundaries), memory ceiling, thermal behavior, language coverage. Do we need speaker diarization, or is it a nice-to-have that helps ad detection (host voice vs announcer voice is a strong signal)? What's the minimum iOS deployment target — **recommend iOS 26+** to get SpeechAnalyzer for free, accepting the loss of pre-iPhone-11 hardware; revisit if the install-base math is bad. Fallback ladder for older OS/devices.
- **Note (D3):** with the Episode Index (P13), on-device ASR becomes the **cold path** — long-tail podcasts, brand-new episodes, and local-only users — rather than the common path. That relieves pressure on the perf targets but does **not** remove the requirement: the index is empty on day one, someone has to be first for every episode, and local-only must remain fully functional.
- **Depends on:** S1 spike, P2
- **Produces:** Engine selection + device→model tier matrix + measured perf table.
- **Phase:** 0 (spike) → 1 (plan) · **Risk:** **High** — the single most product-defining technical choice.

#### P8 · Ad detection model plan
- **Decides:** How we actually find the ads.
- **Must answer:** The label taxonomy first — this is not binary. Programmatic/DAI spot · host-read sponsor · network cross-promo · self-promo (Patreon/merch/"rate us") · pre-roll trailer · content that merely *mentions* a sponsor. Which of these does the user want skipped, and is that per-category configurable? Then: model architecture for the text classifier (fine-tuned small transformer over sliding windows with left/right context → per-window probability → HMM/CRF smoothing into contiguous segments). Where does Apple's Foundation Models LLM fit — as a **verification pass on A17 Pro+ devices only**, never the baseline (it's unavailable on iPhone 15/16e/14 and most of the 3-year fleet). Do we need an audio-domain model (an AST-style spectrogram classifier) for music-bed/jingle spots that transcribe as nothing? Feature set beyond text: speaker change, loudness/LUFS jump, music-bed presence, position-in-episode prior, duration priors (spots cluster at 15/30/60s).
- **Must also answer:** Whether this model is the *same* model as P23's chapter segmenter (one joint typed-span pass) or a separate one. Adopt SponsorBlock's category vocabulary (P13) rather than inventing our own — it's battle-tested and it keeps merge-back viable.
- **Depends on:** P7 (transcript format), P9 (data), P23 (shared segmentation)
- **Produces:** Model architecture spec, feature spec, category taxonomy, fusion design.
- **Phase:** 2 · **Risk:** **High.**

#### P9 · Training data & evaluation plan
- **Decides:** How we know it works. Probably the highest-leverage plan in the document.
- **Must answer:** How do we build a labeled corpus without a data team? (Options: hand-label a few hundred episodes across genres; exploit DAI itself — download the same episode twice from different IPs/times and diff, which *automatically* localizes injected ads; mine feeds that publish `podcast:transcript`; bootstrap with an off-device frontier LLM to pre-label and human-verify — legitimate for *training data*, since R4 only binds inference.) Corpus composition targets (genre, solo vs panel, indie vs network, non-English). A frozen **gold set** that never touches training. Metrics that encode the asymmetry: primary = *content-preservation rate* (fraction of non-ad audio never skipped, target ≥99%); secondary = ad recall (target ≥85%); boundary error in seconds (p50/p95); per-category breakdown. Offline eval harness that runs in CI on every model change.
- **Depends on:** P3 (legal on corpus collection)
- **Produces:** Corpus spec, labeling guide + tooling, gold set, metric definitions, eval harness design.
- **Phase:** 1 (start early — data collection is long-lead) · **Risk:** **High.** Start this before P8.

#### P10 · Audio fingerprinting plan
- **Decides:** The DAI-proof identity layer, and the substrate for the crowd DB.
- **Must answer:** Which algorithm/library (Chromaprint/AcoustID-style, olaf, dejavu-style landmark hashing) and does it survive podcast re-encoding, loudness normalization, and the ad being trimmed differently? Fingerprint granularity (per 3s? per 10s?) and index size. Matching cost on-device against a local DB of N thousand ad creatives — must be milliseconds, not seconds. Privacy: a fingerprint must be one-way — it must not reconstruct audio or reveal *which episode* the user listened to (§P15). Also the cheap intra-library win: the same ad recurs across episodes of the same show *and* across shows, so even a purely local, never-shared fingerprint cache gets better the more you listen.
- **Depends on:** P2
- **Produces:** Algorithm choice, index design, benchmark results, privacy properties.
- **Phase:** 2 · **Risk:** Medium.

#### P11 · On-device inference & performance plan
- **Decides:** That it's actually fast enough, everywhere, forever.
- **Must answer:** Core ML conversion + quantization strategy (fp16 / int8 / palettization) per model. Compute-unit placement (ANE vs GPU vs CPU) and measured fallbacks. Peak-memory budget — a background task that exceeds it is jetsammed, which is the #1 crash mode for this class of app. The **device tier matrix**: Tier 1 A17 Pro+ (LLM verification available), Tier 2 A16/A18 non-Pro (Core ML classifier only), Tier 3 A13–A15 (smaller ASR model, longer processing, still correct), Tier 4 unsupported OS (crowd data + heuristics only, or no detection). Concrete budget targets: 60-min episode end-to-end in **≤5 min on Tier 1, ≤20 min on Tier 3**, at **<8% battery**, without sustained thermal throttling.
- **Depends on:** P7, P8
- **Produces:** Perf budget, tier matrix, conversion/quantization pipeline, continuous benchmark suite on real hardware.
- **Phase:** 2 · **Risk:** **High.**

#### P12 · Boundary refinement & skip-execution plan
- **Decides:** That skips feel surgical rather than lossy.
- **Must answer:** How to snap classifier boundaries to real acoustic edges (silence detection, VAD, music-bed on/offset, speaker change). Padding policy — deliberately under-skip at the edges so we never clip content (asymmetry again). Crossfade vs hard cut vs micro-fade at the seam. Merging adjacent segments separated by <2s. Minimum segment length (never skip <5s — it's more jarring than the ad). Handling the mid-sentence host-read that *begins* inside a story with no acoustic seam at all.
- **Depends on:** P8
- **Produces:** Post-processing spec + subjective A/B listening protocol.
- **Phase:** 2 · **Risk:** Medium — this is where "technically correct" becomes "feels good."

#### P23 · Chapter generation plan
- **Decides:** Stage 3 of R14 — turning a flat transcript into a navigable episode structure.
- **Must answer — the structural question first:** chapters and ads are *the same problem wearing different hats*. Both are "segment the episode into labelled spans." Do we run **one joint segmentation pass** that emits typed spans (`intro`, `topic`, `ad`, `selfpromo`, `outro`, `credits`) — reusing SponsorBlock's category vocabulary from P13 — or **two sequential passes** as R14's ordering implies? Joint is likely cheaper (one model, one traversal) and more accurate (ads usually *are* chapter boundaries, and each signal disambiguates the other: a topic break with sponsor language is an ad; sponsor language mid-topic is probably a mention). Sequential is simpler to build, debug, and ship. **Recommend prototyping joint, but keeping the outputs separable** so a bad chapter model can't degrade ad detection. This is the single most consequential design call in Track C after P7.
- **Must also answer:** Use shipped chapters when they exist — the `podcast:chapters` RSS tag and embedded ID3/MP4 chapter atoms — exactly as we do with `podcast:transcript` (P4). Many networked shows already publish them, and they're better than anything we'd infer. What's the merge policy when shipped chapters exist but miss the dynamically-inserted ads (the common case)?
- **Must also answer:** Chapter titling — extractive (first salient sentence) or generative (Foundation Models on Tier 1, template fallback elsewhere)? Titles must not hallucinate; a wrong chapter title is a small lie the user can see. Target chapter count/granularity for a 60-min episode (8–15?). Minimum chapter length. How chapters render in the player, lock screen, and CarPlay — iOS has native chapter affordances we should use rather than invent.
- **Must also answer:** Cost. This is a third inference stage inside the P11 budget; it cannot blow the ≤5 min Tier 1 / ≤20 min Tier 3 targets. If joint segmentation is roughly free on top of ad detection, that's a strong argument for it.
- **Depends on:** P7 (transcript), P8 (shares the segmentation model), P11 (budget)
- **Produces:** Segmentation architecture decision (joint vs sequential), titling approach, shipped-chapter merge policy, UI spec.
- **Phase:** 2 · **Risk:** Medium-high — mostly because the joint-vs-sequential call has long tails in both directions.

---

### Track D — Community layer

#### P13 · Episode Index — our backend
*(working name)*

- **Decides:** The service that lets one device's work benefit everyone. Keyed on RSS feed + episode identity, it stores **transcripts, chapters, and ad start/stop times**. It stores **no user data** — no accounts, no device IDs, no listening history, no IP logs.
- **Why this is bigger than a crowd ad-database:** it makes the *expensive* stage cacheable. Today every competitor transcribes locally, so every user pays the full ASR cost for the same episode. With an index, the first listener transcribes and everyone else **downloads a transcript, chapters and ad markers in a fraction of a second**. For any podcast with more than a handful of listeners, on-device ASR stops being the common path — it becomes the cold path for the long tail and for users who opt out. **This is now the strongest differentiator in the product** (P22): instant transcripts and chapters, where competitors make you wait.
- **Why not fork SponsorBlock:** our goals genuinely diverge. SponsorBlock stores small timestamp segments against an immutable video ID with a voting layer; we store rich derived structure (full transcripts, chapter trees) against an episode identity that **varies per listener** because of DAI. Their schema, their trust model's granularity, and their data license (CC BY-NC-SA, non-commercial — collides with R11) all pull the wrong way. **Reference their design, own our implementation.**
- **What we keep from SponsorBlock as a reference:** the **k-anonymity lookup** (client sends a short SHA-256 hash prefix of the episode key rather than the key itself, so the server cannot learn what you're listening to). This matters *more* for us than for them, because a feed ID is a much sharper privacy signal than a YouTube ID in aggregate. Also their **category vocabulary** (`sponsor`, `selfpromo`, `intro`, `outro`, `music_offtopic`, `filler`) and the idea of vote-weighted trust with locked records.
- **Must answer — hosting and cost, with real numbers.** R4 forbids server-side *audio processing and inference*; a metadata index is text and hashes. Rough sizing: a transcript is ~60 KB/hour raw, ~20 KB gzipped. 1M episodes ≈ 20 GB stored — trivial. The variable is egress. **Recommend Cloudflare R2 + Workers specifically because R2 has no egress fees**, which is the cost that would otherwise scale with our success. Set a hard monthly ceiling and decide the funding story (donations? the P19 ad network?) before launch, not after a viral week.
- **Must answer — "no user data" versus abuse resistance.** These are in real tension: reputation systems normally need durable identity, and we're refusing to have one. Options: rotating anonymous submission tokens with no cross-time linkage; proof-of-work on submission; agreement-based trust (k independent submissions must corroborate before a record is served) rather than user-based trust. **Recommend agreement-based trust** — it fits "no user data" exactly, because trust attaches to *content*, not to people. Accept that this is weaker than SponsorBlock's model and compensate client-side.
- **Must answer — client-side trust rules.** Server data is a hint, never an authority. A downloaded ad marker should still be sanity-checked locally (does the audio at that offset actually fingerprint-match? does the local classifier agree?) before we skip. The failure we must never ship is a poisoned record that skips real content on thousands of devices at once.
- **Must answer:** Submission policy — do we upload transcripts by default (with an opt-out) or on explicit opt-in? Default-on populates the index fast and makes the product good; default-off is the more defensible privacy posture. **Recommend default-on for *derived episode data*, which contains no user information, with a prominent one-time explainer and a genuine off switch** — and default-off for anything touching user behavior, of which there should be none anyway.
- **Must answer:** A fully-local mode for users who want zero network calls to us. It costs them speed and battery, and it should exist.
- **Depends on:** P25 (identity/variant model — the hard part), P10 (fingerprints), P15 (privacy), P3 (legal — transcript redistribution)
- **Produces:** API design, storage/hosting plan with a cost model and ceiling, trust and anti-abuse design, submission policy, data license.
- **Phase:** 2 (promoted from 3 — it's now on the critical path for the core experience, not a later community add-on) · **Risk:** **High**, and the highest-upside plan in the document.

#### P25 · Episode identity & DAI variant model
- **Decides:** The hardest data-modelling problem in the project: what a server record is *keyed on*, when every listener's copy of an episode can differ.
- **Must answer — identity.** What is the stable key? Candidates: hash of the feed URL, the RSS `<guid>`, Podcast Index's `feedId`/`episodeId`, the enclosure URL (**unstable — DAI URLs carry per-request tracking parameters, so it's unusable as an identity**). Likely answer: `sha256(normalized feed URL) + episode GUID`, with a fallback for feeds with missing or unstable GUIDs (which absolutely exist). Feed URLs also change over hosting migrations — do we need alias handling?
- **Must answer — the duration heuristic (your insight, developed).** Episode duration is a cheap, powerful DAI signal:
  - **Identical durations across submissions → almost certainly no dynamic insertion.** One canonical record; timestamps transfer directly between listeners with no alignment work at all. This is the easy, common case for indie and back-catalog shows, and it's a large fraction of listening.
  - **Differing durations → DAI is present.** Cluster submissions into **variants** by duration (with a tolerance for encoder jitter — a couple of seconds). Same-duration variants likely share the same ad-pod structure, though *not* necessarily the same creatives.
  - Store `(episodeKey, durationBucket) → variant record`. A client fetches by its own measured duration first, then falls back.
- **Must answer — the content-spine model, which is the elegant generalization.** Duration matching only handles variants we've seen before. The invariant that survives *all* DAI is the **content itself**: the host's actual episode, minus ad breaks. So store a **content spine** — the transcript and chapters of the non-ad content, with timestamps relative to the spine — plus, per variant, the ad break positions that splice into it. A client with a never-before-seen variant **aligns its local audio to the spine** (via transcript alignment or fingerprint anchors) and recovers chapters and content timings for free, needing only to locate the ad breaks locally. That turns an unseen variant from "full ASR from scratch" into a cheap alignment plus a short local detection pass. **Recommend building toward the spine model, with duration-bucketed variants as the v1 approximation** — it ships sooner and covers most listening.
- **Must answer:** Conflict resolution — when two clients submit different transcripts for the same key (different ASR models, different quality), which wins? Model version as a tiebreak? Do we store multiple and let clients pick by their own capability tier?
- **Depends on:** P10 (fingerprint anchors), P4 (feed metadata)
- **Produces:** Identity scheme, variant clustering rules, the spine schema, conflict-resolution policy, and a v1-vs-v2 cut line between duration buckets and full spine alignment.
- **Phase:** 2 · **Risk:** **High.** Get this wrong and the index either fills with unusable duplicates or serves timings that don't match anyone's audio.

#### P14 · Feedback & correction UX plan
- **Decides:** How the user tells us we got it wrong, and what that buys them.
- **Must answer:** The two gestures — "this was an ad, skip it" and "that wasn't an ad, put it back." Where do they live so they're available *in the moment* (lock screen? CarPlay? just in-app?). Does a correction take effect immediately for this episode (yes — local truth always wins over the model)? Does it propagate to other episodes of the same show via fingerprint (yes, that's the magic)? What's the opt-in prompt for sharing corrections upstream, and is the default on or off? (Recommend: local corrections always on, sharing opt-in with a clear one-time explainer.)
- **Depends on:** P1, P13
- **Produces:** Interaction spec + local-correction data flow.
- **Phase:** 3 · **Risk:** Low.

#### P15 · Privacy & data-handling plan
- **Decides:** How we make "it all stays on your phone" a verifiable claim rather than marketing.
- **Must answer — the index query is now the main privacy surface (D3).** Asking our server about a feed ID reveals what the user listens to, and a feed ID is a sharper signal than a YouTube video ID. Non-negotiables: **k-anonymity hash-prefix lookups** (borrowed from SponsorBlock's design), no IP logging, no request correlation, no cookies or device identifiers, and a genuine fully-local mode. Can we go further — batched or padded queries, prefetching a whole feed's records at subscribe time so per-episode plays generate no traffic at all? (That last one is elegant: subscribe-time bulk fetch means playback is silent on the network.)
- **Must answer:** What leaves the device, ever, in every code path (feed fetches, artwork, directory search queries, index queries and submissions, crash reports)? Threat model: could a crowd submission deanonymize a listener or reveal what they listen to? Analytics posture — recommend **none**, or strictly local-only with an in-app viewer. Crash reporting: opt-in only. Apple privacy manifest + nutrition labels. How we document this publicly (a plain-language privacy page, ideally with the relevant code paths open for inspection).
- **Depends on:** P13
- **Produces:** Data-flow inventory, threat model, privacy manifest, public-facing policy.
- **Phase:** 1 (write early — it constrains everything else) · **Risk:** Medium.

---

### Track E — Delivery

#### P16 · Model packaging & update plan
- **Decides:** How models get to phones and how they get replaced.
- **Must answer:** Bundled in the app vs On-Demand Resources vs first-launch download (drives App Store size, first-run experience, and how fast we can ship a model fix). Versioning and compatibility: when the ad model improves, do we recompute stored segments for existing episodes, and in what order? Can we push a model update without an app release (ODR: yes) and should we? Rollback path for a bad model. Storage budget for models + assets.
- **Depends on:** P7, P8, P11
- **Produces:** Distribution mechanism, versioning scheme, recompute policy.
- **Phase:** 3 · **Risk:** Medium.

#### P17 · Testing & QA plan
- **Decides:** How we keep it working.
- **Must answer:** Unit/integration coverage for the feed and player layers (malformed-feed corpus is a must). ML regression testing — the gold set from P9 runs in CI, with hard failure on content-preservation regressions. On-device performance benchmarks on a real device matrix (which physical phones do we need to own? Minimum: one Tier 1, one Tier 2, one Tier 3). Audio-playback edge cases: interruptions, CarPlay, AirPods, Bluetooth latency, lock screen, background transitions. Long-soak battery/thermal tests.
- **Depends on:** P9
- **Produces:** Test strategy, CI design, device matrix, hardware shopping list.
- **Phase:** 2 · **Risk:** Medium.

#### P18 · Release & beta plan
- **Decides:** How this reaches humans.
- **Must answer:** TestFlight cohorts and what we ask them to report. App Store listing, screenshots, and — carefully — how we describe ad-skipping in metadata (P3 input). Naming and branding. Staged rollout. Support channel with no support team. Success criteria for v1: what usage/quality numbers make us continue vs rethink, given we've chosen to collect almost no telemetry (so: qualitative feedback + opt-in reports).
- **Depends on:** P3, P15
- **Produces:** Release checklist, beta protocol, launch criteria.
- **Phase:** 4 · **Risk:** Low.

#### P19 · Monetization plan (deferred, but no longer directionless)
- **Decides:** How this eventually pays for itself without breaking the promise that got us users.
- **Direction (from R11):** free forever core; at scale, an **Overcast-style first-party podcast ad network**, or an additive paid feature. **Never** a paywall on ad-skipping.
- **Must answer — the awkward one, first:** we are an ad-skipping app that would sell ads. Overcast did precisely this and survived, so it is defensible, but it needs an answer before launch, not after: **does our own detector skip our own ads?** The only credible position is *yes, it does, by the same rules as everyone else's* — an exemption is the moment the product becomes a lie, and users would find it in a day. Which means our ad inventory has to be worth buying *despite* being skippable, so what is it actually — display/companion units in the app rather than injected audio? Sponsored placement in discovery? Decide before we sell anything.
- **Must also answer:** The CC BY-NC-SA collision (P13) — a first-party ad network makes us commercial, which is incompatible with ingesting SponsorBlock's data and possibly with contributing into a NC-licensed pool. Resolve the data-license question *now*, while the database is empty and relicensing is trivial, not after 100k submissions.
- **Must also answer:** Which alternatives stay viable (tip jar, paid cross-device sync, paid desktop app, paid transcript power-features) and what minimal seams v1 needs to keep them open — an unused account abstraction, an entitlement check. What we will not do: data sale, dark patterns, or anything that makes ad-skipping a hostage.
- **Depends on:** P13 (data license), P3 (legal)
- **Produces:** A memo with the ad-network position, the "we skip our own ads" policy stated publicly, the data-license decision, and the v1 seams.
- **Phase:** 4 for execution — but **the data-license decision is Phase 0/3 and blocks P13.**
- **Risk:** Medium. The trust risk is larger than the revenue risk.

---

### Track F — Beyond v1

#### P20 · Portability plan (Android, desktop)
- **Decides:** How much v1 pain we accept now to make platform 2 cheap later.
- **Must answer:** What is genuinely portable — the ad-classifier model (ONNX/TFLite export), the fingerprint format, the crowd wire protocol, the feed-parsing rules, the segment data model. What is not — SpeechAnalyzer (Apple-only, so Android needs whisper.cpp/ONNX ASR and a re-run of P7) and all UI. **Note D3 already solved the backend half of this problem:** our own Episode Index is platform-neutral by construction, so the CloudKit trap is gone and Android clients speak the same API on day one. It also means the index keeps accumulating value across platforms — an Android user's transcript serves an iOS user. Do we extract a shared core in Rust/C++ now, or accept a rewrite? (Recommend: **no shared core in v1** — it would slow the iOS build materially — but keep model artifacts, wire formats, and detection *logic* documented and framework-agnostic so the port is mechanical.) What's the trigger to start Android?
- **Depends on:** P7, P8, P13
- **Produces:** Portability rules for v1, plus a rough Android/desktop cost estimate.
- **Phase:** 4 · **Risk:** Medium — costs are paid now, benefits land much later. Be honest about the discount rate.

#### P21 · Transcript features & accessibility plan
- **Decides:** How we cash in on transcription beyond ad-skipping — the thing that makes the app worth using even when detection misses.
- **Must answer:** In-episode and cross-library transcript search (FTS5) — including **search across chapter titles and jump-to-chapter**, since R14 now guarantees chapters exist for every episode. Tap-a-word-to-seek. Shareable audio+text clips. Auto-generated episode summaries (Foundation Models on Tier 1 devices). Full VoiceOver/Dynamic Type support, and the fact that transcripts are themselves a major accessibility win for deaf and hard-of-hearing users — which argues for surfacing them prominently, not burying them.
- **Depends on:** P7, P5
- **Produces:** Feature spec + a v1/v2 cut line.
- **Phase:** 3 · **Risk:** Low, high user-value density.

---

## 6. Sequencing

Gates are deliberate. Do not start a phase until the previous gate is genuinely met.

| Phase | Name | Plans | Exit gate |
|---|---|---|---|
| **0** | Feasibility (2–3 wks) | S1–S4 spikes, P1, P2, P3, P22, P7(spike) | Measured ASR speed on real Tier 1/2/3 hardware, a defensible legal posture, **and a differentiation answer that survives contact with the shipping competitors**. Go/no-go on the whole product. |
| **1** | Skeleton (10–16 wks) | P4, P5, P7, P9(start), P15, P24 | A working podcast player with on-device transcripts. No ad detection yet. Corpus collection running. **Longer than the original 4–8 wk estimate: D5 (greenfield) plus R12 (Overcast parity) means we build the player ourselves, and that is the schedule.** Full parity is not required to exit Phase 1 — a solid core player is; the rest of the checklist lands across Phases 2–3 and is gated before launch. |
| **2** | Detection (6–10 wks) | P6, P8, P9, P10, P11, P12, P13, P17, P23, P25 | Ad detection hits ≥99% content-preservation and ≥85% recall on the gold set, chapters generate for every episode, all within the perf budget on Tier 3 hardware. |
| **3** | Community & polish | P14, P16, P21 | Correction loop closed, index populating from real usage, transcript features shipped. |
| **4** | Launch & beyond | P18, P19, P20 | **P4's parity checklist signed off in full** (this is a launch gate, not a nice-to-have — R12 is the wedge); public release; Android decision made. |

**Long-lead item:** P9 (data) gates P8, which gates most of Phase 2. Start collecting and labeling in Phase 1, not Phase 2.

---

## 7. Phase-0 spikes (do these before writing most of the plans above)

These are throwaway code, not architecture. Each answers one question that changes what the plans say.

- **S1 · ASR bake-off.** Transcribe the same 5 real podcast episodes (solo, two-host banter, heavy music bed, non-native accents, 90-min panel) with SpeechAnalyzer, WhisperKit (2–3 model sizes), and whisper.cpp, on a Tier 1, Tier 2, and Tier 3 phone. Measure RTF, WER, timestamp drift, peak memory, battery, thermal state. **This single spike determines whether the product is viable.**
- **S2 · Ad-detection ceiling.** Hand-label 20 episodes. Prompt a frontier LLM (off-device — this is research, not shipping) on the transcripts to find ads. Measure precision/recall. This establishes the *upper bound* a small on-device model is trying to approach. If even a big model struggles on host-reads, the taxonomy in P8 is wrong.
- **S3 · DAI diff.** Download the same 10 episodes twice, hours apart, from different networks. Diff the audio. Confirm that injected ads are actually localizable this way — if yes, P9 gets a nearly-free labeling pipeline for programmatic spots.
- **S5 · Reference-app teardown.** Clone `pocket-casts-ios`, `make external_contributor`, get it building and running on a device. Not to fork it (D5) — to have a working, steppable reference when P24 hits a CarPlay or audio-session problem. Half a week, and it pays back repeatedly.
- **S4 · Background reality check.** Build a toy app that does 45 minutes of sustained ANE inference under `BGProcessingTask` and during foreground playback. Find out what iOS actually lets us do, how often, and when it kills us. Cheap to build, and it's the risk most likely to be discovered too late.

---

## 8. Decisions

### Decided (2026-08-23)

- **D1 · The wedge is free.** Core app free forever, no paywall on ad-skipping, player at parity with Overcast. → R11, R12, §1
- **D2 · Monetization later, from scale.** First-party ad network (Overcast model) or an additive paid feature. Not a gate on the core. → P19
- **D3 (revised) · Build our own backend — the Episode Index.** Keyed on RSS feed + episode identity; stores transcripts, chapters, and ad start/stop times; **stores no user data whatsoever**. SponsorBlock is a **reference** for privacy and trust design, not a fork — our goals diverge too far (they store timestamps for a static video ID; we store derived episode structure across DAI variants). → R13, P13, P25
- **D4 · Open source is a trust signal, not the pitch.** Self-hosting is not a user-facing feature; MinusPod owns that niche and it's small.
- **D5 · Greenfield the iOS app. Do not fork `pocket-casts-ios`.** Use it as a **reference implementation** for iOS integration problems we'd otherwise solve badly — CarPlay, Apple Watch, Siri/Shortcuts, background download, `AVAudioSession` edge cases, lock-screen/`MPNowPlayingInfoCenter`, widgets. Rationale: forking would require replacing its Automattic API backbone (sync, discover, refresh via `pocketcasts-api` protobufs) and maintaining that divergence forever. We take the knowledge, not the code. → P4, P24

### Still open

1. **Minimum iOS version.** Recommending **iOS 26+** to get SpeechAnalyzer for free (no shipped model, no license questions, best ANE performance). Costs us pre-iPhone-11 hardware. Acceptable, given R9 names the last three years as the real target?
2. **Data license for the Episode Index.** Blocks P13, interacts with D2 (an ad network makes us commercial). Decide while the database is empty and relicensing is free. Now that we're not forking we're unconstrained — which means we actually have to choose.
3. **Skip default.** Auto-skip silently from install, or confirm-first until the user trusts it? My lean: **auto-skip with a persistent, undoable "skipped 62s" affordance.**
4. **Off-device models for training data only.** R4 binds *inference*. Acceptable to use a frontier model on a workstation to pre-label training corpora? My lean: **yes, large accelerator, no user data involved.**
5. **How much do we invest in transcript features (P21) for v1?**
6. **Does the Episode Index store full transcripts, or only chapters + ad timings?** Timings/chapters carry no copyright exposure; transcripts carry some, though the precedent and industry practice are favourable (P3). My lean: **ship transcripts, with a DMCA process and per-feed opt-out, but build storage as a separable layer** so the switch exists if counsel ever wants it flipped. Not a Phase-2 blocker.
7. **Default-on or opt-in for index submissions?** Default-on populates the index fast enough to make the product good; opt-in is the more defensible posture. My lean: **default-on for derived episode data (it contains nothing about the user), prominent one-time explainer, real off switch.**

---

## Appendix A — Prior art & open-source landscape (initial scan)

**Podcast clients**
- [Automattic/pocket-casts-ios](https://github.com/Automattic/pocket-casts-ios) — full production iOS client, MPL-2.0, ~21k commits, actively maintained. **Reference implementation only (D5), not a fork base** — it is a client for Automattic's `pocketcasts-api` backend (sync, discover, refresh over protobuf), which we have no right to use and would have to excise. Its value to us is CarPlay, Watch, Siri, background download, and `AVAudioSession` handling: read it, understand it, reimplement it (P3's reference-code rule, P24). MPL-2.0 permits commercial use; it grants no trademark rights.
- [Podverse](https://github.com/podverse/podverse-rn) — React Native, AGPLv3. **License makes it unusable as a code source for us**; still useful as a Podcasting 2.0 reference.
- AntennaPod (Android, GPLv3) — best-in-class feed-parsing robustness; study behavior, don't copy code.

**Transcription**
- **Apple SpeechAnalyzer / SpeechTranscriber** (iOS 26+) — on-device, ANE, system-managed language assets, long-form oriented, reportedly ~2× faster than Whisper large-v3-turbo. Zero shipping cost. Presumed default.
- **WhisperKit** (Argmax) — Swift/Core ML Whisper with word timestamps, streaming, VAD, ANE-optimized. Strongest fallback; also gives us model-size tiering for old devices.
- **whisper.cpp** — most portable (matters for P20), least Apple-optimized.
- Published transcripts via the `podcast:transcript` RSS tag — free and perfect where available. Always check first.

**Crowd-sourcing prior art — and the SponsorBlock question**

SponsorBlock itself **does not support podcasts**. It is YouTube-only; its database is keyed to YouTube video IDs, so a podcast has data only if it also exists as a YouTube video. Three adjacent efforts exist:

- [Spot SponsorBlock](https://spotsponsorblock.org/) — open-source browser extension, crowd-sourced sponsor segments for **Spotify** podcasts, riding the SponsorBlock API with a privacy-preserving query scheme and a fully public database. Closest thing to "SponsorBlock for podcasts" that actually exists. Browser/Spotify-only, timestamp-keyed.
- [ericmedina024/podcast-sponsor-block](https://github.com/ericmedina024/podcast-sponsor-block) — generates an RSS feed from a YouTube podcast playlist with SponsorBlock segments cut out. Only works for shows that publish to YouTube.
- [AntennaPod #4159](https://github.com/AntennaPod/AntennaPod/issues/4159) — long-running request for audio SponsorBlock. Still open; worth reading for the design objections raised there.

**No crowd-sourced ad database keyed to RSS podcast audio appears to exist.** That is the gap — and R8 explains why nobody has filled it: with dynamic ad insertion, timestamps aren't shareable. The creative-fingerprint approach (P10/P13) is our answer, and it's the genuinely novel piece of this product.

**Ad detection prior art**
- [MinusPod](https://github.com/timothymiller/MinusPod) — **open source**, self-hosted proxy: Whisper transcription → LLM ad detection → FFmpeg cut → clean RSS, plus **Chromaprint fingerprinting** to catch DAI repeats and a correction loop that builds cross-episode ad signatures. Architecturally the closest precedent to this PRD (server-side rather than on-device, and it modifies the audio — which P3 tells us we should not). Study it closely; its ad-signature scheme is directly relevant to P10.
- ZeroAds — commercial, server-side, two-pass classifier, claims ~97–98% of ad time caught. Quality benchmark to beat.
- `heidonomm/AdDetection` — transcript-based ad detection research code.
- Audio Spectrogram Transformer fine-tuning experiments for podcast ads — reference for the audio-domain model in P8.
- Adblock Radio — radio ad detection via audio fingerprinting + neural nets; the fingerprinting approach transfers.

**Shipping iOS competitors (as of Aug 2026 — this space filled in fast)**
- **[Skipper](https://apps.apple.com/us/app/skipper-auto-skip-podcast-ads/id6757127240)** — the closest match to this PRD, and it is already live. On-device detection and extraction, explicitly no cloud processing and no login; synced live transcripts; user reporting of false positives/misses; voice boost, silence skip, variable speed; "Sponsor Cards" surfacing brand info and promo codes. Free with a $9.99 IAP for unlimited podcasts. v1.0 Jan 2026, actively updated (v1.5.7 Jul 2026). **Read this as validation of the thesis and as the bar to clear.**
- [PodSkip](https://podskip.app/) — on-device AI ad detection, real-time (no pre-analysis wait), free with paid auto-skip/offline. iOS TestFlight + macOS, Android in development.
- Herd — AI detection of host-read, dynamically-inserted, and external ads.
- Podgy, PurerPodcasts — same category, real-time detection.

Notably, **none of them advertises a crowd-sourced ad database.** Everyone is doing per-device detection in isolation. If the fingerprint-sharing layer works, it is the one thing on our list nobody else is currently doing — and it compounds with users in a way a pure local model cannot.

**SponsorBlock — design reference (not a fork; see D3)**
*We build our own backend (D3) — our goals diverge: they key timestamps to an immutable video ID, we key rich derived structure to an episode identity that varies per listener. What follows is what's worth stealing conceptually.*
- [ajayyy/SponsorBlockServer](https://github.com/ajayyy/SponsorBlockServer) — **AGPL-3.0-only**. Node + Postgres. Public DB dumps at sponsor.ajay.app/database. Read it for trust, moderation, and submission-flow design.
- **Database is CC BY-NC-SA 4.0** — *non-commercial*. Collides with a first-party ad network if we ingest it. Ajay grants commercial permission case-by-case. → start a clean DB (P13/P19).
- **`service` parameter** on the API (defaults to `YouTube`) is the official extension point for non-YouTube verticals — and **Spot SponsorBlock's Spotify podcast vertical runs on Ajay's own server through it.** Precedent that upstream absorbs new verticals.
- **k-anonymity lookup:** client sends a 4–32 char SHA-256 hash prefix of the ID instead of the ID; server never learns the exact lookup. Maps directly onto creative-fingerprint lookup and gives us most of P15's privacy story for free.
- **Categories** already defined upstream: `sponsor`, `selfpromo`, `interaction`, `intro`, `outro`, `preview`, `music_offtopic`, `filler`; `actionType` of skip / mute / poi. Reuse verbatim in P8's taxonomy.
- [hanydd/BilibiliSponsorBlock](https://github.com/hanydd/BilibiliSponsorBlock) — a working platform fork. Read its diff to size ours.
- [TeamPiped/sponsorblock-mirror](https://github.com/TeamPiped/sponsorblock-mirror) — third-party server reimplementation in Rust; useful for understanding the API contract.

**Directory / metadata**
- **Podcast Index** — free, open, ~4M feeds, cross-platform, community-run. Recommended primary.
- iTunes Search API — free, no auth, Apple catalog only. Useful secondary/fallback.

**On-device LLM**
- Apple **Foundation Models** framework (~3B, iOS 26+) — but **only on A17 Pro / iPhone 15 Pro and later**. Roughly half our 3-year target fleet can't run it. Quality upgrade, never baseline.

*Every item here needs license and maintenance-health verification in P2/P3 before we depend on it.*

## Appendix B — Working device tiers (to be confirmed by S1)

| Tier | Hardware | Capabilities | Target: 60-min episode |
|---|---|---|---|
| 1 | A17 Pro+ (15 Pro, 16/17 family) | SpeechAnalyzer + Foundation Models LLM verification | ≤5 min |
| 2 | A16/A18 non-Pro (15, 14 Pro, 16e) | SpeechAnalyzer + Core ML classifier; no LLM | ≤8 min |
| 3 | A13–A15 (11 → 14, SE2/SE3) | Smaller ASR tier + Core ML classifier | ≤20 min |
| 4 | Pre-iOS-26 / unsupported | Crowd data + heuristics only, or no detection | n/a |

Battery budget: <8% for a full 60-min episode, all tiers. No sustained thermal throttling.

## Appendix C — Glossary

- **DAI** — Dynamic Ad Insertion. Ads stitched into the audio at download time, so timestamps differ per listener and per download.
- **Host-read** — Sponsorship read by the host in their own voice, baked into the episode. Hardest case: no acoustic seam.
- **Creative** — A specific ad recording. The unit of identity for crowd-sourced data.
- **Content-preservation rate** — Fraction of non-ad audio never skipped. Our primary quality metric.
- **RTF** — Real-time factor. 10× RTF = a 60-minute episode processes in 6 minutes.
- **Tier** — Device capability class (Appendix B).
