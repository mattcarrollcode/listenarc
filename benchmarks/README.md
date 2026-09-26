# On-device podcast transcription + ad detection benchmark

A feasibility experiment: can an iOS podcast app transcribe episodes and detect ads
entirely on device, using Apple's `SpeechAnalyzer` (Speech framework) and
`SystemLanguageModel` (FoundationModels)?

The learned-model matrix, W7 replay, v3/v4 corpus evaluator, and tuning scripts
were retired on 2026-09-24. ASR, chapter tools, and the standalone lexical
baseline remain. Historical reports below do not describe a currently shipped
learned model. The curated corpus and its validator live in
[`ad-detection-model/`](../ad-detection-model/README.md).

**Read [`ASSESSMENT.md`](ASSESSMENT.md) for the original four-show results and
[`ASSESSMENT2.md`](ASSESSMENT2.md) for the chart-corpus results.**

> **Headline:** transcription works well and is fast enough on a real iPhone
> (39.5x sustained, no thermal decay). The on-device LLM runs reliably but
> **over-detects ads badly** — content-preservation 0.771, i.e. 41 minutes of real
> content wrongly skipped out of 3h19m. A **model-free lexical detector beats it
> outright**: precision 1.000, content-preservation 1.0000, 71% of ad audio removed,
> 31 ms per episode. See ASSESSMENT.md.

> **Round 2 (historical lexical-v2 result):** the benchmark now builds a dated Apple Podcasts top-100 snapshot,
> downloads one latest episode per ranked show, runs the macOS transcription and
> FoundationModels chapter pass, and scores the lexical parser separately. On
> the four hand-labelled regression episodes, lexical v2 reaches **1.000 precision,
> 1.000 recall, 1.0000 content preservation, and 13/13 blocks**; the chart corpus
> reports publisher chapter coverage instead of pretending that missing metadata
> is a model failure. See ASSESSMENT2.md.

> **Canonical lexical-v3:** `scripts/lexical_detector.py` is the current
> model-free Python detector. See [`LEXICAL-V3.md`](LEXICAL-V3.md) for its
> evidence design, exact acceptance gates, historical corpus caveats, and regression/golden
> test commands. The standalone Swift golden executable now validates the
> lexical-v3 port against its versioned Python fixture.

## Requirements

- macOS 26+ on Apple Silicon, Xcode 27+ / Swift 6.4+
- `ffmpeg`, `python3` on `PATH`
- For step 3: **Apple Intelligence enabled** (System Settings → Apple Intelligence & Siri)
- For the device benchmark: a paired iPhone (15 Pro or newer) with Developer Mode on

## Layout

```
benchmarks/
  scripts/fetch_episodes.py     # four-show RSS fixture
  scripts/fetch_top100.py       # Apple chart/Podcast Index -> latest episode corpus
  transcribe/                   # step 2: SwiftPM tool, SpeechAnalyzer
  analyze/                      # step 3: SwiftPM tool, SystemLanguageModel
  probe/                        # one-shot capability probe
  scripts/run_transcribe.sh     # run the original four-show fixture
  scripts/run_analyze.sh        # run the original four-show fixture
  scripts/run_top100_transcribe.sh # manifest-driven macOS transcription
  scripts/run_top100_analyze.sh    # manifest-driven chapters/ad analysis
  scripts/selftest.sh           # validate chunk/stitch math without the model
  scripts/verify_boundaries.py  # verify timestamps against the audio
  scripts/lexical_detector.py   # canonical model-free lexical-v3 detector
  scripts/score.py              # precision/recall/content-preservation
  scripts/loo_lexical.py        # leave-one-episode-out validation of the baseline
  scripts/score_chapters.py     # model chapters vs publisher metadata
  scripts/summarize_top100.py   # corpus-wide status/latency summary
  scripts/test_benchmarks.py    # deterministic parser/metadata regression tests
  devicebench/                  # iOS app: same pipeline on a physical iPhone
  ground_truth/ads.json         # hand-built ad ground truth (13 blocks)
  data/audio/                   # gitignored
  data/transcripts/             # .txt + .json + .metrics.json per episode
  data/analysis/                # chunk plans, prompts, token measurements
  ASSESSMENT.md                # original four-show assessment
  ASSESSMENT2.md               # top-100 extension assessment
```

## Re-running everything

