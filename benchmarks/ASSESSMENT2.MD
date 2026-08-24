# Benchmark round 2: Apple top-100 corpus

**Run date:** 2026-08-24  
**Host:** Apple Silicon macOS, Xcode 26 / Swift 6.2  
**Scope:** one newest audio episode from each show in the current US Apple
Podcasts top-100 chart; macOS `SpeechTranscriber`, Apple `SystemLanguageModel`,
and the model-free lexical detector.

This report extends [`ASSESSMENT.md`](ASSESSMENT.md). It does not replace the
four-episode hand-labelled ad set: the chart corpus has publisher chapter
metadata for only a small minority of shows and has no hand-labelled ad
boundaries.

## Executive result

The benchmark now has a real chart-corpus path, resumable downloads, manifest
provenance, macOS transcription runners, FoundationModels chapter runners, and
chapter scoring against publisher metadata. The lexical parser’s regression
result improved from 8/13 to **13/13 ad blocks**, with **1.000 precision, 1.000
recall, 1.0000 content preservation, zero wrongly skipped content, and zero
false-alarm blocks** on the four existing hand-labelled episodes.

That 100% is a regression-set result, not a claim that arbitrary podcasts are
solved. The vocabulary was iterated on the same four transcripts. The honest
held-out result is the leave-one-show-out run: **1.0000 content preservation,
13/13 blocks, zero false alarms, and 1.0000 pooled ad removal**. The numeric
sweep uses the documented defaults when equally safe settings tie; the
vocabulary itself is still authored from these four transcripts.

The top-100 metadata run completed for **99/100** ranked shows. One publisher
feed returned HTTP 404. The selected episodes contain **108.4 hours of audio**
and occupy **8.28 GB**. Only **2/99 ready episodes (2.0%)** expose formal
publisher chapter metadata, representing **25 chapter starts**. Therefore a
top-100 chapter score must report metadata coverage first; treating the other
97 episodes as chapter-model failures would be invalid.

The macOS transcription pass completed **99/99 downloadable episodes** with
zero speech-asset blocks: **97,670 timed segments**, mean RTF **52.036×**
(median **50.270×**).

## 1. Corpus construction [MEASURED]

`scripts/fetch_top100.py` uses Apple’s current chart feed to establish rank and
Apple’s iTunes lookup endpoint to resolve each chart ID to a publisher RSS feed.
The Search API is relevance-ranked, so it is not used as if it were a chart. The
script also supports Podcast Index trending when API credentials are supplied.

For each rank it selects the newest non-trailer RSS item with an audio
enclosure, downloads it, runs `ffprobe`, and records:

- rank, show, Apple ID, chart URL, retrieval time, RSS/enclosure provenance;
- episode GUID/title/date, local path, byte count, and SHA-256;
- transcript, analysis, and lexical output paths;
- every failed rank rather than silently dropping it;
- formal chapter metadata from `podcast:chapters`, Podlove Simple Chapters, or
  embedded media chapters.

Snapshot from `data/top100/manifest.json`:

| Metric | Result |
|---|---:|
| Shows requested | 100 |
| Shows with usable RSS/audio metadata | 99 |
| Feed failures | 1 (rank 45, HTTP 404) |
| Selected audio duration | 108.4 h |
| Downloaded audio | 8.28 GB |
| Formal chapter-bearing episodes | 2 / 99 (2.0%) |
| Formal chapter starts | 25 |

The two chapter-bearing episodes were rank 51, *Tony Mantor’s: Almost Live…
Nashville* (16 deduplicated starts from `podcast:chapters`, PSC, and embedded
media) and rank 66, *Finding Peak with Ryan Hanley* (9 embedded-media starts).
The fetcher de-duplicates starts across metadata sources. Ordinary timestamp
headings in descriptions are available only with `--include-show-notes` and
remain labelled as weaker show-note candidates.

The chart is a dated snapshot, not a stable definition of “the top podcasts.”
Repeat the fetch to get a new cohort; keep the manifest when comparing runs.

## 2. What was added

| Component | Purpose |
|---|---|
| `scripts/fetch_top100.py` | Apple chart/iTunes lookup or Podcast Index → RSS → latest episode/audio/chapters |
| `scripts/run_top100_transcribe.sh` | Manifest-driven, checkpointed macOS transcription |
| `scripts/run_top100_analyze.sh` | Manifest-driven FoundationModels analysis |
| `scripts/score_chapters.py` | One-to-one chapter-start matching at 15/30/60 s tolerances |
| `scripts/summarize_top100.py` | Corpus status, duration, RTF, model-pass and lexical summary |
| `scripts/test_benchmarks.py` | Deterministic parser/metadata regression tests |
| `lexical_detector.py` v2 | Evidence scoring, ASR normalization, openerless clusters, edge handling |
| `analyze --mode chapters` | Chapter-only FoundationModels pass for metadata-scored episodes |

