# On-device podcast transcription + ad detection: feasibility benchmark

**Date:** 2026-08-24
**Host:** MacBookPro18,1 — Apple M1 Pro (8 performance + 2 efficiency cores), 16 GB RAM, macOS 26.3 (25D125), Xcode 26.6, Swift 6.3.3
**Question:** is Apple's on-device stack good enough to build a podcast app that transcribes episodes and detects ads entirely on device?

---

## Verdict in one paragraph

**Transcription: yes, comfortably.** `SpeechAnalyzer` + `SpeechTranscriber` transcribed 3 h 19 m of real podcast audio at a real-time factor of **~50x** using **~1.2 CPU cores** and **~185 MB** of daemon memory, with **word-level timestamps that do not drift** — verified at t = 4938 s inside an 83-minute episode. Word timings, per-word confidences, punctuation and casing all come out of the box.

**Ad detection and chapters: unmeasured, and blocked.** `SystemLanguageModel.default.availability` on this machine is **`unavailable(appleIntelligenceNotEnabled)`**. Apple Intelligence is off and the ~3 B model weights are not on disk. **No chapter or ad-detection quality number in this report is measured, because none could be.** Everything that could be measured without the model — chunk sizing against the real tokenizer, and the correctness of the chunk/stitch timestamp math — was measured, and both are sound. The remaining risk is entirely "is the 3 B model good enough, and fast enough", and that is still open.

