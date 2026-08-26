# ad-detection-model — a learned recall layer for ad skipping

**Status:** Ready to implement · **Updated:** 2026-08-25 · **Owner:** @mattcarrollcode

This is a self-contained work order for a **new top-level repo folder `ad-detection-model/`**. Every decision is already made: model choices, hyperparameters, schemas, thresholds, prompts, and decision rules are all specified below. Do not re-litigate them, do not ask for preferences, and do not substitute alternatives. Where an outcome depends on an experiment, the rule for acting on each possible result is written down in advance.

## 0. Rules of execution

1. **Never create, edit, or delete any file under `app/` or `benchmarks/`.** Another agent is working in `app/`; `benchmarks/` is a frozen record. Read from both freely. All writes go under `ad-detection-model/` (plus `reports/` inside it). Bulk data may be **symlinked** from `benchmarks/data/` — never copied, never modified.
2. **One sanctioned stopping point.** Everything through W3 requires no credentials. W4 onward calls the Anthropic API. Before starting W4, check for credentials in this order: `ANTHROPIC_API_KEY` env var → `ant auth status` (if the `ant` CLI exists). If neither yields a working credential, **stop and ask the user for an API key — this is the only question this plan permits.** Neither was configured in the shell at the time of writing, so expect to hit this.
3. **Spend cap: $150 total API spend** across all labeling. The estimates in §6 put the full plan at well under half that. Track actual spend (input/output token counts × batch prices) in each labeling report. If projected spend for a step would exceed the remaining cap, stop that step and record it — do not exceed the cap.
4. **Commit per work item**, message prefixed `ADM-W<n>:`. Reports in `ad-detection-model/reports/` are the paper trail: every number claimed anywhere must appear in a checked-in report with the git SHA and config hash that produced it.
5. **Bounded iteration.** Any "tune until X" instruction below allows at most the stated number of attempts; after that, record the best result and move on. No unbounded loops.
6. Two items are marked **OPTIONAL (human)**. They improve the result but gate nothing. Skip them; list them at the end of the final report as recommended follow-ups.

## 1. Why, and the budget

