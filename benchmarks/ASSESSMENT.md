# On-device podcast transcription + ad detection: feasibility benchmark

**Date:** 2026-08-24 (updated same day after Apple Intelligence was enabled and a physical device became available)
**Mac host:** MacBookPro18,1 — Apple M1 Pro (8P + 2E cores), 16 GB RAM, macOS 26.3 (25D125), Xcode 26.6, Swift 6.3.3
**Phone:** iPhone 15 Pro Max (iPhone16,2), iOS 26.6, 6 cores, Apple Intelligence enabled
**Question:** is Apple's on-device stack good enough to build a podcast app that transcribes episodes and detects ads entirely on device?

> **What changed in this revision.** The first version of this report was written
> while Apple Intelligence was disabled, so every chapter/ad number was missing and
> every phone number was extrapolated. Both gaps are now closed with real
> measurements. Sections marked **[MEASURED]** were previously estimates.
> Nothing that was previously measured has changed.

---

## Verdict in one paragraph

**Transcription: yes, comfortably — confirmed on the phone.** `SpeechAnalyzer` +
`SpeechTranscriber` transcribed 3 h 19 m of real podcast audio on the Mac at ~50x
real time, and an 83-minute episode on an iPhone 15 Pro Max at **39.5x sustained**
over 10.5 minutes of continuous load with **no thermal decay whatsoever** and 13 MB
of app memory. Word-level timestamps do not drift. My previous 1.5–2.5x Mac→phone
derate was **wrong**: the phone is essentially as fast as the M1 Pro.

**Ad detection with the on-device LLM: it works mechanically and fails on quality.**
All 189 chunk-passes completed with **zero** guardrail refusals and zero errors. But
the model over-detects catastrophically: it flags editorial discussion of Apple,
Instagram and YouTube on a tech podcast as `hostReadSponsor` at confidence 100.
Against hand-verified ground truth it scores **precision 0.22** and — on the metric
we said matters most — a **content-preservation rate of 0.771, meaning 41 minutes of
real content out of 3 h 19 m would have been wrongly skipped.** Confidence is
useless as a filter: **all 107 predictions came back at exactly 100.**

**The model-free lexical detector beats it outright.** Pattern matching on ad
*structure* achieves **precision 1.000, content-preservation 1.0000 — zero seconds
of real content wrongly skipped** — while removing 71% of ad audio, in 31 ms per
episode with no model, no Apple Intelligence, and no battery cost. Under
leave-one-episode-out cross-validation it holds at **1.0000 preservation / 71.3%
removal**. **This supports plan decision D10, but with a sharp amendment: the LLM is
not usable as a refinement layer in its current form** — ORing it with patterns
destroys the perfect preservation, and ANDing it *lowers* ad removal from 71% to
41%. Ship patterns; treat the LLM as unproven.

**Speed is not the constraint.** A 60-minute episode needs ~91 s to transcribe on
the phone; patterns add 31 ms. Even the full LLM ads pass fits in 3.3 minutes,
inside the 5-minute budget. The blocker is accuracy, not latency.

---

## 1. Apple Intelligence: now enabled, and a booby trap worth knowing about

`SystemLanguageModel.default.availability` is now `.available` on both the Mac and
the phone, `contextSize` 4096 on both.

### The `isAd` trap [MEASURED]

While waiting for the weights to finish downloading, guided generation failed
**100% of the time** with `guardrailViolation("Response may contain sensitive or
unsafe content")` — including on the input `"Hello."` — while **plain-text
generation worked perfectly**. That looked like a content guardrail. It was not.

A factorial isolation (5 reps per cell, identical prompt and instructions) found a
single cause:

| Schema | Result |
|---|---:|
| `{ isAd: Bool }` | **0/5 ok** |
| `{ isAd: Bool, brand: String }` | **0/5 ok** |
| `{ brand: String, isAd: Bool }` | **0/5 ok** |
| `{ a: Bool, b: String }` | 5/5 ok |
| `{ b: String, a: Bool }` | 5/5 ok |
| `{ isAdvertisement: Bool }` | 5/5 ok |
| `{ adFlag: Bool }` | 5/5 ok |
| `{ isPromotional: Bool }` | 5/5 ok |
| `{ brand: String }` / `{ advertiser: String }` / `{ sponsor: String }` | 5/5 ok |

**The property name `isAd` alone deterministically trips the guardrail.** Renaming
it to `isAdvertisement` fixes it. Every other name tested works, including `brand`
and `advertiser`.

This is a nasty failure mode for a shipping app: an innocuous field name produces a
100% failure rate reported as a *safety* error, which sends you hunting for
offending content that does not exist. The benchmark's real schemas never used
`isAd`, so production results are unaffected — only my throwaway probe struct was.

**Product action:** treat `guardrailViolation` as ambiguous. Before shipping any
`@Generable` schema, smoke-test it on benign input; if it fails 100%, rename the
fields before investigating content.

### The simulator remains a stub