```bash
cd benchmarks

# 0. Check what this machine supports (Apple Intelligence, installed locales, formats)
swift build --package-path probe -c release && ./probe/.build/release/probe

# 1. Download the newest episode of each of the four shows (idempotent)
python3 scripts/fetch_episodes.py

# 2. Transcribe. Interruptible: Ctrl-C checkpoints, re-running resumes.
swift build --package-path transcribe -c release
./scripts/run_transcribe.sh            # add --force to redo completed episodes

# 3. Chapters + ad detection.
swift build --package-path analyze -c release
./scripts/run_analyze.sh               # MODE=separate|combined|both (default both)

# 4. Model-free baseline + scoring
python3 scripts/lexical_detector.py    # writes data/analysis/lexical_baseline.json
python3 scripts/score.py               # precision / recall / content-preservation
python3 scripts/loo_lexical.py         # held-out validation of the baseline

# 5. Verification
./scripts/selftest.sh                  # chunk/stitch timestamp math (no model needed)
python3 scripts/verify_boundaries.py   # timestamps vs actual audio (~2 min)

# 6. Physical device (optional; see devicebench/build.sh for signing notes)
cd devicebench && ./build.sh
xcrun devicectl device install app --device <DEVICE_ID> build/DeviceBench.app
xcrun devicectl device process launch --device <DEVICE_ID> --console \
      --terminate-existing com.matthewcarroll.kincrew -- --sustained
xcrun devicectl device copy from --device <DEVICE_ID> --domain-type appDataContainer \
      --domain-identifier com.matthewcarroll.kincrew --source Documents/results.json \
      --destination data/device/results.json
# clean up afterwards:
xcrun devicectl device uninstall app --device <DEVICE_ID> com.matthewcarroll.kincrew
```

## Top-100 chart corpus

The default corpus source is Apple’s current US Podcasts chart. The chart feed
establishes rank; Apple’s iTunes lookup endpoint resolves each chart ID to the
publisher RSS feed. This is intentional: the iTunes Search API is relevance
ranked, not a top-chart API. Podcast Index trending is available with
`PODCASTINDEX_API_KEY` and `PODCASTINDEX_API_SECRET`.

```bash
cd benchmarks

# Metadata-only is useful for checking chart/feed/chapter coverage first.
python3 scripts/fetch_top100.py --limit 100 --metadata-only

# Full run: one newest non-trailer episode per ranked show. Audio is generated
# data under data/audio/top100/ and is not committed.
python3 scripts/fetch_top100.py --limit 100

swift build --package-path transcribe -c release
./scripts/run_top100_transcribe.sh --locale en-US

swift build --package-path analyze -c release
# Measured publisher-ground-truth chapter run (ranks 51 and 66):
TOP100_RANKS=51,66 MODE=chapters ./scripts/run_top100_analyze.sh
# Optional full chapter inventory for all completed transcripts:
# MODE=chapters ./scripts/run_top100_analyze.sh

python3 scripts/lexical_detector.py \
  --manifest data/top100/manifest.json \
  --out data/analysis/top100_lexical.json
python3 scripts/score_chapters.py
python3 scripts/summarize_top100.py
python3 scripts/test_benchmarks.py
```

The fetcher writes `data/top100/manifest.json` with chart rank, retrieval time,
RSS/enclosure provenance, SHA-256, failures, transcript/analysis paths, and
publisher chapter metadata. A show is included in formal chapter scoring only
when its episode provides `podcast:chapters`, Podlove Simple Chapters, or
embedded media chapters. `--include-show-notes` records timestamp headings as a
separate, explicitly weaker candidate source.

The top-100 runners are resumable. A failed publisher feed is recorded in the
manifest; a missing transcript or unavailable Apple asset is reported and is not
silently converted into a zero score. `transcribe` exits 64 for a host-wide
speech-asset block, and the corpus runner stops rather than repeating the same
system-service failure for every episode.

The lexical parser has no publisher chapter dependency and can run as soon as
transcripts exist. Its chart-corpus output is a detection inventory, not an ad
precision/recall claim: the top-100 corpus has no hand-labelled ad boundaries.
Use `ground_truth/ads.json` and `scripts/score.py` for the labelled regression
set; use `scripts/loo_lexical.py` for held-out parameter validation.

The completed 2026-08-24 run produced 99/100 usable episodes, 99/99 completed
macOS transcripts, 108.4 hours of audio, 8.28 GB of downloaded audio, and
97,670 timed transcript segments. Only two episodes exposed formal publisher
chapters (25 starts total); the Apple chapter model predicted 31 chapters on
that subset, with pooled F1 0.3929 at 30 seconds and 0.5357 at 60 seconds.
On 2026-09-13 the app's shipping generator (`--mode chapters-text`: structured
first, restrained plain-text retry for refused chunks) scored 0.393 and 0.557 on
the same subset, answering all 27 chunks; see
`plans/archive/CHAPTERS-AND-CODEBASE-FIXES.md` for the table including the app reducer.
The top-100 lexical output contains 210 predicted blocks across 99 transcripts,
but has no ad labels and therefore is not an accuracy score.

Every step is safe to re-run. Completed work is skipped via checkpoint files
(`data/transcripts/<slug>.state.json`, `data/analysis/<slug>.chunks.jsonl`).

## Useful flags

`transcribe`:

| Flag | Meaning |
|---|---|
| `--audio <file> --slug <name>` | required |
| `--out <dir>` | default `data/transcripts` |
| `--locale en-US` | any `SpeechTranscriber.supportedLocales` entry |
| `--force` | discard checkpoint and start over |
| `--keep-pcm` | keep decoded WAV intermediates after successful transcription; interrupted runs always retain them |

`analyze`:

