# On-device podcast transcription + ad detection benchmark

A feasibility experiment: can an iOS podcast app transcribe episodes and detect ads
entirely on device, using Apple's `SpeechAnalyzer` (Speech framework) and
`SystemLanguageModel` (FoundationModels)?

**Read [`ASSESSMENT.md`](ASSESSMENT.md) for results and the verdict.**

> **Headline:** transcription works well and is fast enough on a real iPhone
> (39.5x sustained, no thermal decay). The on-device LLM runs reliably but
> **over-detects ads badly** — content-preservation 0.771, i.e. 41 minutes of real
> content wrongly skipped out of 3h19m. A **model-free lexical detector beats it
> outright**: precision 1.000, content-preservation 1.0000, 71% of ad audio removed,
> 31 ms per episode. See ASSESSMENT.md.

## Requirements

- macOS 26+ on Apple Silicon, Xcode 26+ / Swift 6.2+
- `ffmpeg`, `python3` on `PATH`
- For step 3: **Apple Intelligence enabled** (System Settings → Apple Intelligence & Siri)
- For the device benchmark: a paired iPhone (15 Pro or newer) with Developer Mode on

## Layout

```
benchmarks/
  scripts/fetch_episodes.py     # step 1: RSS -> newest episode -> data/audio/
  transcribe/                   # step 2: SwiftPM tool, SpeechAnalyzer
  analyze/                      # step 3: SwiftPM tool, SystemLanguageModel
  probe/                        # one-shot capability probe
  scripts/run_transcribe.sh     # run step 2 over all four episodes
  scripts/run_analyze.sh        # run step 3 over all four transcripts
  scripts/selftest.sh           # validate chunk/stitch math without the model
  scripts/verify_boundaries.py  # verify timestamps against the audio
  scripts/lexical_detector.py   # model-free pattern baseline
  scripts/score.py              # precision/recall/content-preservation
  scripts/loo_lexical.py        # leave-one-episode-out validation of the baseline
  devicebench/                  # iOS app: same pipeline on a physical iPhone
  ground_truth/ads.json         # hand-built ad ground truth (13 blocks)
  data/audio/                   # gitignored
  data/transcripts/             # .txt + .json + .metrics.json per episode
  data/analysis/                # chunk plans, prompts, token measurements
  ASSESSMENT.md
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

`analyze`:

| Flag | Meaning |
|---|---|
| `--transcript <json> --slug <name>` | required |
| `--mode separate\|combined\|both` | separate = one pass for ads, one for chapters |
| `--body-budget 3500` | chars of transcript per chunk (calibrated, see ASSESSMENT.md §5) |
| `--overlap 1200` | chars of previous chunk replayed as context |
| `--dry-run` | write the chunk plan, make no model calls |
| `--emit-prompts` | write every prompt to `data/analysis/prompts/` |
| `--selftest <gt.json>` | oracle test of chunking + stitching |
| `--force` | discard checkpoint |

## Outputs per episode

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