The generated chart/audio/transcript/analysis corpus is ignored by Git. The
manifest and raw feed snapshots are deliberately retained locally so the
results can be audited and rerun without guessing which episode was selected.

## 3. Lexical parser iteration [MEASURED]

The original detector only seeded at explicit sponsor openers. It consequently
missed dynamically inserted spots that started mid-copy, especially pre-rolls
and post-rolls. Version 2 adds:

1. ASR normalization for smart quotes, `dcom`, `dotcom`, and `forward slash`;
2. narrow phrase-level evidence for sponsor openers, URLs, legal/offer copy,
   commercial calls to action, and a few PSA forms;
3. openerless seeds when strong evidence forms a local cluster;
4. first-minute and final-two-minute edge handling for pre/post-rolls;
5. two-way evidence growth across short transcript gaps;
6. an evidence phrase audit trail in every prediction.

The parser never treats a brand name alone as an ad. That matters because the
long technology and motorsport shows discuss brands constantly.

### Existing hand-labelled regression corpus

`python3 scripts/lexical_detector.py && python3 scripts/score.py` now reports:

| Detector | Precision | Recall | Content preservation | Content lost | Blocks | False alarms |
|---|---:|---:|---:|---:|---:|---:|
| Lexical v2 | **1.000** | **1.000** | **1.0000** | **0.0 s** | **13/13** | **0** |
| Previous lexical baseline | 1.000 | 0.713 | 1.0000 | 0.0 s | 8/13 | 0 |
| LLM ads pass | 0.221 | 0.551 | 0.7708 | 2447.9 s | 7/13 | 84 |

The v2 boundaries match the hand-built transcript boundaries exactly for these
13 blocks. This is expected to be optimistic: several additions were motivated
by those same transcripts. It proves the parser regression is intact; it does
not prove vocabulary coverage on new shows.

### Leave-one-show-out validation

`python3 scripts/loo_lexical.py` sweeps numeric parameters on three shows and
evaluates on the fourth. The vocabulary is still authored from all four shows,
so this is not a clean unseen-vocabulary test.

| Held-out show | CPR | Ad removed | Blocks | False alarms |
|---|---:|---:|---:|---:|
| Indicator | 1.0000 | 100.0% | 2/2 | 0 |
| Economics of Everyday Things | 1.0000 | 100.0% | 3/3 | 0 |
| P1 with Matt and Tommy | 1.0000 | 100.0% | 4/4 | 0 |
| Waveform | 1.0000 | 100.0% | 4/4 | 0 |
| **Pooled** | **1.0000** | **100.0%** | **13/13** | **0** |

The right product trade-off remains conservative lexical detection: a missed
spot is preferable to skipping real conversation. The chart-corpus lexical
output is an inventory only because no ad ground truth was authored for those
99 heterogeneous episodes.

## 4. macOS transcription [MEASURED]

The first sandboxed corpus attempt exposed a harness problem. `SpeechTranscriber`
reported available, but `AssetInventory` could not install the speech asset and
the uncaught error was `kAFAssistantErrorDomain` 1101. The runner retried that
same host-wide failure for every rank.

The tool now catches asset-install errors, writes `<slug>.blocked.json`, exits
64, and the corpus runner stops after the first host-wide block. With the
required macOS system-service access, the full downloaded corpus measured:

| Metric | Result |
|---|---:|
| Downloadable episodes transcribed | 99 / 99 |
| Blocked by speech asset | 0 |
| Timed transcript segments | 97,670 |
| Mean / median RTF | 52.036× / 50.270× |
| RTF p05 / p95 | 43.916× / 63.195× |

The transcript runner is resumable. The important operational finding is that
speech-asset availability is a host prerequisite independent of
`SpeechTranscriber.isAvailable`; benchmark reports must include the asset
status and blocked count. The corpus wrapper also now exits cleanly after the
final manifest row instead of leaving a post-run shell bookkeeping error.

## 5. Apple chapter model and publisher ground truth [MEASURED ON FORMAL SUBSET]

The chapter evaluator matches starts one-to-one and reports precision, recall,
F1, mean absolute start error, title similarity, and interval IoU at 15, 30, and
60 seconds. Missing analysis files are “unavailable,” not zero predictions.