Real-world listening shows the shipping lexical detector missing **at least one ad block per episode**. The misses are exactly what a pattern matcher cannot see: casual host reads with no "brought to you by", no URL, no promo code. The remedy was already worked out in `plans/MODEL-OPTIONS.md` (read it before starting): a **fine-tuned encoder doing token classification**, per Reddy et al. (EACL 2021, Spotify's BERT "extraneous content" detector). The on-device generative LLM route is dead — measured 0.221 precision (`benchmarks/ASSESSMENT.md`). Read `benchmarks/ASSESSMENT2.MD` too.

**The lexical detector stays and is never modified.** Measured precision 1.000, zero false positives observed in real listening. It is the safe floor; the model only adds recall. The model **never vetoes or shrinks** a lexical detection.

Performance budget (yardsticks measured on iPhone 15 Pro Max, `benchmarks/ASSESSMENT.md`): transcription runs 39.5× realtime (~91 s per 60-min episode); lexical detection costs 31 ms. **Model inference budget: ≤ 45 s per 60-min episode** (half of transcription), stretch ≤ 15 s. Sanity check: a 60-min transcript ≈ 13–15k tokens → ~28 windowed encoder passes at 1024 tokens; an ANE-resident 149M encoder lands in single-digit seconds. The budget is a gate, not a squeeze.

## 2. Environment (verified on this machine, 2026-08-25)

- Apple **M1 Pro** Mac (MPS available, no CUDA). `uv 0.11.19` at `/opt/homebrew/bin/uv`. System python is 3.14 — **pin 3.12** in `pyproject.toml` (`requires-python = ">=3.12,<3.13"`); uv downloads it automatically. `swift` and `xcodebuild` are on PATH.
- Bootstrap: `cd ad-detection-model && uv sync`. Dependencies: `torch`, `transformers>=4.48` (ModernBERT support landed in 4.48), `coremltools>=8.0`, `datasets`, `scikit-learn`, `anthropic`, `pytest`. Run everything as `uv run python -m admodel.<module>` or via `make`.
- All training/inference code takes `--device {mps,cuda,cpu}` with default `mps`. On MPS use `attn_implementation="sdpa"` (flash-attn is CUDA-only) and fp32 (bf16 on MPS is unreliable for training). If any op is unsupported on MPS, set `PYTORCH_ENABLE_MPS_FALLBACK=1` rather than switching devices.
- Long jobs (transcription, training): run under `caffeinate -is`, checkpoint so they are resumable, and use `Bash` with `run_in_background` semantics where applicable.
- HF checkpoints (exact ids): `answerdotai/ModernBERT-base` (149M, context 8192, BPE vocab 50368) and `microsoft/MiniLM-L12-H384-uncased` (33M, context **512**, BERT WordPiece). Both are gated-free public downloads.

## 3. Existing assets (read-only)

| Asset | Path | Facts you need |
|---|---|---|
| Gold ad labels | `benchmarks/ground_truth/ads.json` | 4 episodes (slugs `indicator`, `everyday-things`, `p1-matt-tommy`, `waveform`), 3h19m, 13 blocks. Block fields: `startSec,endSec,startLine,endLine,category,advertisers,position`. The `_notes` array is the labeling rulebook: network idents and credits are NOT ads; PSAs occupying ad slots ARE; contiguous spots form one block. **This schema and taxonomy are the project's label standard.** |
| Gold transcripts | `benchmarks/data/transcripts/<slug>.segments.jsonl` | One JSON object per line: `{index, start, end, text, words:[{t,s,e,c}]}` — word timestamps and confidences (`c` ∈ [0,1]). |
| Chart corpus | `benchmarks/data/top100/manifest.json` | 99 episodes / 108.4 h. Per episode: `slug`, `audio` (7.9 GB total on disk), `transcript` (path, JSON — inspect its structure with a quick read before writing the parser; it is the run_top100 transcriber's output, not segments.jsonl), `lexical` (detector output path), `ffprobe.durationSec`, feed metadata. **Unlabeled for ads.** The "95.2% held-out" figure came from leave-one-show-out on the 4 gold episodes only. |
| Scoring reference | `benchmarks/scripts/score.py` | 210 lines. Constants `COVER = 0.5`, `RES = 0.1`. Second-level: per-0.1 s masks → precision, recall, `content-preservation = 1 − FP/(non-ad seconds)`, `ad-removal = TP/(ad seconds)`. Block-level: a GT block is detected when ≥ COVER of its duration is covered; a predicted block is a false alarm when < COVER of it overlaps any GT ad. Port these definitions **verbatim**. |
| Lexical detector | `benchmarks/scripts/lexical_detector.py` | 303 lines, pure functions. Constants to reuse: `mergeGap=3` lines, `minSec=8.0`. Import it read-only for fusion (add `benchmarks/scripts` to `sys.path` in one place: `src/admodel/lexical.py` wrapper). |
| Corpus tooling | `benchmarks/scripts/fetch_top100.py`, `fetch_episodes.py`, `run_top100_transcribe.sh` | Chart scraping, download, Mac transcription (~50× realtime on this M1 Pro → 1 h audio ≈ 72 s). **Copy** what you need into `src/admodel/`; never edit the originals. Read them before W5 to reuse their feed-resolution and transcription invocation logic. |
| Future user data | `AnnotationExport` in `app/Dop/Sources/Player.swift` (read-only) | JSONL: one episode per line with `predictions[]`, `annotations[]` (`start,end,type,category`), `transcript[]` windows. Build a reader for it in W1; no such files exist yet. |

**Constraint carried from the main plan (R6):** on-device *inference* only — the shipped model runs on the phone and no user audio/transcript ever leaves a device. That binds the product, not development: frontier-model labeling of our own development corpus is explicitly permitted.

**License wall:** SponsorBlock's database is CC BY-NC-SA 4.0 (non-commercial). **Do not ingest it in any form.** No exceptions, no "just for eval".

## 4. Solution shape (exact algorithms)

```
transcript lines ──► lexical detector ──► lexical blocks ─────────┐
        │                                                          ▼
        └──► windowed ModernBERT token clf ──► line probs ──► τ-decode ──► UNION ──► final blocks
                                                              (model never vetoes lexical)
```

### 4.1 Windowing (used identically in training, inference, and the Swift port)

Input: transcript lines `[{start, end, text}]` in order. Parameters (per model): `W` = max tokens per window (ModernBERT 1024, MiniLM 512), stride = `W/2`.

1. Tokenize each line's text separately, prepending `"\n"` to every line's text so line boundaries survive tokenization. A line longer than `W−2` tokens is truncated to `W−2` (log it; podcast lines are short, this should be rare).
2. Greedily pack consecutive whole lines into a window until adding the next line would exceed `W−2` tokens (reserve 2 for CLS/SEP or the model's equivalent specials, added by the tokenizer).
3. Next window starts at the earliest line whose first token would fall after `stride` tokens from the previous window's start — i.e., ~50% overlap measured in tokens, snapped to line boundaries.
4. Record, per window, the mapping `token index → line index` (special tokens map to no line).

### 4.2 Inference decoding

1. Per window forward pass → per-token P(ad) = softmax over the 2 logits.
2. Line probability within a window = mean P(ad) over that line's tokens. Line probability overall = mean across all windows containing the line.
3. Threshold at τ: a line is "ad" iff P ≥ τ.
4. Merge runs of ad lines separated by ≤ 3 non-ad lines (`mergeGap`); block span = first line's `start` to last line's `end`; drop blocks shorter than 8 s (`minSec`).

### 4.3 Fusion (`fuse.py`)

`final = union(lexical_blocks, model_blocks)`, where overlapping or abutting (gap ≤ 1.0 s) intervals merge into one. Properties this guarantees: every lexical block survives intact or grows; the model can extend a truncated lexical block (the "ad ended early" failure) but never shrink or remove one.

### 4.4 τ selection (deterministic)

Grid τ ∈ {0.50, 0.51, …, 0.99}. On the **dev split** (§5), for each τ compute fused false-alarm blocks (per `score.py` block rules) summed over all dev episodes. Choose the **smallest τ with zero dev false alarms**; if none reaches zero, choose the smallest τ with the minimum false-alarm count and flag it in the report. τ is frozen before gold is touched.

## 5. Data schemas and splits

All manifests are checked-in JSON under `ad-detection-model/data/manifests/`.

`episodes.json` — one entry per episode:

```json
{"slug": "r001-the-daily-1200361736", "show": "The Daily", "source": "top100",
 "audio": "../../benchmarks/data/audio/top100/r001-.../episode.mp3",
 "transcript": "../../benchmarks/data/transcripts/top100/r001-....json",
 "durationSec": 1621.4, "sha256": "<audio sha from manifest or computed>",
 "tier": "silver", "split": "train"}
```

`labels-v1.json` — one entry per labeled episode:

```json
{"slug": "...", "labeler": "claude-opus-5#<prompt-sha>", "labeledAt": "2026-08-...",
 "blocks": [{"startLine": 15, "endLine": 29, "startSec": 86.28, "endSec": 152.22,
             "category": "programmaticSpot", "advertisers": ["Progressive"],
             "confidence": 0.95, "verified": true}]}
```

`splits.json`: `{"test": [gold slugs], "dev": [show names], "train": [show names]}`.

**Split rules:** split **by show, never by episode** (episodes of one show share sponsor reads; episode-level splits leak). Gold (the 4 hand-labeled episodes) is the **test set — never trained on, never used for τ or prompt tuning after W4 calibration freezes**. The 99-show top100 corpus splits 85/15 train/dev by show (deterministic: sort shows alphabetically, hash each show name with sha256, dev = the 15% with lowest hash — stable under corpus growth). If a gold episode's show also appears in top100 (check by feed URL and show title), that show goes to **dev, never train**.

Line-index note: gold `startLine/endLine` index into the gold `*.segments.jsonl` line ordering; verify at import (W1) that block `startSec` equals the referenced line's `start` within 0.05 s, and fail loudly if not.

## 6. Labeling (silver tier)

**Labeler:** Claude Opus 5, exact model id `claude-opus-5`, via the **Message Batches API** (50% discount → $2.50/MTok input, $12.50/MTok output). **Before writing `labeler.py`, load the `claude-api` skill** for current SDK usage (batches, structured outputs); do not code the API from memory. Use structured outputs so every response parses; `custom_id` = `<slug>#<windowIndex>`.

**Request shaping:** one request per ~30 minutes of transcript with 5-minute overlap between consecutive requests of the same episode (episodes ≤ 35 min are a single request). Render each transcript line as `[<index>] <mm:ss> <text>`. Stitch per-episode by interval union on returned line ranges; overlapping duplicate blocks merge.

**Cost model** (write actuals into the report): ~13k transcript tokens per audio-hour + ~1k instruction overhead per request. The 108 h in-repo corpus ≈ $5–10; the full ~450 h ≈ $25–50. Both far under the §0 cap.

**Prompt template** (iterate only during W4 calibration, then freeze; store the final text at `configs/label-prompt.txt` and reference it everywhere by sha256):

```
You label advertising segments in podcast transcripts for an ad-skipping app.
Skipping real content is far worse than missing an ad: only mark spans you are
confident are advertising.

Rules (follow exactly):
- An "ad block" is a maximal contiguous run of advertising: host-read sponsorships,
  programmatic/inserted spots, self-promotion for other shows or paid products,
  and network cross-promotion. Back-to-back spots form ONE block.
- Network idents ("X is a Y production") and show credits are NOT ads.
- PSAs occupying an ad slot ARE ads (they displace the same listener time).
- A host merely discussing a product, brand, or their own merchandise
  conversationally is NOT an ad unless the read is clearly sponsored
  (compensation stated or strongly structurally implied: scripted register,
  second-person pitch, offer/URL/code, placement at a break).
- Categories: hostReadSponsor | programmaticSpot | selfPromo | networkCrossPromo.
- Boundaries: startLine is the first line that is part of the ad (including its
  intro sentence), endLine the last. Use ONLY line indices shown in brackets.

Transcript lines [<startIndex>..<endIndex>] of episode "<title>" (<show>):
<lines>

Return every ad block in this range.
```

Structured output schema: `{"blocks": [{"startLine": int, "endLine": int, "category": string, "advertisers": [string], "confidence": number, "rationale": string}]}`. `rationale` and `advertisers` are required — they force grounding and make review fast. Convert to seconds via the referenced lines' `start`/`end`.

**Calibration (W4b, before any scaling):** label the 4 gold episodes; score block-level vs gold with IoU ≥ 0.5 matching, plus boundary error on matches. **Freeze bar: block F1 ≥ 0.90 and boundary p50 ≤ 3 s.** Up to **5** prompt iterations to reach it (only the prompt text may change; temperature stays default; model stays `claude-opus-5`). If the bar is not reached in 5 attempts, add a second verification pass — re-ask the model per candidate block with ±60 s of context: "is this advertising? correct the boundaries" — and re-score; up to 2 more iterations. If still short, freeze the best configuration, record the achieved numbers, and proceed (the fusion design tolerates label noise; the τ constraint protects precision).

**Verification & audit (replaces human audit, no human required):**
- Every labeled episode gets the verification pass over its found blocks (cheap: blocks are a small fraction of each episode).
- **Auto-flag rule:** any lexical block (from the in-repo `*.lexical.json` outputs, or by running the lexical detector) with < 50% overlap against silver labels is a suspected labeler miss — since lexical precision is 1.000, treat lexical as correct: **add the lexical block to the silver labels** with `category: "programmaticSpot"`, `advertisers: []`, `verified: false`, and count these per episode in the report (a high count on a show signals labeler drift; > 2 flags/episode on any show → re-label that show once with the verification pass before training).
- **OPTIONAL (human):** a stratified 15-episode hand-audit against audio, promoting corrected episodes to gold. Skip; recommend in the final report.

## 7. Training

`dataset.py`: build windows per §4.1 from train-split silver episodes. **Label projection:** token label = 1 iff its line's midpoint `(start+end)/2` lies inside any silver block. Lines, not sub-line spans, are the unit of truth.

`augment.py` (applied on the fly, probability 0.5 per training window; seed everything with 42):
- **Brand corruption** (p=0.3 per advertiser mention): swap advertiser names for plausible ASR mis-transcriptions. Build the substitution table from (a) `benchmarks/ground_truth/entity_accuracy.json` pairs and (b) programmatic phonetic corruption (drop/duplicate a syllable, split into common words: "Indeed" → "and deed"). Match advertiser names from the silver `advertisers` fields case-insensitively in window text.
- **Low-confidence substitution** (p=0.05 per token that has word confidence `c < 0.7` where word-level data exists; gold transcripts have it, top100 transcripts may not — apply only where available): replace with a random frequent vocabulary word.
- **Token drop/dupe** at p=0.015 per token.

`train.py` (HF `Trainer`, `AutoModelForTokenClassification`, `num_labels=2`), one YAML per run in `configs/`:

| Hyperparameter | MiniLM-L12 | ModernBERT-base |
|---|---|---|
| Window / stride (tokens) | 512 / 256 | 1024 / 512 |
| Learning rate | 3e-5 | 5e-5 |
| Effective batch (windows) | 32 (16 × accum 2) | 32 (8 × accum 4) |
| Epochs | 3 | 3 |
| Warmup ratio / weight decay | 0.06 / 0.01 | 0.06 / 0.01 |
| Loss | weighted CE, class weights = inverse token-frequency from train split, capped at 5.0 | same |
| Precision / seed | fp32, seed 42 | fp32, seed 42 |
| Eval per epoch on dev | token F1 (ad class) + decoded block metrics at τ=0.5 | same |

**Run order (each is one config + one row in the report):** (1) lexical alone through the harness (already done in W2 — the proof row); (2) MiniLM fine-tune; (3) ModernBERT fine-tune; (4) winner of 2 vs 3 + augmentation. The MiniLM run doubles as the learnability probe: if MiniLM's dev ad-token F1 < 0.5, something is wrong with data or projection — debug before training ModernBERT (checklist: label projection off-by-one, window/line mapping, class weights, silver label sanity on 3 episodes read by eye).

**Model selection rule (deterministic):** on dev, at each model's own §4.4 τ, pick the model with the lowest fused block-miss count; **if the difference is ≤ 1 point of block-miss rate, ship the smaller model.**

## 8. Metrics and targets

`score.py` in this repo is a verbatim port of `benchmarks/scripts/score.py` (same `COVER=0.5`, `RES=0.1`, same formulas) plus one new metric: **block-miss rate** = GT blocks with < 50% of their duration covered by final predictions, per episode. Block-miss is the metric that matches the lived complaint — ad-*time* removal can look fine while whole host-read blocks slip through.

Headline configuration = fused (lexical ∪ model). Final numbers on **gold** (test), τ and all tuning on dev.

| Metric (fused, gold) | Target |
|---|---|
| Content-preservation rate | ≥ 0.999 **and zero false-alarm blocks** (parity with lexical alone — non-negotiable; enforced by τ selection) |
| Ad-time removal | ≥ 0.97 (lexical alone: 0.952 held-out) |
| Block-miss rate | ≤ 1 missed block per 10 episodes |
| Boundary error p50 / p95 | ≤ 2 s / ≤ 8 s |
| Device latency (W8 bench, this Mac) | ≤ 45 s per 60-min episode (stretch ≤ 15 s) |
| Quantized artifact size | ≤ 160 MB (MiniLM fallback ≈ 35 MB) |

**Remediation rules if targets are missed at W7 (at most one pass each, in this order, then stop and report):**
1. Block-miss missed → enable/extend augmentation (if not already the winner) and retrain once.
2. Still missed → label 100 more episodes from W5's fetch list (spend permitting under the cap) and retrain once.
3. Precision constraint unreachable at any τ → raise the decode `minSec` from 8 s to 12 s and re-run τ selection once.
4. After these, freeze the best system, mark unmet targets ❌ in the final report with the failing blocks quoted (transcript excerpts), and finish the remaining work items anyway — a shipped bundle that beats lexical is still the deliverable.

## 9. Export and device benchmark

`export/export_coreml.py`: load the fine-tuned checkpoint with `attn_implementation="eager"`, wrap in a module returning logits only, trace with `torch.jit.trace` on a fixed `(1, W)` int32 `input_ids`/`attention_mask` example, convert with `coremltools.convert(..., inputs=[ct.TensorType(shape=(1, W), dtype=np.int32), ...], minimum_deployment_target=ct.target.iOS17, compute_units=ct.ComputeUnit.ALL)`. If tracing fails, try `torch.export` → `ct.convert`; consult current coremltools docs via WebFetch before deviating further. Quantize with `ct.optimize.coreml` linear 8-bit weight quantization; if W8 parity fails at int8, fall back to fp16 weights.

`coreml-bench/`: a Swift Package Manager **executable** (macOS, `swift run coreml-bench <mlpackage> <transcript.jsonl> <windowTokens> <stride>`) that: loads the compiled model (`MLModel(contentsOf:)` after `MLModel.compileModel`), re-implements §4.1–4.2 windowing/decoding (tokenizer: load the vendored `tokenizer.json` — implement just enough BPE/WordPiece lookup to tokenize, or pre-tokenize windows to a JSON file from Python and have Swift only run inference + timing; **the pre-tokenized route is the accepted default**, full Swift tokenization is not required for the benchmark), runs all windows of a 60-minute transcript, and prints wall-clock per episode plus `MLComputePlan`-reported compute-unit placement where available. M1 Pro ANE is an adequate proxy for the phone; **OPTIONAL (human):** repeat on a physical iPhone.

**W3 verdict rule (deterministic):** ModernBERT is the primary iff (a) conversion succeeds by any rung above and (b) benchmarked latency for a 60-min episode ≤ 45 s on this Mac. Otherwise the primary is MiniLM-L12 and ModernBERT is trained only as a distillation teacher (distillation = KL on token logits, temperature 2.0, α=0.5 blended with CE, same hyperparameters otherwise).

## 10. Shipped artifact contract (the only interface to the app)

`releases/adclassifier-v1/`:

```
AdClassifier.mlpackage    # fixed-shape token classifier, per §9
tokenizer/                # vendored tokenizer.json + config
config.json               # {schemaVersion:1, modelVersion:"v1", base:"<hf id>",
                          #  windowTokens, strideTokens, threshold, mergeGapLines:3,
                          #  minBlockSec:8.0, fusion:"union-never-veto",
                          #  metrics:{...gold numbers...}, trainedOnManifestSha,
                          #  promptSha, gitSha}
INTEGRATION.md            # exact §4.1–4.3 recipe with a worked example
sample/                   # one gold transcript + expected final blocks JSON
```

If the quantized bundle exceeds 50 MB, do not commit the `.mlpackage`; commit everything else plus a `MANIFEST.json` with the artifact's sha256 and local path, and say so in the final report. `coreml-bench` doubles as the reference implementation the app team reads. **This project never edits the app**; the app team's future acceptance test is: bundled sample in → expected blocks out, exact block boundaries.

## 11. Repository layout

```
ad-detection-model/
  README.md  pyproject.toml  Makefile  .gitignore   # ignore: data/** except data/manifests, models/**
  configs/            # label-prompt.txt + one yaml per training run
  src/admodel/        # schema.py corpus.py lexical.py labeler.py dataset.py
                      # augment.py train.py infer.py fuse.py score.py report.py
  export/             # export_coreml.py parity_check.py
  coreml-bench/       # SPM executable (§9)
  data/manifests/     # episodes.json labels-v1.json splits.json  (checked in)
  data/               # everything else gitignored; symlinks into ../benchmarks/data
  models/  releases/  reports/  tests/
```

Makefile targets: `sync corpus label-calibrate label train eval export bench release test`. Every artifact-producing module writes a JSON sidecar with `{gitSha, configHash, manifestSha, timestamp}`.

## 12. The work

### W1 — Scaffold and data plumbing
Create the §11 layout; `uv sync` must succeed. `schema.py`: readers for gold `ads.json`, gold `segments.jsonl`, top100 `manifest.json` + its transcript format (read one transcript file first to learn its shape), lexical `*.lexical.json`, and the `AnnotationExport` JSONL shape (§3). `corpus.py import-benchmarks` builds `episodes.json` (4 gold + 99 top100) and `splits.json` per §5, including the gold line-index verification and the gold-show-in-top100 check.
**Accept:** `make corpus` produces the manifests; `make test` passes a pytest suite that round-trips every reader on real files; `git status` shows no changes outside `ad-detection-model/`.

### W2 — Scoring harness, proven against the past
Port `score.py` verbatim (+ block-miss). `report.py` renders a markdown table per run. Score the lexical detector's stored outputs on the 4 gold episodes.
**Accept:** the harness reproduces ASSESSMENT2's gold-episode numbers (CPR 1.0000; ad removal ≈ 0.95, matching `benchmarks/data/analysis/lexical_baseline.json` / `lexical_loo.json` to within rounding — read those files for the exact expected values). Report: `reports/000-lexical-baseline.md`.

### W3 — Core ML export spike (before any training or spend)
Export **stock** ModernBERT-base and MiniLM-L12 with untrained heads per §9; build `coreml-bench`; benchmark both on a real 60-min top100 transcript (pre-tokenized-windows route).
**Accept:** `reports/001-export-spike.md` states, for each model: conversion rung reached, latency per 60-min episode, compute-unit placement, and the §9 verdict applied. This report fixes W7/W8's primary model.

### W4 — Labeling: calibrate, freeze, scale to the in-repo 99
Credentials check per §0 rule 2 (the one sanctioned stop). Implement `labeler.py` per §6 (load the `claude-api` skill first). (a) Calibrate on gold per §6, freeze `configs/label-prompt.txt`. (b) Label all 99 top100 episodes; run the verification pass; apply the lexical auto-flag rule. Write `labels-v1.json`.
**Accept:** `reports/002-labeling.md` with calibration scores per iteration, the frozen prompt sha, per-show flag counts, and actual spend; labels cover all 99 episodes.

### W5 — Corpus expansion to ~450 hours
Adapt (copy, don't edit) the fetch scripts: ~300 more episodes — chart ranks 100–250, the genre charts for comedy / true crime / sports / business / health, and 2–3 back-catalog episodes per already-included show. Transcribe on this Mac (resumable, `caffeinate`; ~6 h compute for ~300 h audio; ~25 GB under gitignored `data/`). Label with the frozen prompt (verification pass + flags included). Extend manifests; splits stay show-disjoint under the §5 hash rule.
**Accept:** manifests ≈ 400 episodes / ≈ 450 h; spend recorded; a scripted drift check re-scores 5 random newly-labeled episodes with the verification pass and reports agreement ≥ 0.9 block IoU-match rate against the first pass.

### W6 — Train
Implement `dataset.py`, `augment.py`, `train.py`, `infer.py` per §7 and §4; run the four rows in order, with the MiniLM learnability gate. Apply the §7 model-selection rule.
**Accept:** `reports/003-training.md` with the four-row table (dev token-F1, and decoded CPR / ad-removal / block-miss / boundary at each row's τ), the selected model named by the rule, checkpoint + sidecar saved under `models/`.

### W7 — Fuse, select τ, final gold evaluation
`fuse.py` per §4.3–4.4: select τ on dev, freeze, then run gold exactly once for: fused, lexical-alone, model-alone. Apply §8 remediation rules if needed (bounded).
**Accept:** `reports/004-final-eval.md` scoring every §8 target pass/fail, ablation table, τ and its dev false-alarm curve, and — for any missed block — the transcript excerpt of the miss.

### W8 — Export, quantize, verify, release
Export the selected model per §9; quantize; `parity_check.py` asserts decoded **blocks** (not logits) from torch vs Core ML are identical on all 4 gold episodes (if int8 breaks parity → fp16). Re-run `coreml-bench` on the shipping artifact. Assemble `releases/adclassifier-v1/` per §10, including `INTEGRATION.md` and the sample.
**Accept:** parity green; latency and size recorded in `config.json.metrics` and within §8 targets; `README.md` quickstart chains the whole pipeline via `make`; final report lists the two OPTIONAL(human) follow-ups and any ❌ targets with the §8 rule that was exhausted.

## 13. Sequencing

W1 → W2 → W3 → W4 → W5 → W6 → W7 → W8. W4 may run in parallel with W3 (they share nothing) once credentials exist. W6 must not start before W3's verdict and W4's frozen labels. Nothing after W2 may alter the metric definitions; nothing after W4a may alter the prompt; nothing after W7's τ freeze may touch dev or gold again except the W8 parity check.