Unchanged from the first report and still worth stating: the iOS Simulator reports
`availability == .available` and then fails **every** generation, including neutral
text under permissive guardrails. Real weights only exist on real hardware (and on
a Mac with Apple Intelligence actually enabled). Its `tokenCount(for:)` *is* real,
which is what the chunk calibration in §5 used.

## 2. Sample data

All four are the newest episode as of 2026-08-24, fetched from the show's RSS feed (feed URLs discovered via the iTunes Search API). Audio is gitignored; `data/episodes.json` holds the full metadata.

| Show | Episode | Published | Duration | Size | Codec |
|---|---|---|---:|---:|---|
| The Indicator from Planet Money | Could politics put your city's funding at risk? | 2026-08-24 | 620 s (10:20) | 9.9 MB | mp3 128 kbps 44.1 kHz stereo |
| The Economics of Everyday Things | 68. Zoo Animals | 2026-08-24 | 1421 s (23:41) | 22.7 MB | mp3 128 kbps 44.1 kHz stereo |
| P1 with Matt and Tommy | Dutch GP Race Review | 2026-08-23 | 4975 s (82:55) | 79.6 MB | mp3 128 kbps 44.1 kHz stereo |
| Waveform: The MKBHD Podcast | YouTube Views Feel Fake Now | 2026-08-21 | 4920 s (82:00) | 118.1 MB | mp3 192 kbps 44.1 kHz stereo |

Total: **3 h 18 m 56 s**.

---

## 3. Transcription results

### Configuration — and why it is iPhone-realistic

Every Speech API used is declared `@available(macOS 26.0, iOS 26.0, ...)`; there is **no macOS-only surface in this path**. The transcriber is constructed explicitly rather than from a preset:

```swift
SpeechTranscriber(locale: en_US,
                  transcriptionOptions: [],
                  reportingOptions: [],                       // final results only
                  attributeOptions: [.audioTimeRange, .transcriptionConfidence])
```

`SpeechAnalyzer.bestAvailableAudioFormat` asks for **16 kHz mono Float32** — identical on both platforms. `modelRetention: .whileInUse` is the conservative setting (the model is released when idle rather than held for the process lifetime), which is what a phone app should do.

**Deviations from a true iPhone run, stated explicitly:**

| Deviation | Effect on the numbers |
|---|---|
| Ran on M1 Pro, not A19 Pro | M1 Pro has far more sustained thermal headroom and 16 GB RAM. See §7. |
| MP3 → 16 kHz mono WAV done by ffmpeg **outside** the timed region | Decode cost is excluded from RTF. Measured separately at **< 0.1 s** per episode when cached; a cold ffmpeg decode of the 83-min episode is ~2 s. An iOS app would use `AVAudioConverter` at similar cost. This inflates RTF by roughly 2%. |
| `en_US` assets were **already installed** system-wide | Cold-download cost was measured separately using an uninstalled locale — see below. |
| Mains power, `thermalState == nominal` throughout | A phone on battery under load will throttle. |

### Headline numbers

| Episode | Audio | Processing | **RTF** | Our process peak | **Daemon peak RSS** | Daemon CPU | Cores | Thermal |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| indicator | 620.4 s | 11.85 s | **52.3x** | 8.8 MB | 142.7 MB | 14.0 s | 1.19 | nominal |
| everyday-things | 1421.0 s | 25.50 s | **55.7x** | 9.1 MB | 165.7 MB | 30.2 s | 1.19 | nominal |
| p1-matt-tommy | 4974.9 s | 99.91 s | **49.8x** | 10.1 MB | 182.3 MB | 115.9 s | 1.16 | nominal |
| waveform | 4920.0 s | 94.48 s | **52.1x** | 10.2 MB | 181.4 MB | 111.0 s | 1.18 | nominal |

**RTF is flat across formats and lengths** (49.8x–55.7x). A 10-minute news brief and an 83-minute panel show cost the same per second of audio. Memory grows only mildly with episode length (143 → 182 MB).

> **Measurement correction worth recording.** Transcription runs **out of process**, in
> `Speech.framework/XPCServices/localspeechrecognition.xpc`. Measuring our own process
> reports **~10 MB** and **~0.4 s of CPU** — both meaningless. The real figures come from
> sampling the daemon. Two bugs were found and fixed while building this harness:
> (1) the PCM cache was keyed on the source filename, and since every show's enclosure is
> named `episode.mp3`, all four runs silently re-used the *indicator* audio and produced
> four identical transcripts; (2) `proc_taskinfo` reports CPU in mach time units, not
> nanoseconds, which understated CPU by ~42x on Apple Silicon. Numbers above are post-fix.

### Asset catalog cost

`en_US` was already installed (all nine English locales ship installed on this machine — they back system dictation), so the "download" was a 0.38 s activation. To get a **real cold-download number** the benchmark installed an uninstalled locale, `de_DE`:

| Measurement | Value |
|---|---|
| Cold download + install of `de_DE` | **5.36 s** (fast connection) |
| `AssetInventory.reserve(locale:)` | 0.0005 s |
| `AssetInventory.maximumReservedLocales` | **5** |
| On-disk: English ASR model (covers all 9 en locales) | **139 MB** |
| On-disk: German ASR model | 85 MB |
| On-disk: language-identification model | 16 MB |

Product implications: the English model is **~139 MB, one-time**, and on a phone whose system language is English it is almost certainly already present. Only **5 locales may be reserved at once**, which is a real constraint if the app ever wants to support many languages simultaneously. `AssetInventory.status(forModules:)` reports `.supported` until the locale is reserved and only then `.installed` — reserve first, or you get `assetLocaleNotAllocated`.

### Timestamp accuracy — verified against audio

Timestamps are the whole product, so they were checked objectively rather than assumed. For each of the 26 ground-truth ad boundaries, an 8-second clip was cut from the **original MP3** at the timestamp the transcript claims, transcribed **independently**, and compared word-for-word with what the full-episode transcript says at that time. If timestamps had drifted, the clip would contain different words.

```
26/26 boundaries matched (similarity >= 0.75)
mean similarity = 0.964
```

Every boundary matched, including `t = 4938.4 s` and `t = 4909.4 s` inside 82–83-minute episodes. **There is no measurable timestamp drift over long episodes.** Word-level coverage is complete: 1768 / 3724 / 14586 / 15239 words, **100% carrying both an `audioTimeRange` and a `transcriptionConfidence`**.

One artifact: the **first word of each segment inherits the segment's start time**, so it can appear to span several seconds (e.g. `" This"` timed 2.64 → 6.72 s across a music bed). Mid-segment words are tight. Use segment starts, or the second word, for a precise cue-in point.

### Subjective accuracy: excellent prose, poor proper nouns

General speech is near-publishable — correct punctuation, casing, sentence breaks. Named entities are not. A 26-entity audit against independently-known truth (host names from the RSS feeds, F1 driver names, major brands) counting every occurrence:

| Category | Correct occurrences | Wrong occurrences |
|---|---:|---:|
| Overall named-entity tokens | 84 | 59 |
| **Token accuracy** | **58.7%** | |
| Entities *always* correct | 9 / 26 | |
| Entities **never** correct | 9 / 26 | |

Representative errors:

| Truth | Transcribed as | Kind |
|---|---|---|
| Odoo | "Odu" / "ODU" (8x) | sponsor brand |
| Hims / Wegovy | "Hymns" (8x) / "where Govi", "Wagovi" | sponsor brand |
| Indeed.com | "ND.com", "in d.com" | sponsor URL |
| Kate Spade | "Kate Spay" | sponsor brand |
| Ameritrade | "a Meritrade" | sponsor brand |
| Marques (Brownlee) | "Marquez" (13x vs 1x correct) | host name |
| Zandvoort | "Zanvort" (5x) | F1 circuit |
| Wailin Wong | "Waylon Wong" | host name |
| Kate Concannon | "Kicking Cannon" | producer name |
| "hundreds of billions" | "100s of 1000000000s" | number formatting |
| "24/7" | "247" | number formatting |
| "3.3 million employers" | "3.30000 employers" | number formatting |

**Numbers were wrong in every case checked (0/3).** The transcriber aggressively converts spoken numbers to digits and mangles them.

Two product consequences:

1. **Do not build ad detection on brand-name recognition.** The brands are exactly what gets mangled. The *structure* of an ad survives perfectly: `"This message comes from ..."`, `"Support for this podcast comes from ..."`, `"... dot com slash ..."`, `"Terms and conditions apply"`. Those are intact in all four transcripts and are a far more reliable signal.
2. **Do not show raw transcripts as a headline feature**, and do not use them for search over guest/brand names without correction. `AnalysisContext.contextualStrings` accepts a vocabulary hint and is the obvious lever — feeding it the episode title, show name, and sponsor list from the RSS feed is an untested but cheap experiment.

Confidence tracks difficulty usefully: mean per-word confidence is 0.942 on the clean studio news show and 0.873 on the four-person Waveform panel, where 6.6% of words fall below 0.5.

### Interruptibility and resume — verified

`transcribe` checkpoints finalized segments to a JSONL file plus a state file, and handles SIGINT by finishing in-flight buffers and flushing. Tested by interrupting the 82-minute Waveform episode mid-run and resuming:

```
run1: SIGINT at 12 s -> exit 130, checkpoint at 519.54 s, 164 segments, no final .json
run2: RESUME waveform from 519.5s (resume #1) -> DONE, 1326 segments
```

Seam quality: the resumed transcript is **contiguous at the join, with no gap and no duplication**, and matches the uninterrupted run with **0.979 word-sequence similarity** across the whole episode (residual differences are ordinary segmentation jitter that also varies run to run). Resume works by seeking the input file and setting `AnalyzerInput.bufferStartTime` so timestamps stay absolute.

---

## 4. Chapters and ad detection — what was built