**The 5-minute budget for a 60-minute episode is at risk, and the risk is entirely in the LLM pass, not transcription.** Transcription of 60 minutes costs ~72 s on this Mac. The analysis pass needs ~19 model calls, and on published iPhone throughput figures that lands between 3 and 7 minutes depending on device generation and how many output tokens we ask for. See [Feasibility verdict](#7-feasibility-verdict).

---

## 1. Blocking finding: Apple Intelligence is not enabled on the benchmark host

```
SystemLanguageModel.default.availability = unavailable(appleIntelligenceNotEnabled)
SystemLanguageModel.default.isAvailable   = false
SystemLanguageModel.default.contextSize   = 4096
```

Evidence that this is a switch, not a hardware limit:

- The reason is `appleIntelligenceNotEnabled`, **not** `deviceNotEligible`. The M1 Pro qualifies.
- `/System/Library/AssetsV2/com_apple_MobileAsset_UAF_FM_GenerativeModels` exists but is **empty** — the model weights have never been downloaded.
- `com.apple.CloudSubscriptionFeatures.optIn` is `{904551089 = 0}`.

Enabling it requires a GUI toggle in System Settings → Apple Intelligence & Siri plus a multi-gigabyte model download. That changes the user's system configuration and consumes their bandwidth, so **this benchmark did not turn it on**. It is a one-click unblock for whoever owns the machine.

### The iOS Simulator reports `available` but is a stub — do not trust it

An iPhone 17 Pro simulator (iOS 26.5) is booted on this machine and reports:

```
SIM FM: available, contextSize=4096
```

That is a **false positive**. Every single `respond(...)` call fails identically:

```
[default/neutral]     ERROR: guardrailViolation("Response may contain sensitive or unsafe content")
[default/sponsor]     ERROR: guardrailViolation(...)
[permissive/neutral]  ERROR: guardrailViolation(...)
[permissive/sponsor]  ERROR: guardrailViolation(...)
```

It fails on `"The unemployment rate rose to 4.3 percent in July"` — neutral text, with `.permissiveContentTransformations` guardrails. A framework that refuses that is not running real weights. **`availability == .available` is not sufficient to conclude the model works; you must attempt a generation.** That is a real lesson for the product's own capability check.

One simulator API *is* genuine and was used: **`tokenCount(for:)` returns real tokenizer output** (see §5), which is how the chunk sizing below was calibrated rather than guessed.

### How to unblock

1. **Cheapest:** enable Apple Intelligence on this Mac (System Settings → Apple Intelligence & Siri), wait for the model download, re-run `./scripts/run_analyze.sh`. The tool is written and will run unmodified.
2. **Most representative:** a paired **iPhone 15 Pro Max on iOS 26.6 with Developer Mode enabled** is already visible to `devicectl` on this machine, and an `Apple Development` signing identity exists. Deploying a benchmark app there would give real on-device numbers on Apple-Intelligence-class hardware. Not done here: it would mean creating an App ID on the user's developer account and installing an app on their personal phone, which is outside this benchmark's remit.

---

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

The tool (`analyze/`) is complete and compiles; it exits with a clear `BLOCKED` message and writes `<slug>.blocked.json` because the model is unavailable. Design decisions worth carrying into the product:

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

Since the model is unavailable, the harness was validated with an **oracle self-test**: replace the model with a perfect oracle that reports exactly the ground-truth ad lines *visible in each chunk*, then run those reports through the real `Stitcher`.

```
SELFTEST indicator:       PASS — 2/2 ads exact, 1 span split across chunks, maxErr 0.000s
SELFTEST everyday-things: PASS — 3/3 ads exact, 2 spans split across chunks, maxErr 0.000s
SELFTEST p1-matt-tommy:   PASS — 4/4 ads exact, 4 spans split across chunks, maxErr 0.000s
SELFTEST waveform:        PASS — 4/4 ads exact, 1 span split across chunks, maxErr 0.000s
```

All **13/13** ad blocks reconstructed with **exactly** the right line range and **zero** timestamp error, including **8 spans that were split across chunk boundaries and correctly rejoined**. So if the model identifies an ad correctly, the pipeline will report its boundary correctly. The remaining uncertainty is purely model quality.

This self-test also earned its keep by catching **two errors in the hand-built ground truth** — a line's *end* time recorded as its *start* (6.5 s and 3.0 s off). Ground-truth timestamps are now derived from line IDs rather than hand-copied.

### Separate vs combined passes

Both are implemented (`--mode separate|combined|both`) and both were token-measured, but **which performs better could not be tested**. The measured context cost differs materially and already favours separate passes on headroom:

| Pass | Instructions | Schema | Input tokens (min/mean/max) | Headroom at max |
|---|---:|---:|---:|---:|
| ads | 259 | 318 | 1126 / 1920 / **2404** | 1692 |
| chapters | 77 | 190 | 816 / 1610 / **2094** | 2002 |
| combined | 230 | 463 | 1242 / 2036 / **2520** | 1576 |

A priori the two tasks look different — ads are a *local lexical* judgement ("is this passage a sponsor read"), chapters are a *global discourse* judgement ("where does the topic change") that a 190-second window is poorly placed to make at all. That asymmetry, plus the smaller combined headroom, is why the default is `separate`. **This remains an open product question and the tooling to answer it is ready.**

---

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

### Precision / recall / content-preservation: not measurable

These require model output. The harness computes them the moment the model is available. **No numbers are reported here because none exist.** What *is* established is that boundary error attributable to the pipeline is **0.000 s** (§4), so measured boundary error will be entirely the model's line-selection error, floored by the segment granularity — median segment length is **2.58–5.16 s**, so ±1 line ≈ ±3–5 s.

For the metric that matters most — **content-preservation rate**, the fraction of non-ad audio wrongly skipped — the design already leans the right way: the prompt says *"When you are unsure, do not report it: wrongly skipping real content is much worse than missing an ad"*, and the confidence field allows a high threshold at the product layer. The right shipping posture is to skip only high-confidence spans and shrink each detected span inward by one segment, trading a second or two of leftover ad for a much lower risk of clipping content.

---

## 7. Feasibility verdict

### Could a 60-minute episode be transcribed and analysed on an iPhone 17 Pro in under ~5 minutes?

**Transcription: yes, with enormous margin. Analysis: borderline, and it is the whole risk.**

**Measured on M1 Pro:** 3600 s of audio ÷ 51x RTF = **~72 s**, ~1.2 cores, ~185 MB.

**Mac → iPhone gap — stated assumptions, not pretending they are the same machine:**

| Factor | Direction | Reasoning |
|---|---|---|
| Per-core CPU | roughly a wash | The host is an **M1 Pro (2021)**. An A19 Pro is a 2025-generation core and is plausibly *faster* per-core. This is a friendlier comparison than "Mac vs phone" suggests. |
| Parallelism | barely matters | The workload used **1.16–1.19 cores**. It is not exploiting the M1 Pro's 8 P-cores, so the phone's narrower core count costs little. |
| Sustained thermals | **worse on phone** | Host stayed `nominal` on mains power the whole time. A phone doing 1.2 cores of sustained work for minutes will throttle, especially with the screen on. This is the main derate. |
| Memory | fine | ~185 MB peak is unremarkable for a 8–12 GB phone, though it is enough that a background app could be jetsammed. |
| ANE | unknown | Not measurable here. `localspeechrecognition` burned real CPU, so this is not a pure-ANE workload. |

Applying a **1.5–2.5x derate** for sustained thermal throttling: **~110–180 s to transcribe 60 minutes.** Even at 3x it fits the budget. Transcription is not the problem.

**Analysis — estimated, NOT measured.** A 60-minute episode needs **~19 chunks per pass** (measured density), with **~1920 input tokens** per ads chunk (measured). Published figures for the on-device 3 B model on **iPhone 15 Pro** are **~30 tokens/s decode** and **~0.6 ms per prompt token** prefill ([Apple ML Research](https://machinelearning.apple.com/research/introducing-apple-foundation-models)). Assuming ~250 output tokens per chunk:

| Pass | Prefill / chunk | Decode / chunk | Per chunk | × 19 chunks |
|---|---:|---:|---:|---:|
| ads only | 1.2 s | 8.3 s | ~9.5 s | **~180 s** |
| chapters only | 1.0 s | ~4 s | ~5 s | **~95 s** |
| separate (both) | | | | **~275 s** |
| combined (one call) | 1.2 s | ~11.7 s | ~12.9 s | **~245 s** |

On iPhone-15-Pro-class throughput: transcription (110–180 s) + ads-only (180 s) ≈ **290–360 s — already at or over the 5-minute budget**, and running both passes clearly blows it. An iPhone 17 Pro should be meaningfully faster; at a 2x improvement, transcription + both passes lands at **~210–320 s**, i.e. **just inside 5 minutes, with no margin**.

**The dominant term is decode, not prefill** — roughly 85% of analysis time is generating output tokens. That is the lever:

- **Ask for less output.** Dropping `advertiser` (a free-text string the ASR mangles anyway, §3) and shortening chapter titles cuts decode directly and proportionally.
- **Ads-only in the foreground; chapters lazily or on demand.** Ads gate playback and are needed immediately; chapters are a browse affordance.
- **Skip chunks that cannot contain an ad.** A cheap lexical prefilter (`"this message comes from"`, `"dot com slash"`, `"terms apply"`) — signals that survive ASR intact — could eliminate most of the 19 calls, since ads occupy only 6–22% of an episode and cluster in 2–5 blocks. **This is probably the single highest-leverage optimisation available**, and it needs no model at all.
- Transcribe and analyse **streaming, during download or first play**, rather than as a blocking pre-pass.

### What would change the product plan

1. **Apple Intelligence is opt-in and off by default.** The product must work without it. A large fraction of eligible users will never enable it, and it is unavailable on anything below iPhone 15 Pro. **Ad detection cannot be the core promise unless there is a non-LLM fallback.** The lexical-pattern prefilter above is not just an optimisation — it is a viable standalone v1: `"This message comes from"` opens an ad block in this sample with total reliability.
2. **`availability == .available` is not proof the model works** (§1). Ship a real generation as the capability probe.
3. **Guardrails are an unquantified risk.** Every simulator generation tripped `guardrailViolation`, including on neutral text. That was a stub artifact, but it is a reminder that a guardrail refusal on legitimate podcast content — political news, health-product sponsor reads like the Wegovy spot, profanity in a chatty show — would be a silent, per-chunk failure. The harness records failed chunks; measure this rate as soon as the model is live.
4. **Transcription quality is good enough to ship, but not as a transcript feature.** 58.7% named-entity accuracy is fine for detecting ad *structure* and useless for a searchable transcript. Try `AnalysisContext.contextualStrings` seeded from RSS metadata.
5. **Ads come in blocks.** Model this as ~4 boundary detections per episode, not 13 classifications.
6. **The 5-locale reservation cap** (`AssetInventory.maximumReservedLocales == 5`) constrains multi-language support.
7. **Transcription is cheap enough to do speculatively** — ~2–3 minutes of background CPU per hour of audio, ~185 MB, ~139 MB one-time model. Pre-transcribing subscribed episodes on download is affordable; the LLM pass is not.

---

## 8. Limitations

- **No ad-detection, chapter, precision, recall, boundary-error or content-preservation numbers exist in this report.** The model was unavailable. Everything in §4 describes a built-and-verified pipeline, not a measured result.
- All timings are M1 Pro on mains power at `thermalState == nominal`. iPhone figures in §7 are **extrapolations with stated assumptions**, and the LLM timings additionally rest on **third-party published throughput figures, not measurements taken here**.
- Ground truth is one annotator (me), built by reading transcripts rather than listening. Boundaries were verified against audio by clip re-transcription (§3), but ad/content judgements at the margin — network idents, PSAs, the host-voiced Shopify read — are judgement calls, and the conventions used are stated in §6.
- Named-entity accuracy is 26 entities across 4 episodes, chosen because their truth is independently checkable. It is not a WER measurement; no reference transcripts exist for these episodes.
- Four episodes, one language, one annotator. Every show is English and ad-supported; none is a fiction, interview or non-English format.
- The `de_DE` cold-download time (5.36 s) reflects this machine's network, not a typical phone's.