| Flag | Meaning |
|---|---|
| `--transcript <json> --slug <name>` | required |
| `--mode ads\|chapters\|chapters-text\|separate\|combined\|both` | run only the requested pass(es); `separate` runs ads and chapters independently; `chapters-text` is the app's shipping chapter generator (plain-text lines, permissive guardrails) |
| `--body-budget 3500` | chars of transcript per chunk (calibrated, see ASSESSMENT.md §5) |
| `--overlap 1200` | chars of previous chunk replayed as context |
| `--dry-run` | write the chunk plan, make no model calls |
| `--emit-prompts` | write every prompt to `data/analysis/prompts/` |
| `--selftest <gt.json>` | oracle test of chunking + stitching |
| `--force` | discard checkpoint |

## Outputs per episode

Successful transcription atomically writes and validates the final transcript,
writes metrics, then commits completion before removing its regenerated PCM WAV.
Final JSON, text, timing/confidence data and resume records remain available.
An inconsistent completed checkpoint now fails instead of silently skipping an
episode. Restore its final transcript or explicitly rerun with `--force`.

### Corpus storage and recovery

Keep final transcript JSON (including word timing and confidence), metadata/feed
snapshots, ground truth, provenance, and existing train/validation/test splits.
The top-100 corpus has no verified ad labels: detector predictions must not become
ground truth, and existing evaluation holdouts must not enter training.

With transcription and training writers stopped, make a new recovery archive:

```sh
# From the repository root; prefer an external backup destination when available.
python3 benchmarks/scripts/cleanup_pcm.py \
  --archive benchmarks/backups/text-corpus-YYYYMMDD.tar.gz --remove-pcm
python3 -m unittest discover -s benchmarks/scripts -p 'test_cleanup_pcm.py'
```

Without `--remove-pcm`, this only creates and verifies the archive. The utility
restores every archived file into a temporary directory and checks SHA-256 hashes,
then verifies live text and original MP3s before removing any top-100 PCM caches.
The adjacent `.manifest.json` records source hashes, archive hash, PCM inventory,
and deletions. Original MP3s and all text remain untouched. Archives under
`benchmarks/backups/` are gitignored; a same-disk archive is a local recovery copy,
not protection against loss of the Mac. Copy it and its manifest to external
storage, verifying the archive hash after transfer.

Retain the original MP3s externally before considering any local audio removal:
publisher URLs may change, and audio is needed for retranscription and listening
to verify labels. Keep the four small regression episodes locally for device and
transcription benchmarks. Audio movement is deliberately outside this utility.

| File | Contents |
|---|---|
| `data/transcripts/<slug>.txt` | `[MM:SS] text` per segment |
| `data/transcripts/<slug>.json` | segments with per-word `audioTimeRange` + confidence |
| `data/transcripts/<slug>.metrics.json` | RTF, wall clock, peak memory (ours *and* the daemon's), CPU, thermal samples, asset report |
| `data/analysis/<slug>.chunkplan.json` | chunk boundaries and token estimates |
| `data/analysis/<slug>.selftest.json` | oracle reconstruction result |
| `data/analysis/<slug>.analysis.json` | chapters + ad spans (once the model is available) |

## Measuring real token counts

The host's `tokenCount(for:)` needs macOS 26.4 *and* an available model. The iOS
Simulator's tokenizer is real even when generation is stubbed, so chunk sizing was
calibrated there:

```bash
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
xcrun --sdk iphonesimulator swiftc -O -sdk "$SDK" -target arm64-apple-ios26.4-simulator \
  analyze/Sources/analyze/Schema.swift analyze/Sources/analyze/Chunking.swift \
  <your main.swift> -o tokcount
xcrun simctl spawn booted ./tokcount data/analysis/prompts
```

Result is committed at `data/analysis/token_measurements.json`.

## Gotchas found the hard way

- **`SpeechAnalyzer` runs out of process** (`localspeechrecognition.xpc`). Measuring your
  own process reports ~10 MB and ~0.4 s CPU — both meaningless. Sample the daemon.
- **`proc_taskinfo` CPU is in mach time units, not nanoseconds.** On Apple Silicon the
  timebase is 125/3, so treating it as ns understates CPU by ~42x.
- **`AssetInventory.status` reports `.supported` until you `reserve(locale:)`**, then
  `.installed`. Reserve first or you get `assetLocaleNotAllocated`. Only **5** locales
  may be reserved at once.
- **`availability == .available` does not mean generation works** — the iOS Simulator
  reports available and then fails every call with `guardrailViolation`.
- **Estimating tokens as `chars/4` underestimates this content by ~40%.** Measured
  worst case is 3.12 chars/token.
- **`@Guide` cannot annotate enum cases**, only stored properties.
- **A `@Generable` property named `isAd` fails 100% of the time** with
  `guardrailViolation("Response may contain sensitive or unsafe content")` — even for
  the input "Hello.". `isAdvertisement`, `adFlag`, `brand` and `advertiser` are all
  fine. Smoke-test schemas on benign input before blaming your content.
- **`ProcessInfo.thermalState` stayed `nominal`** on the phone across 710 samples
  while sustained throughput sat 20% below burst. It does not detect this throttling.
- **The on-device model's `confidence` field was 100 for all 107 predictions** — there
  is nothing to threshold.
