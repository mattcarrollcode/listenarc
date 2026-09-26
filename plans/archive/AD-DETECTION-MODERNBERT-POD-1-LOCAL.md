# ModernBERT + episode timing on a Runpod Pod — Phase 1: local preparation

Status: **implemented** and committed to `main` as `b75f6f1`, September 25,
2026. Bundle that commit for training (Phase 2). This phase needs no Runpod account, volume, Pod or spend.
It ends with code and tests that pass locally and a frozen source commit.

Implementation notes (where the code differs from the text below):

- The runtime config's `schemaVersion` is 2 for timed candidates and carries
  `timeFeatures {schema, digest, count}`; `artifact_digest` is unchanged because
  it already binds the config file's hash.
- `transcriptAssetDuration` is not carried by library transfer or sync. A
  transcript that arrives that way runs with timing absent until re-transcribed.
- Test 6 (interrupted vs uninterrupted) interrupts at an optimizer step with a
  tiny random ModernBERT; the Pod `resume-check` repeats it with the real model.
- Test 7 is `python -m text_ads.diagnostic <dir>` plus the opt-in Swift test
  `ModernBERTTimedSmokeParityTests` (set `LISTENARC_MODERNBERT_TIMED_DIAGNOSTIC_DIR`).
- New modules: `time_features.py`, `source.py`, `bundle.py`, `devreport.py`,
  `diagnostic.py`; new Swift: `AdDetectionCore/ModernBERTTimeFeatures.swift`.

Phases:

1. **This file** — model, data, training-speed, app and Pod-script changes, tested locally.
2. [Prepare the launch](AD-DETECTION-MODERNBERT-POD-2-PREPARE.md) — source
   bundle and Pod settings (no network volume; state lives on the Pod's volume disk).
3. [Pod training](AD-DETECTION-MODERNBERT-POD-3-TRAIN.md) — rent one A40 Pod,
   pilot, run the staged campaign.
4. [Return and release](AD-DETECTION-MODERNBERT-POD-4-RETURN.md) — bring the
   model to this laptop, grade it, and record it in the GitHub repo.

## Estimated cost

Prices from the Runpod console on September 25, 2026. GPU times are estimates
until the Phase 3 pilot measures them; the plan re-estimates and asks for
approval before Stage A and again before Stage B.

| Phase | What is billed | Estimate (mid, range) |
| --- | --- | --- |
| 1. Local preparation | nothing | $0 |
| 2. Prepare the launch | nothing (the 60 GB volume disk is billed with the Pod) | $0 |
| 3. Pod: setup + pilot | A40 at $0.49/h, ~1 h | ~$0.50 |
| 3. Pod: Stage A (2 runs) | A40, ~14 h (8–27 h) | **~$7** ($4–14) |
| 3. Pod: Stage B (3 runs, only if gate passes) | A40, ~20 h (11–39 h) | **~$10** ($5–19) |
| 4. Return and release | Pod time to build the archive (minutes); transfer and GitHub release assets are free | < $0.50 |
| 3. Pod: idle between stages | A40 while you review the gate, a few hours | ~$1 |
| **Total** | | **~$19** (~$10–35) |

Detail and assumptions: [Phase 3 §2](AD-DETECTION-MODERNBERT-POD-3-TRAIN.md#2-cost-and-time-estimate).
If the gate stops the campaign after Stage A, the total is ~$10.

The [training plan](../../docs/ad-model/training-spec.md) still governs data,
decoding, safety and release requirements; this adds timing inputs and waives
none of it. This supersedes the text-only [A100 Pod handoff](AD-DETECTION-MODERNBERT-RUNPOD.md)
and reuses its scripts (`setup-runpod.sh`, `train-runpod.sh`, `text_ads/runpod.py`).

## 1. Objective

Establish a **timing-aware baseline**: fine-tune every parameter of
ModernBERT-base (pinned revision `8949b909ec900327062f0ebf497f51aef5e6f0c8`)
plus the three dense heads and a timing MLP, with each word's position in the
episode as a model input. No frozen layers, LoRA, adapters, quantized training or
previously fine-tuned weights. A single text-only run is kept as an ablation to
measure what timing contributes.

"Timestamp and runtime" means, per ASR word: `t` = the word's start in the
original episode audio, `D` = the duration of that exact decoded audio asset.
They are not the playback cursor, wall-clock time, publication date or a
chunk-relative offset.

### Why timing is in the baseline

Training role only (793 episodes; human32 not read):

| Evidence | Value |
| --- | --- |
| Ad share of time, first / last 10% of episode | 16.4% / 12.8% |
| Ad share of time, deciles 2–9 | 3.0–7.6% |
| Episodes with an ad starting in the first 2 min | 72% |
| Episodes with an ad ending in the last 2 min | 63% |
| Mid-roll starts | broad: mostly 10–45 min, peak 15–35 min; 15–75% of runtime |
| Ad-free episodes | 123 (16%) |

Start and end are strong priors; the middle is a broad bump, not a fixed
schedule across shows (roles are show-disjoint, so per-show schedules cannot be
learned). The 16% ad-free episodes are why the edge prior gets its own safety
check (§7.8).

## 2. Fixed data and final grader (unchanged rules)

- Only the preserved 1,000 transcript/final-annotation pairs from 399 shows.
  Frozen show-disjoint roles; eligible counts after exclusions are
  **793/99/100** (8 excluded). `data.py:118` checks the pre-exclusion
  800/100/100 membership; `runpod.preflight` checks 793/99/100. Keep both.
- No SponsorBlock, new episodes, new labels or synthetic examples. Unit-test
  fixtures never enter fitting or reported metrics.
- The 32 manually reviewed episodes are the final grader only — never training,
  selection, calibration, checkpoint ranking or feature-design feedback. They are
  a historically exposed regression benchmark, not a pristine holdout.
- The Pod restores only what `corpus.validate_training` needs:
  `human32/manifest.json`, `SHA256SUMS.json` and `human32/transcripts/*`
  (already enforced by `runpod.extract_training_archive(benchmark=True)`).

## 3. Timing feature contract

### Duration source (audited)

Corpus `duration_seconds` is sample-exact (e.g. `3190.4914375`) and bound to
`audio_sha256`: decoded frames / sample rate of the transcribed file — the same
computation as `AVAudioFile` in `Transcription.swift:134`. Range 30–16,587 s.
`D − last word end` exceeds 20 s for 5% of episodes, so never substitute the last
word's end for `D`. Eligibility already guarantees finite `0 ≤ start ≤ end ≤ D`
for every training word (`data.py:165-178`, `corpus.py:77`).

### Vector (float32, per word, fixed order)

| Index | Feature | Definition (C = 86400) |
| --- | --- | --- |
| 0 | elapsed | `log1p(clamp(t, 0, C)) / log1p(C)` |
| 1 | runtime | `log1p(clamp(D, 0, C)) / log1p(C)` |
| 2 | relative position | `clamp(t / D, 0, 1)` |
| 3 | remaining | `log1p(clamp(D − t, 0, C)) / log1p(C)` |
| 4 | available | 1 |

- Features 0 and 3 give fine resolution at the start and end (the first 2 minutes
  span 0–0.42 of feature 0's range; likewise the last 2 minutes for feature 3).
  Feature 2 carries mid-episode position; the MLP in §4 turns it into bumps.
- **One absent state:** if `D` or `t` is not a finite value from the exact
  transcribed asset (`D > 0`, `t ≥ 0`), or `t > D + 1 s`, the whole vector is five
  zeros. No partial "elapsed but no duration" mode: training data never
  exhibits it. `C` is a fixed constant; the corpus never reaches it.
- Every subword token of a word repeats that word's vector. Special and padding
  tokens get zeros. Overlapping windows produce identical vectors for a word.

### Timing dropout

On 10% of training episodes per epoch, replace every vector of that episode with
the absent state. Decide per `(seed, epoch, episode_id)` via the hash in §5.3.
No dropout during evaluation; evaluate the all-absent state separately.

## 4. Architecture: timing MLP added at the embeddings

A head-level concatenation would reduce to `w_text·h + w_time·z(t)`, an additive
bias that cannot change how text is read. Instead timing enters before the
encoder, so every attention layer can combine it with the text:

```
e = backbone.embeddings.tok_embeddings(input_ids)              # [B,T,768]
e = e + time_mlp(time_features)                                # Linear(5,64) -> GELU -> Linear(64,768)
hidden = backbone(inputs_embeds=e, attention_mask=mask)        # through embeddings.norm/drop
```

- `time_mlp`: first layer default init; **last layer weight and bias zero**. The
  timed model is numerically identical to text-only at step 0, and the last
  layer's gradient is nonzero immediately. ~50k parameters; the nonlinearity lets
  it form non-monotone shapes (e.g. more ads 15–35 min in).
- Heads remain `Linear(768,1)` with the existing init.
- Test on pinned `transformers==4.56.2`: the `inputs_embeds` path with zero
  timing equals the `input_ids` path (same norm/dropout, SDPA).
- `ModernBertAdModel(..., timing: bool)`; the ablation uses `timing=False` and the
  current two-input signature. New artifact schema `modernbert-time-v1`; strict
  loading; a checkpoint of the wrong schema fails.
- Full-parameter check: `train.py:718` already passes `model.parameters()` to
  AdamW once. Add an assert that every parameter `requires_grad`, record
  total/trainable counts and a parameter-name hash, and in the tiny smoke test
  assert finite nonzero gradients and changed values for embeddings,
  early/middle/last encoder blocks, `time_mlp` and all heads (check `time_mlp`'s
  first layer after two updates: its gradient is zero until the last layer moves).

## 5. Python changes (`ad-detection-model/`)

### 5.1 Features and windows
- New `text_ads/time_features.py`: `word_vector(t, D)` and `episode_vectors(episode)`.
- `windows.py`: `Window.time_features` built from the existing `indices` mapping;
  zeros for special/pad.
- **Window cache:** tokenize and window every episode once per run into a
  versioned cache (hash-bound to transcript, tokenizer, window policy, timing
  schema and source). Today every epoch re-runs `catalog.episode()` — which
  hashes and validates each episode twice (`eligibility` and `_payload`) — and
  re-tokenizes it. Timing dropout is applied at batch time, not in the cache.

### 5.2 Model, predict, export, grade
- `model.py` per §4. `predict.py` and the training step pass `time_features` when
  the model is timed.
- `export_coreml.py`: third input `time_features` float32 `[1,T,5]`; FP32 first
  (existing FP16 export missed parity). `export_checkpoint` reads the schema.
- `package.py`: bump `schemaVersion`; runtime config records the timing schema
  version and digest; include both in `artifact_digest`.
- `grade.py` (`_load_model`, `_predict_episode`, `_development_example`): load the
  timed schema and pass `time_features`, so Mac calibration and human32 grading
  run the same model as training.

### 5.3 Training (`train.py`)

Correctness:
- **Commit identity without git:** `train.py:714` and `runpod.preflight` run
  `git rev-parse HEAD`. The Pod receives a `git archive` (no `.git`, no GitHub
  credentials; Phase 2), so read the commit from `SOURCE-RECEIPT.json` and fall
  back to git only locally.
- `_package_receipt` source list (`train.py:475`): add `time_features.py`; add
  architecture, timing schema and microbatch to `config`.
- **Seed independence:** episode order uses `Random(seed + epoch)` and window
  order `seed ^ epoch ^ ep_hash` (`train.py:775,790`). Because 20260924 is even,
  seed 20260925 epoch k replays seed 20260924 epoch k+1 (20260926: k+2). Use
  `int.from_bytes(sha256(f"{purpose}|{seed}|{epoch}|{eid}").digest()[:8])` for
  `episode-order`, `window-order`, `timing-dropout`. No run has finished an
  epoch, so nothing is invalidated.

Speed (same objective and effective batch; results differ only by float rounding):
- **Microbatching:** `_run_window` does one 2,048-token window per forward. Stack
  `m` consecutive windows (same order as today) per forward, `m` ∈ {1,2,4,8,16}
  dividing the effective batch of 16; the pilot picks the largest that fits
  (A40 has 48 GB). Windows are already padded to 2,048. **Loss fix:**
  `masked_loss` averages over all supervised tokens in the batch; compute each
  window's mean first, then sum and divide by the effective batch, exactly as the
  current one-window loop does. Test: `m=1` and `m=4` give the same gradients.
- **No per-window sync:** accumulate loss on-device; call `.item()` only at log
  intervals.
- **Fused AdamW** on CUDA (`fused=True`); keep `_optimizer_to_device` handling.
- **Checkpoint cadence 2,048 windows** (was 512): ~6 instead of ~25 saves of
  ~1.8 GB per epoch to the Pod's volume disk. A crash or Pod restart loses at most
  ~2,048 windows (minutes; measured in the pilot).
- **Checkpoint rotation:** `_atomic_torch` copies the whole checkpoint to
  `.previous.pt` on every save. Rotate with `os.replace(path, previous)` then
  `os.replace(temp, path)`; `_load_checkpoint` already falls back to `previous`.
  Keep `preserve_previous` after a fallback resume.
- **One validation pass:** `_selection_loss` and `_selection_metrics` each run
  every window of the 99 selection episodes. Merge into one pass computing loss
  and dense logits together.
- **Resume overhead:** reuse the immutable `label-counts.json`, `split-audit.json`
  and window cache on resume instead of recomputing them.
- **Optional, decided by the pilot:** `attn_implementation="flash_attention_2"`.
  Two-thirds of ModernBERT's layers use 128-token local attention, which SDPA
  computes as full 2,048² attention with a mask. Adopt only if a wheel exists for
  the pinned torch/CUDA on the A40 (Ampere, supported by FA2) and the pilot shows
  ≥1.3× speedup. Export and Swift keep the current attention path (same math).

Telemetry: every progress event gets `event_time_utc`, run ID, epoch,
window/update counts, loss, learning rate, GPU memory, windows/s, last durable
checkpoint and its age. Persist accumulated training/validation seconds across
resumes.

### 5.4 Campaign (`campaign.py`)

Recipe `modernbert-timing-campaign-v1` adds an `architecture` dimension
(`timed` = baseline, `text` = ablation). Shared settings: effective batch 16,
BF16, weight decay 0.01, 5% warmup, clip 1.0, ≤5 epochs, patience 2. Both start
from the pinned public backbone; the timed model is never initialized from text
weights. Runs execute one at a time on one A40 Pod (the GPU type is recorded
in the recipe; all runs use the same type).

**Stage A — baseline and ablation (2 runs)**

| Run | Architecture | Seed | Learning rate |
| --- | --- | --- | --- |
| A1 | timed (baseline) | 20260924 | 1e-5 |
| A2 | text (ablation) | 20260924 | 1e-5 |

**Gate after Stage A:** continue only if A1 meets the selection safety
constraint (content loss ≤ 0.0005) and passes the edge check (§7.8). If A1 is
worse than A2 on content loss or ad-time recall, report it prominently, but it
does not stop the campaign. If the gate fails, stop and report; do not redesign
features using development results and retry within this campaign.

**Stage B — baseline learning rate and seeds (up to 3 runs, timed only)**

| Step | Runs | What it does |
| --- | --- | --- |
| B1 | 1 | Timed, lr 2e-5, seed 20260924. Compare with A1; the better is the selected learning rate. |
| B2 | 2 | Timed, selected learning rate, seeds 20260925 and 20260926. |

Campaign maximum: **5 runs**. Result: three timed seeds at one learning rate and
a same-seed text ablation. `campaign.py` records each stage and the gate decision
in the campaign receipt, pauses after Stage A (`--stage A` / `--stage B`), and
refuses to start Stage B without a passed gate. `selected_run` is chosen among
timed runs only; `finalize.py` rejects a text-ablation run as the selected run.

## 6. App changes (before any costly training)

The only production ModernBERT call site is `Pipeline.swift:929`, plus the two
harness runners in `ModernBERTDensePrediction.swift` (172, 310). Detection runs
on a finished transcript, so there is no streaming case.

- **Duration provenance:** the pipeline passes `episode.duration`, which is also
  written by RSS (`AddPodcast.swift:125`), the player (`Player.swift:399`) and
  sync/transfer. Persist a `transcriptAssetDuration` next to the transcript at
  `Pipeline.swift:509` (with `transcriptCheckpointAsset`) and pass only that. If
  absent or the asset identity differs, use the absent state.
- **Feature builder** in `AdDetectionCore` (next to `ModernBERTDenseInference`):
  mirror §3 exactly in Float32, emitting `[1,T,5]` per window.
- **Adapter** (`CoreMLModernBERTModelAdapter.swift:47-54`): currently requires
  every input to be int32 and names `input_ids`/`attention_mask`
  (+ optional `position_ids`). Allow `time_features` float32 `[1,T,5]` only when
  the runtime config declares the timing schema; reject mismatches both ways.
- `ModernBERTRuntimeConfig`: decode the timing schema version/digest.
- Harness receipts: add timing schema, timing vector hash and duration provenance.

## 7. Local acceptance tests (all before Phase 2)

1. Feature golden vectors shared by Python and Swift: first/last word, `t = D`,
   `t` slightly over `D` (≤1 s clamped, >1 s absent), missing `D`, non-finite
   values, subwords, specials/padding, overlapping windows.
2. Zero-init equivalence: timed logits equal text-only logits on a real window.
3. Tiny full-parameter test: gradients and updates in all named groups; old
   two-input checkpoints are rejected by the timed loader and vice versa.
4. Seed test: different seeds give different episode orders at every epoch.
5. Microbatch equivalence: `m=1` vs `m=4` gradients match within tolerance on
   CPU, including a short final accumulation group.
6. Interrupted vs uninterrupted CPU run (tiny limits, killed mid-epoch) produce
   identical weights and history after resume.
7. Export a diagnostic timed model (untrained `time_mlp`) with three inputs;
   PyTorch ↔ Core ML FP32 logit parity at 2,048 tokens; Swift parity harness
   passes with identical decoded spans.
8. **Edge check implemented:** on ad-free development episodes, wrongly skipped
   content seconds inside the first and last 2 minutes, reported per run next to
   overall content loss. Gate threshold: no more than the overall content-loss
   constraint applied to that edge time.
9. Local CPU smoke of `train.py` with `--train-limit 1 --selection-limit 1` for
   both architectures. (On this 16 GB M1 Pro, full-context MPS training measured
   73 s/window from memory pressure, so the Mac is not a training target.)

## 8. Pod scripts (reuse and generalize the existing A100 handoff)

- `runpod.preflight` (`runpod.py:101`): replace the "exactly one A100" check with
  a declared GPU allowlist from the recipe (default `A40`; allowed fallbacks in
  Phase 3 §1), still one GPU, not MIG, BF16 required. Keep CUDA 12.8, Python
  3.11/3.12, pinned versions, 793/99/100 and the `/workspace` mount check.
  Lower free-space requirement to 40 GiB (volume disk is 60 GB).
- `runpod.benchmark` (`runpod.py:149`): sweep microbatch sizes and SDPA vs FA2
  for the timed model, report seconds/window, peak memory, one merged validation
  pass, checkpoint save/load seconds, and projected hours and dollars per run
  and per stage at a price passed on the command line.
- `runpod.ready`: require the benchmark and a smoke of **both** architectures
  from the current source hashes.
- `train-runpod.sh campaign`: `--stage A|B`, still under `flock`; run it inside
  `tmux` so an SSH disconnect doesn't stop training. Add
  `train-runpod.sh status` (last progress line, current run, checkpoint age,
  GPU utilization) for checking from the laptop over SSH.
- `setup-runpod.sh`: install into `.venv-runpod` under `/workspace` (the volume
  disk, which survives Pod restarts); extract `source.tar.gz` and verify it against
  `SOURCE-RECEIPT.json` before anything else.
- `runpod.export` (`runpod.py:241`): replace the hard-coded four-run check with
  the run list from the campaign receipt (Phase 4 §2).
- Tests in `tests/test_runpod.py` for the allowlist, stage gating, receipt-based
  commit identity and variable run counts.

**Phase 1 done:** all tests in §7 and §8 pass locally and the source tree is
committed. Freeze that commit as the campaign's source pin.