The tool (`analyze/`) ran to completion over all four episodes in both modes:
**189/189 chunk-passes succeeded, zero errors.** Design decisions worth carrying
into the product:

### Line IDs, not timestamps

The model is **never** asked to emit a timestamp. Each transcript line is presented as `L42: <text>` and the schema asks for `startLine` / `endLine` integers. We map ID → timestamp ourselves from the transcript.

This makes timestamp hallucination *structurally impossible*. A small model asked to copy `"00:14:32"` can silently corrupt it and there is no way to detect the error; a line ID either exists in the chunk we just sent or it does not, and we validate it. The worst failure becomes "picked the wrong line" — a few seconds — instead of a fabricated time.

### Guided generation

Uses `@Generable` / `@Guide` structured output, including a `@Generable enum AdCategory` for the four required categories. Notes from building it:

- `@Guide` **cannot annotate enum cases** — `error: '@Guide' can only be used with a stored property`. Per-category descriptions had to move into the prompt instructions.
- `@Generable` on a `String`-raw-value enum works fine.
- Schemas cost real context: measured at **318 tokens (ads)**, **190 (chapters)**, **463 (combined)**.

### Chunking strategy

- Accumulate whole segments up to a **3500-character body budget**; segments are never split, so a line ID always maps to exactly one segment.
- Replay the previous chunk's tail as **1200 characters of read-only context**, marked `--- earlier context (already processed, do not report) ---`, so an ad straddling a boundary is fully visible in at least one chunk.
- Line IDs are **global transcript indices**, so the stitcher never translates coordinates.
- Merge: ad spans that overlap or sit within 1 line of each other are unioned; chapters closer than 45 s are de-duplicated.

Density: **0.317 chunks per audio-minute** ⇒ a 60-minute episode needs **~19 chunks per pass**.

### Documented failure modes

1. An ad longer than one chunk body is reported as two adjacent spans — repaired by the union merge.
2. The overlap region is judged twice, so the same ad can be reported by two chunks — removed by the merge, plus spans lying *entirely* in replayed context are dropped.
3. An ad longer than body + overlap can be seen only as "middle of an ad", with neither edge visible. The model will likely under-call it. The longest real block in this sample is **241 s (p1 mid-roll)** against a ~190 s chunk, so **this case occurs in real data**.
4. The model can return a line ID outside the chunk it was shown; we clamp to the chunk and record a violation rather than trusting it.
5. Each chunk uses a **fresh `LanguageModelSession`** — a 4096-token window cannot carry a conversation across 19 calls. So the model has no memory of what it saw earlier, and cannot use "we already had a Shopify ad" as evidence.

### The chunk/stitch math is verified, independent of the model

The harness was validated independently of the model with an **oracle self-test**
(written when the model was still unavailable, and still the cleanest way to
separate pipeline bugs from model quality): replace the model with a perfect oracle that reports exactly the ground-truth ad lines *visible in each chunk*, then run those reports through the real `Stitcher`.

```
SELFTEST indicator:       PASS — 2/2 ads exact, 1 span split across chunks, maxErr 0.000s
SELFTEST everyday-things: PASS — 3/3 ads exact, 2 spans split across chunks, maxErr 0.000s
SELFTEST p1-matt-tommy:   PASS — 4/4 ads exact, 4 spans split across chunks, maxErr 0.000s
SELFTEST waveform:        PASS — 4/4 ads exact, 1 span split across chunks, maxErr 0.000s
```

All **13/13** ad blocks reconstructed with **exactly** the right line range and **zero** timestamp error, including **8 spans that were split across chunk boundaries and correctly rejoined**. So if the model identifies an ad correctly, the pipeline will report its boundary correctly. The remaining uncertainty is purely model quality.

This self-test also earned its keep by catching **two errors in the hand-built ground truth** — a line's *end* time recorded as its *start* (6.5 s and 3.0 s off). Ground-truth timestamps are now derived from line IDs rather than hand-copied.

### Separate vs combined passes [MEASURED]

Both were run over all four episodes. Measured context cost:

| Pass | Instructions | Schema | Input tokens (min/mean/max) | Headroom at max |
|---|---:|---:|---:|---:|
| ads | 259 | 318 | 1126 / 1920 / **2404** | 1692 |
| chapters | 77 | 190 | 816 / 1610 / **2094** | 2002 |
| combined | 230 | 463 | 1242 / 2036 / **2520** | 1576 |

Measured outcome — **separate wins on every axis that matters**:

| | ads (separate) | combined |
|---|---:|---:|
| Content-preservation rate | **0.771** | 0.712 |
| Content wrongly skipped | **2448 s** | 3081 s |
| Precision (second-level) | **0.221** | 0.200 |
| Recall (second-level) | 0.551 | **0.612** |
| False-alarm blocks | **84** | 103 |
| Mean boundary start error | **9.0 s** | 17.2 s |
| Mean boundary end error | **21.6 s** | 31.0 s |
| Mean latency per chunk | **5.7 s** | 8.7 s |