`SystemLanguageModel` was available on the host with a 4096-token context. A
rank-1 smoke run completed the separate ads, chapters, and combined passes. The
measured publisher-ground-truth run used `--mode chapters` on ranks 51 and 66;
it completed 34/35 chunks, produced 31 model chapters, and had one
`guardrailViolation` chunk on rank 66.

Per-episode results at a 30-second start tolerance:

| Rank | Publisher starts | Model starts | Chunks | Precision | Recall | F1 |
|---:|---:|---:|---:|---:|---:|---:|
| 51 | 16 | 15 | 8 / 8 | 0.6000 | 0.5625 | 0.5806 |
| 66 | 9 | 16 | 18 / 19 | 0.1250 | 0.2222 | 0.1600 |

Pooled formal-subset scores:

| Start tolerance | Matched | False positives | Missed | Precision | Recall | F1 | Mean start error |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 15 s | 6 / 25 | 25 | 19 | 0.1935 | 0.2400 | 0.2143 | 7.513 s |
| 30 s | 11 / 25 | 20 | 14 | 0.3548 | 0.4400 | 0.3929 | 12.809 s |
| 60 s | 15 / 25 | 16 | 10 | 0.4839 | 0.6000 | 0.5357 | 19.580 s |

Mean title similarity was 0.208 at 30 seconds and mean interval IoU was
0.450. These results show substantial over-segmentation and weak title
agreement on this tiny formal subset; they are not a population-wide chapter
accuracy claim. The other 97 ready episodes have no formal publisher chapter
track against which to score.

The reproducible formal evaluation is:

```bash
TOP100_RANKS=51,66 MODE=chapters ./scripts/run_top100_analyze.sh
python3 scripts/score_chapters.py
```

That score answers “how close was the Apple model to the publisher’s chapter
track where a publisher supplied one?” It does not answer whether an episode
without a chapter track lacks meaningful topics. A full-corpus chapters-only
run remains available for inventory work, but its unlabeled predictions should
not be converted into accuracy.

## 6. Reproduction

```bash
cd benchmarks
python3 scripts/fetch_top100.py --limit 100
swift build --package-path transcribe -c release
./scripts/run_top100_transcribe.sh --locale en-US
swift build --package-path analyze -c release
# Measured publisher-ground-truth chapter run:
TOP100_RANKS=51,66 MODE=chapters ./scripts/run_top100_analyze.sh
# Optional: generate chapter predictions for every completed transcript.
# MODE=chapters ./scripts/run_top100_analyze.sh
python3 scripts/lexical_detector.py --manifest data/top100/manifest.json
python3 scripts/score_chapters.py
python3 scripts/summarize_top100.py
python3 scripts/test_benchmarks.py
```

For the optional Podcast Index source, set `PODCASTINDEX_API_KEY` and
`PODCASTINDEX_API_SECRET` and replace `--source apple` with
`--source podcast-index`. The chapter format follows the
[Podcasting 2.0 JSON chapters specification](https://podcasting2.org/docs/podcast-namespace/examples/chapters/jsonChapters);
Apple lookup behavior follows Apple’s
[iTunes Search API documentation](https://developer.apple.com/library/archive/documentation/AudioVideo/Conceptual/iTuneSearchAPI/Searching.html).

## 7. Limitations and verdict

- The chart is US, current, and volatile; this is one snapshot.
- One of 100 feeds was unavailable, and two of 99 supplied formal chapter
  metadata. Chapter results therefore have wide coverage limitations.
- The Apple chapter-model measurement covers the rank-1 smoke episode plus the
  two formal chapter episodes; it is not a full 99-episode chapter-model run.
- The lexical ad result has no chart-corpus ad labels. Do not report its number
  of predicted seconds as precision or recall.
- The lexical vocabulary remains fitted to the original four episodes, despite
  leave-one-show-out parameter validation.
- All selected episodes are English only insofar as the `en-US` asset can
  transcribe them; the chart itself is not language-balanced.
- Dynamic ads, show-note chapters, embedded chapters, and cloud chapters are
  different publisher behaviors; the manifest preserves which one was found.

**Verdict:** the engineering extension is ready for repeated 100-show runs. The
lexical parser is the strongest ad path and should remain conservative. Apple’s
on-device transcription path completed the 99 downloadable episodes at a mean
52.036× RTF when its speech asset was installed. The Apple chapter model’s
formal-subset result was modest (30-second pooled F1 0.3929; 60-second F1
0.5357), and can only be generalized after more publishers expose chapter
tracks. The benchmark now makes that limitation explicit instead of
manufacturing a misleading 100% or 0% result.