Combined trades a little more recall for materially worse precision, worse
boundaries, and ~50% more latency. It also produces noticeably worse chapters
(§8). The likely reason is the one predicted a priori: **ads are a local lexical
judgement and chapters are a global discourse judgement**, and forcing both out of
one 4k-token window makes the model split its attention and pad both outputs. The
combined schema also costs 463 tokens versus 318, and its longer output is what
drives the extra latency.

**Answer to the product question: chapters and ads are two problems, not one.**
Run them as separate passes, or — given §7 — do not run the ad pass at all.

## 5. Chunk sizing was calibrated against the real tokenizer

The context window is **4096 tokens** (confirmed via `SystemLanguageModel.contextSize`, on both host and simulator).

The simulator's `tokenCount(for:)` is genuine, so all 189 generated prompts were measured rather than estimated. This immediately invalidated the usual rule of thumb:

- A `chars / 4` estimate predicted ~1950 max input tokens.
- **Reality was 3341** — the estimate was ~40% low.
- Measured **chars per token: 3.12 worst case, 3.88 mean**. Transcript text tokenizes worse than ordinary prose because of the `L123: ` prefixes, brand names and URLs.

At the original 6000-character body budget, the combined pass peaked at **3341 / 4096** input tokens, leaving only 755 tokens for output — not enough for 6 chapters plus 6 ads. The budget was cut to **3500 characters**, bringing worst-case input to **2520 tokens** with **1576 tokens** of headroom.

**Anyone sizing chunks against this model by estimating tokens from characters will overflow the window.** Measure with `tokenCount`.

---

## 6. Ground truth

Hand-built by reading all four transcripts end to end and locating every advertising block by line ID; timestamps then derived programmatically from those line IDs. Stored in `ground_truth/ads.json`.

| Episode | Ad blocks | Ad seconds | Share of episode |
|---|---:|---:|---:|
| indicator | 2 | 115.5 s | 18.6% |
| everyday-things | 3 | 310.8 s | 21.9% |
| p1-matt-tommy | 4 | 503.0 s | 10.1% |
| waveform | 4 | 323.6 s | 6.6% |
| **Total** | **13** | **1252.9 s** | **10.5%** |

Conventions: show credits are **not** ads; 2–8 s network idents ("P1 is a Stak production") are **not** ads; PSAs occupying an ad slot (Monterey Bay Aquarium, Team California) **are**, since a skip feature should treat them identically.

Structural observations that matter more than the model choice:

- **Ads always arrive in blocks**, never as isolated spots — 2 to 5 back-to-back spots per break. The product only needs to find ~4 boundaries per episode, not 13 individual ads. That is a much easier problem than per-spot classification.
- **Ad load varies 3x by format** (6.6% Waveform → 21.9% Economics of Everyday Things). The narrative and daily-news shows are far more ad-dense than the long chatty shows.
- **Three of four episodes open with a pre-roll at t=0**, and three of four close with a post-roll running to the last second. Blind "skip the first 60 s / last 60 s" heuristics would score surprisingly well and are a sensible fallback.
- The **Waveform Shopify read is genuinely host-voiced** and flows straight out of conversation — the hardest case in the sample. The **Economics of Everyday Things** mid-roll is branded to the show but announcer-read.

### Results against ground truth [MEASURED]

Scored at 0.1 s resolution over all four episodes (`scripts/score.py`).
`contentPreservationRate = 1 - (seconds of real content wrongly marked as ad) /
(total non-ad seconds)` — the fraction of real content a listener still hears.

| Detector | Precision | Recall | **Content preservation** | Content lost | Ad removed | Blocks found | False-alarm blocks |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Lexical patterns** | **1.000** | 0.713 | **1.0000** | **0.0 s** | 71.3% | 8/13 | **0** |
| LLM ads pass | 0.221 | 0.551 | 0.7708 | **2447.9 s** | 55.1% | 7/13 | 84 |
| LLM combined pass | 0.200 | 0.612 | 0.7115 | **3081.3 s** | 61.2% | 10/13 | 103 |
| Lexical OR LLM | 0.304 | 0.852 | 0.7708 | 2447.9 s | 85.2% | 11/13 | 84 |
| Lexical AND LLM | **1.000** | 0.411 | **1.0000** | **0.0 s** | 41.1% | 4/13 | **0** |

Per-episode content preservation for the LLM ads pass shows where it breaks:

| Episode | Content preservation | Content lost | False-alarm blocks |
|---|---:|---:|---:|
| indicator (news, 10 min) | 0.888 | 56.7 s | 2 |
| everyday-things (narrative, 24 min) | 0.925 | 82.9 s | 5 |
| p1-matt-tommy (F1 chat, 83 min) | 0.749 | **1123.4 s** | 35 |
| waveform (tech panel, 82 min) | 0.742 | **1184.9 s** | 42 |

**The long conversational shows are where it collapses** — exactly the formats
where an ad-skip feature is most valuable.

#### Why the LLM over-detects

It cannot separate *talking about a company* from *being paid by a company*. Real
false positives, all at confidence 100, all labelled `hostReadSponsor`:

- **waveform 211–258 s** — hosts discussing their own AirPods Pro 3 purchase.
- **waveform 427–461 s** — hosts criticising the new Instagram logo.
- **waveform 900–990 s** — commentary on big tech admitting competition.
- **waveform 1602–1672 s** — hosts reacting to a Supreme product drop, tagged `selfPromo`.
- **waveform 531–568 s** — a bit where a host *uninstalls* Instagram live on air.

The prompt explicitly said *"Editorial discussion of a company is NOT an
advertisement"* and *"When you are unsure, do not report it: wrongly skipping real
content is much worse than missing an ad."* **The 3 B model did not follow either
instruction.** A tech or sport podcast that names brands constantly is close to a
worst case.

#### Confidence is not usable [MEASURED]

**All 107 ad predictions returned `confidence == 100`.** There is no distribution to
threshold, which is why the `conf>=50` and `conf>=80` rows in `scores.json` are
byte-identical to the unfiltered row. The plan to "skip only high-confidence spans"
**does not work** — the model is uniformly, wrongly certain.

#### Line-ID discipline [MEASURED]

The line-ID design (§4) held up. Across 189 chunk-passes the stitcher recorded:

- **269 `entirelyInContext`** — benign and expected: spans lying wholly in replayed
  overlap that the previous chunk already judged.
- **28 `outOfRange`** — the model returned a line ID outside the chunk it was shown,
  in ~15% of chunk-passes. All were clamped rather than trusted.

Had we asked for raw timestamps instead of line IDs, those 28 would have been
silent, unverifiable corruption. The design choice paid for itself.

#### Boundary error

For matched blocks: lexical mean |start error| **9.9 s**, |end error| **4.2 s**;
LLM ads **9.0 s** / **21.6 s**. Given median segment length 2.6–5.2 s, the lexical
detector is within ~2–3 segments. Both tend to start slightly late and the LLM ends
much too late, which is precisely the over-extension that costs content.

## 7. The lexical baseline [MEASURED]

`scripts/lexical_detector.py`. No model, no Apple Intelligence, no network. It uses
only the ad *structure* that survives ASR intact (§3 established that brand names do
not, but openers, URLs and legal boilerplate do):

- **OPENER** — `this message comes from`, `support for this show comes from`,
  `this episode is sponsored by / brought to you by`, `paid for by`
- **CTA** — a spoken URL (`dot com slash`, `example.com`), `terms and conditions
  apply`, `promo code`, `percent off`, `free trial`, `taxes and fees extra`,
  `download the app`, `learn more at`

Blocks are seeded at an OPENER, grown while evidence appears within 16 segments,
merged across gaps of ≤3 segments, and dropped under 8 s.

**Cost: 31 ms per 83-minute episode** (Python; a Swift port would be far faster).
Compare ~91 s for transcription and ~105 s for the LLM pass.

### Held-out validation

The regexes were written by reading these four episodes, so scoring on the same four
is optimistic. `scripts/loo_lexical.py` sweeps the three numeric parameters on three
episodes and evaluates on the withheld fourth, rotating:

| Held-out episode | Content preservation | Ad removed | Blocks | False alarms |
|---|---:|---:|---:|---:|
| indicator | 1.0000 | 100.0% | 2/2 | 0 |
| everyday-things | 1.0000 | 63.3% | 1/3 | 0 |
| p1-matt-tommy | 1.0000 | 73.7% | 2/4 | 0 |
| waveform | 1.0000 | 64.8% | 3/4 | 0 |
| **Pooled held-out** | **1.0000** | **71.3%** | **8/13** | **0** |

The same parameters won all four folds, so they are not fitted to any one episode.
**Residual optimism, stated plainly:** only the numeric parameters are
cross-validated; the regex vocabulary itself was authored from all four episodes. A
genuinely held-out show could contain an opener phrasing not in the list — the
likely failure is a *missed* block, not a false positive, because a block only
starts at an explicit sponsor opener.

### Where it misses

It finds 8 of 13 blocks. The 5 misses are blocks with **no spoken opener** — chiefly
pre-rolls that begin mid-ad-copy at t=0 (Economics of Everyday Things opens straight
into Schwab copy; Waveform opens straight into Monday.com). Two cheap fixes, both
untested:

1. **Treat t=0 specially.** Three of four episodes open with a pre-roll, and a
   pre-roll is bounded by the first OPENER-free CTA run. Even a blunt "if the first
   45 s contains a CTA, it is a pre-roll" would recover most of the gap.
2. **Feed the RSS `<itunes:summary>` sponsor list** as extra vocabulary.

---

## 8. Chapters [MEASURED]

Titles are **grounded — no hallucinations observed.** Every title I checked
corresponds to something actually discussed. Two real problems:

**Granularity is far too fine.** 47 chapters for an 82-minute episode, 6 for a
10-minute one — roughly **one chapter per 1.7 minutes** in both cases. That is
paragraph segmentation, not chapters. The cause is structural, not a prompt
weakness: each ~190-second chunk is asked for up to 6 chapters and has no view of
the episode's overall shape, so it always finds local topic shifts. Adjacent titles
visibly restate one another:

```
15:00  YouTube's View Changes and Platform Competition
16:29  YouTube Shorts Monetization Challenges
17:18  YouTube's Monetization Challenges for New Creators
18:19  Impact on Brand Partnerships
19:07  Misunderstanding of Engagement Metrics
```

**Chapters are generated for ad breaks.** The Indicator gets a chapter titled
*"Dell Pro Laptop Features"* at 2:01 — a correct description of the ad, and exactly
what a chapter list must not contain.

Both are fixable without a better model: run ad detection first, exclude ad spans
from the chapter pass, and add a second reduce pass that merges the per-chunk
chapters into 5–8 episode-level ones. The reduce pass fits the context window
easily — 47 titles is a few hundred tokens.

---

## 9. Guardrail refusals on real content [MEASURED]

This was flagged as a possible shipping blocker. **Measured rate: 0 refusals in 189
chunk-passes (0.0%).**

| Pass | Chunk-passes | Failures | Guardrail refusals |
|---|---:|---:|---:|
| ads | 63 | 0 | 0 |
| chapters | 63 | 0 | 0 |
| combined | 63 | 0 | 0 |
| **Total** | **189** | **0** | **0** |

The content included the plausible triggers: a Wegovy/Hims weight-loss drug read
with FDA language, political news about federal grants cancelled by state
alignment, and 83 minutes of unfiltered F1 banter. None tripped the guardrail.

**The only reproducible guardrail failure found in this entire benchmark was
schema-induced (`isAd`, §1), not content-induced.** That inverts the risk: the thing
to test before shipping is your *schema*, not your corpus.

---

## 10. Feasibility verdict [MEASURED — replaces the previous extrapolation]

### On-device transcription

| Metric | M1 Pro (previous) | **iPhone 15 Pro Max (measured)** |
|---|---:|---:|
| RTF, single cold pass | 49.8x | **47.3x – 54.9x** |
| RTF, sustained over 10.5 min | not measured | **39.5x** |
| App-process peak memory | 10 MB (daemon 182 MB) | **13–14 MB** |
| Thermal state throughout | nominal | **nominal** |

Five back-to-back passes over the 83-minute episode, 10.5 minutes of continuous
load, battery 35%→30%, not charging:

| Pass | Wall | RTF | Thermal |
|---|---:|---:|---|
| 1 | 126.2 s | 39.4x | nominal |
| 2 | 125.6 s | 39.6x | nominal |
| 3 | 125.5 s | 39.6x | nominal |
| 4 | 125.8 s | 39.5x | nominal |
| 5 | 126.3 s | 39.4x | nominal |

**My 1.5–2.5x derate assumption was wrong.** The real effect is a **1.20x** step
down from cold-burst to steady state, reached immediately and then *perfectly flat* —
39.4x to 39.6x across ten minutes. There is no progressive thermal decay at this
duty cycle.

Two findings that matter more than the headline:

1. **`ProcessInfo.thermalState` never left `nominal`** across 710 samples, even
   while throughput sat 20% below burst. It is useless for detecting this kind of
   throttling. Do not build backpressure on it.
2. **The phone matches the Mac.** An iPhone 15 Pro Max sustains 39.5x where an M1
   Pro does ~50x, and is *faster* than the Mac on the LLM pass. The "Mac results
   would mislead the project" worry did not materialise for this workload.

### On-device LLM [MEASURED]

| Metric | M1 Pro (ads pass) | **iPhone 15 Pro Max (ads pass)** |
|---|---:|---:|
| Mean latency per chunk | 4.56 – 6.51 s | **5.55 s** |
| Mean time-to-first-token (prefill) | 2.55 – 2.99 s | **2.72 s** |
| Mean decode time | 2.01 – 3.51 s | **2.83 s** |
| Decode throughput | 122 – 170 output chars/s | **161 chars/s** |
| Failures | 0 / 189 | **0 / 8** |

At the measured 3.12–3.88 chars/token, 161 chars/s is roughly **42–52 tokens/s**
decode — comfortably above the ~30 tokens/s published for iPhone 15 Pro, and
prefill of ~4400 prompt chars in 2.72 s is ~1.2 ms/char. Both the Mac and the phone
land in the same band, and **TTFT (~2.7 s) is about half of each call** — my earlier
estimate assumed prefill was negligible (1.2 s) and decode dominated at 85%. In
reality it is closer to 50/50, because prefill includes model/session setup per
chunk, not just token ingestion.

### Could a 60-minute episode be processed in under 5 minutes on an iPhone?

**Yes — with measured numbers, on a two-generation-old phone.** Using sustained
39.5x and the measured 0.317 chunks per audio-minute (19 chunks for 60 min):

| Pipeline | Time for a 60-min episode | Within 5 min? |
|---|---:|---|
| Transcription only | **91 s** (1.5 min) | ✅ |
| **Transcription + lexical ads** | **91 s** (1.5 min) | ✅ **recommended** |
| Transcription + LLM ads pass | 197 s (3.3 min) | ✅ |
| Transcription + LLM combined | 246 s (4.1 min) | ✅ |
| Transcription + LLM ads + chapters | 283 s (4.7 min) | ✅ (no margin) |

**Extrapolating to iPhone 17 Pro.** The measurements above are an iPhone 15 Pro Max
(A17 Pro, 8 GB). An A19 Pro has a wider Neural Engine, more memory bandwidth and
12 GB, and is the *floor* of what current hardware does — every number should
improve, and the thermal picture should be no worse given the larger chassis. I am
deliberately **not** applying a speed-up multiplier: the 15 Pro Max already fits the
budget with room, so the honest claim is "comfortably feasible on hardware two
generations old", not a fabricated A19 figure. The one caveat is that the 15 Pro Max
is the *minimum* Apple Intelligence device, so this is a fair floor for the LLM path
but says nothing about devices below it, which have no LLM at all.

### The real conclusion

**Latency was never the problem; accuracy is.** Every timing target is met with
margin. The LLM path fits the budget and still should not ship, because it would
skip 41 minutes of real content out of every 3 h 19 m of listening. The pattern
matcher is 3000x cheaper, runs on every device including those with no Apple
Intelligence, and wrongly skipped **zero seconds**.

---

## 11. What this changes in the product plan

1. **D10 is supported, with an amendment.** Ship lexical patterns as the
   always-available baseline — confirmed: precision 1.000, content preservation
   1.0000, 71% ad removal, 31 ms. But **the LLM is not a usable refinement layer
   today**. OR-ing it with patterns drops preservation from 1.0000 to 0.7708;
   AND-ing it preserves content but cuts ad removal from 71% to 41%, i.e. strictly
   worse than patterns alone. Ship patterns; keep the LLM behind a flag.
2. **Recover the missing pre-rolls with structure, not intelligence.** The 5 missed
   blocks are all openerless pre-rolls at t=0. A position-aware rule is a far better
   investment than the LLM.
3. **Do not use the LLM's confidence for anything.** All 107 predictions returned
   100.
4. **If the LLM is revisited, constrain it to adjudicate, not to search.** Its
   failure is proposing ad spans in open conversation. Handing it only
   pattern-detected candidate blocks and asking a narrow question ("does this block
   end at line X or line Y?") plays to boundary refinement rather than detection.
   Untested, but it is the shape that fits the observed failure.
5. **Chapters need a reduce pass and ad exclusion** before they are shippable — the
   raw output is one chapter per 1.7 min and includes chapters describing ads.
6. **Smoke-test every `@Generable` schema on benign input.** `isAd` fails 100% with
   a misleading safety error.
7. **Transcription is cheap enough to do speculatively on device** — 91 s and 13 MB
   for a 60-minute episode, flat under sustained load, ~139 MB one-time model.
8. **Don't gate on `ProcessInfo.thermalState`** — it stayed `nominal` while
   throughput was 20% below burst.
9. Unchanged from the first report: Apple Intelligence is opt-in, off by default and
   unavailable below iPhone 15 Pro, so a non-LLM path was always required. That is
   now doubly true, since the non-LLM path is also the *better* one.

---

## 12. Limitations

- **Ground truth is 13 ad blocks across 4 English, ad-supported episodes, annotated
  by one person (me)** from transcripts, with boundaries verified against audio by
  clip re-transcription. Precision/recall on 13 blocks carries wide error bars;
  content-preservation, measured over 11,936 seconds of audio, is the more robust
  number.
- **The lexical regex vocabulary was authored from these same four episodes.**
  Numeric parameters are cross-validated leave-one-episode-out; the vocabulary is
  not. Expect degradation on shows with unusual sponsor phrasing.
- **The LLM was run with one prompt design.** A different prompt, few-shot examples,
  or the `contentTagging` use case might do better. The failure is severe and
  systematic rather than marginal, but "this prompt fails" is not "no prompt works".
- **Device numbers are one iPhone 15 Pro Max**, on battery, screen on, app in
  foreground, at 35% charge in a room-temperature room. No iPhone 17 Pro was
  available; §10 states the extrapolation explicitly rather than inventing a figure.
- LLM latency on device is **8 chunks** from one episode; the Mac figures (189
  chunk-passes) are the better-sampled ones and the two agree closely.
- Transcription RTF on the phone varied between two cold runs (54.9x and 47.3x);
  the sustained figure (39.5x, n=5, spread 0.2x) is the one to plan against.
- All four shows are English, ad-supported, and conversational or narrative. No
  fiction, no interview-only, no non-English format.
