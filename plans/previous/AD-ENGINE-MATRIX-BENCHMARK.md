# ListenArc — a parser × model matrix benchmark for the ad engine

**Status:** Plan; not started · **Created:** 2026-08-27 · **Owner:** @mattcarrollcode

Baseline commit: `c778eaa`. Scope: new work under `benchmarks/matrix/`, read-only use of `ad-detection-model/` and `app/`. No change to `app/` in this plan — §9 (W8) is a written decision, not code.

Goal: run **every lexical-parser version against every model version through the production Swift engine**, on one frozen corpus, and produce a report that names the best combination *and shows why it wins* — which of the two layers found the ad, which one caused the content loss, and whether the pair is additive or redundant.

Every number below was measured on this machine on 2026-08-27, or read out of the repository at `c778eaa`. §11 lists what I could not verify.

---

## 0. Findings that motivate this, ranked

| # | Finding | Severity | Where |
|---|---|---|---|
| **M1** | **No published result describes the engine the app runs.** Reports 018/022/023 were all produced *before* lexical-v3 existed and *before* the pass-through policy shipped. | **Critical** | §1.1 |
| **M2** | The lexical input to the engine is a **single mutable path** (`engine-lexical.json`) that every bridge run overwrites. Today's copy disagrees with the frozen v3 evaluation and with today's detector. | **Critical** | §1.2 |
| **M3** | The two axes have **never been crossed**. `sponsorblock_benchmark.py` varies the model with the parser held fixed; nothing varies the parser at all. | **High** | §1.3 |
| **M4** | The model axis is **incomplete**: `v1-line-probabilities.json` covers 45 episodes, the others 57. v1 has never been scored against the hard negatives. | **High** | §1.4 |
| **M5** | A curve sweep under the shipped policy is a **no-op**: the sweeper varies `acceptLogOdds`, which the pass-through branch never reads. | **Medium** | §1.5 |

M1 and M2 are each independently sufficient to make the current numbers non-descriptive of the shipped app. That is the reason this benchmark exists, and it is also why W0 comes first.

---

## 1. Why this exists

### 1.1 The published comparisons predate both halves of what ships (M1)

Commit dates against report timestamps:

| Artifact | Written | Parser in the tree then | Policy in the tree then |
|---|---|---|---|
| `reports/018-final-eval-v3.json` | 2026-08-26 13:38 | lexical-v2 (`ed2e26a`) | `engine-v1`, semi-CRF |
| `reports/022-final-eval-v4.md` | 2026-08-26 17:07 | pre-v3 | `engine-v1`, semi-CRF |
| `reports/023-sponsorblock-only-model-benchmark.md` | 2026-08-26 20:24 | pre-v3 | `engine-v1`, semi-CRF |
| **lexical-v3 lands** (`709a5ae`) | **2026-08-26 21:14** | — | — |
| **pass-through lands** (`8c3e48f`) | **2026-08-27 10:27** | — | `engine-v1-passthrough` |

The app at `c778eaa` runs the lexical-v3 Swift port (`app/ListenArc/Sources/AdDetector.swift`, `version = "lexical-v3"`) under `engine-v1-passthrough` with model v3 at `threshold 0.88` (`app/ListenArc/Resources/AdModel/admodel-config.json`). **That pair has never been scored.**

The two policies are not a detail. Decoding the same probability cache and the current lexical file over the same 45 test episodes:

| Policy | Blocks | Tagged seconds | Lexical-sourced | Model-sourced |
|---|---:|---:|---:|---:|
| `engine-v1` semi-CRF (frozen output, 08-26 13:33) | 110 | 9,075.9 | 90 | 20 |
| `engine-v1-passthrough` (probe run, 08-27) | 153 | 6,105.8 | 43 | 110 |

More blocks, a third less audio tagged, and the provenance inverted. The two runs also differ in lexical input and engine revision (§1.2), so this is *motivation, not a result* — disentangling it is exactly what W0 and W4 do.

### 1.2 The lexical artifact is shared, mutable, and already stale (M2)

`v3_engine_bridge.prepare_engine_inputs()` always writes `data/generated/v3/engine-lexical.json`. Every run overwrites the last.

- Today's copy (2026-08-26 20:03) holds **44** lexical blocks across the 45 test episodes.
- The frozen `v3-engine-output.json` (13:33) contains **90** lexical-sourced fused blocks over the same slugs — so its input had at least 90.
- Re-running today's `lexical_detector.py` over the 41 YouTube test transcripts reproduces the committed file on **26** episodes and disagrees on **15**. Example: `VyzhFo-FmOw` has 4 lexical-sourced blocks in the frozen output and **0** from today's detector.

A matrix with four parser variants cannot share one path. Every cell gets its own immutable input file and a recorded sha (§5).

### 1.3 The axes have never been crossed (M3)

`src/admodel/sponsorblock_benchmark.py` maps `{v1,v2,v3,v4} → prediction artifact` and scores four rows. The parser is whatever `engine-lexical.json` happened to contain. There is no run anywhere in the tree where the parser is the independent variable — so no evidence exists on the question this plan asks: *does a better parser make the model redundant, or are they additive?*

### 1.4 The model axis has a hole (M4)

| Cache | Episodes | Lines |
|---|---:|---:|
| `v1-line-probabilities.json` | 45 | 128,882 |
| `v2-` / `v3-` / `v4-` | 57 | 137,997 |

v1 has no probabilities for the 12 hard negatives, so its false-alarm rate on ad-free audio is unmeasured. W3 closes this or v1 is reported as `not-measured` — never as zero.

### 1.5 The curve sweeper is inert under the shipped policy (M5)

`AdEngine.detect` branches on `policy.passthrough` (`AdEngine.swift:155`). The pass-through branch thresholds lines at `policy.decode.enterThreshold` (`AdEngine.swift:549`); `acceptLogOdds` is read only in the non-pass-through branch (`AdEngine.swift:338`). `run_engine_curves()` varies `acceptLogOdds`. Sweeping under `engine-v1-passthrough` therefore yields nine identical points. W7 selects the knob from the policy mode.

---

## 2. Decisions (already made)

1. **Two axes, twenty cells.** Parser ∈ {`none`, `v1`, `v2`, `v3`} × model ∈ {`none`, `v1`, `v2`, `v3`, `v4`}. `none`/`none` is kept as a control: it must emit zero blocks.
2. **Two policy modes, both run.** `engine-v1-passthrough` (what ships, primary) and `engine-v1` (semi-CRF, what every historical number used, secondary). 40 runs.
3. **One frozen corpus:** `data/manifests/splits-v3.json` `test` + `hard_negative`, gold from `data/manifests/v3-gold.json`. No new labelling, no new episodes.
4. **The headline slice is the 41 SponsorBlock-only episodes.** The 4 audio-verified podcast episodes are the parsers' fitted set (§4.2) and are reported separately, never pooled into the headline.
5. **The production Swift engine decodes.** Sources compiled from `app/`, exactly as `run_ad_engine_w7.py` and `v3_engine_bridge` already do. The benchmark never reimplements the decoder.
6. **The selection rule is written before the matrix runs** (§7) and is not edited afterwards.
7. **Lives in `benchmarks/matrix/`**, run inside the `ad-detection-model` uv environment (it needs `admodel.v3_evaluate` for scoring and torch only for W3).
8. **Historical parsers are vendored verbatim**, never re-implemented or "modernised" (§9 W1).

---

## 3. The matrix

Primary table, one per policy mode. Cell value in the report is the full metric set (§6); this sketch shows the shape.

| parser \ model | none | v1 | v2 | v3 | v4 |
|---|---|---|---|---|---|
| **none** | control (0 blocks) | | | | |
| **lexical-v1** | | | | | |
| **lexical-v2** | | | | | |
| **lexical-v3** | | | | **incumbent** | |

Parser provenance:

| id | Source | Commit | Character |
|---|---|---|---|
| `none` | — | — | Control; isolates the model's own output |
| `lexical-v1` | `benchmarks/scripts/lexical_detector.py` | `8e79591` (2026-08-24) | Two regexes (OPENER, CTA), grow + merge. Author's own caveat: patterns were written by reading the four podcast episodes |
| `lexical-v2` | same path | `ed2e26a` (2026-08-24) | ASR normalisation, typed evidence, edge seeds, nearby-corroboration |
| `lexical-v3` | same path at `HEAD` | `709a5ae` (2026-08-26 21:14) | Precision-first: explicit vs weak openers, URL demotion, self-promo and counterfactual vetoes. Ported to Swift as `AdDetector.swift` |

Model provenance: the four `releases/adclassifier-v{1..4}` bundles, decoded from their line-probability caches. Checkpoint↔version mapping is resolved and recorded in W3, not assumed.

---

## 4. Corpus and contamination

### 4.1 What the frozen manifest holds

| Partition | Episodes | Hours | Gold ad blocks |
|---|---:|---:|---:|
| `test` — YouTube/SponsorBlock | 41 | 67.01 | 76 |
| `test` — audio-verified podcasts | 4 | 3.31 | 13 |
| `hard_negative` — ad-free YouTube | 12 | 5.61 | 0 |
| **Total** | **57** | **75.93** | **89** |

### 4.2 The parser axis is contaminated on exactly four episodes

`indicator`, `everyday-things`, `p1-matt-tommy`, `waveform` are the episodes lexical-v1's patterns were written against, that lexical-v2 and v3 were tuned on, and that `benchmarks/golden/` uses as fixtures. Their 13 blocks are 15% of the gold. Pooling them into a parser comparison would reward memorisation.

So: **headline = the 41 SponsorBlock episodes** (clean for both axes — `sponsorblock_benchmark.py` already proves zero episode and zero show overlap with every model's training data). The four podcast episodes are reported as a separate *fitted-set* column, labelled as such. The 12 hard negatives carry the false-alarm gate.

### 4.3 The model axis inherits its existing checks

W4 re-runs the overlap assertions from `sponsorblock_manifest()` for all four model versions and refuses to score if any is non-empty.

---

## 5. Harness design

### 5.1 The seams already exist

The Swift runner takes lexical blocks and line probabilities as *files*:

```
ad-engine --root <repo> --manifest <engine-episodes.json> \
  --top100-lexical <lexical.json> --gold-lexical <lexical.json> \
  --policy <policy.json> --probabilities <probs.json> \
  --model-calibrated true --emit-model-only true --output <cell.json>
```

`LexicalRow` (`ad_engine_w7_main.swift:29–38`) declares `startLine`, `endLine`, `openerHits`, `ctaHits`, `commercialHits`, `evidence` as optional and defaults them at `:310`. **lexical-v1's output shape — which has no `commercialHits` and no `evidence` — decodes without any Swift change.** Nothing in `app/` is touched to run this matrix.

### 5.2 Immutability rules

- Each cell writes `benchmarks/matrix/generated/<policy>/<parser>-<model>/{lexical.json,engine.json,cell.json}`. No shared path, no overwrite of an `ad-detection-model` artifact.
- Each cell record carries: sha256 of the lexical file, probability file, policy file, engine-source concatenation, manifest, gold; the parser commit sha; the model checkpoint + calibration sha; the runner's wall-clock.
- A cell whose inputs cannot be pinned is recorded `status: "not-measured"` with the reason. It is never scored as zero.

### 5.3 Layout

```
benchmarks/matrix/
  README.md              how to run it
  REPORT.md              the deliverable (§8)
  run_matrix.py          W2–W5 driver
  parsers/lexical_v1.py  verbatim from 8e79591
  parsers/lexical_v2.py  verbatim from ed2e26a
  parsers/lexical_v3.py  thin re-export of benchmarks/scripts/lexical_detector.py
  parsers/PROVENANCE.json commit + blob sha256 per vendored parser
  fixtures/              lexical_baseline.json as committed at 8e79591 and ed2e26a
  test_matrix.py         deterministic tests (W1, W2, W4 acceptance)
  results/matrix.json    committed summary; per-cell blobs stay in generated/
```

`generated/` is gitignored. `results/matrix.json` and `REPORT.md` are committed.

Invocation, from `ad-detection-model/`:

```bash
uv run --offline python ../benchmarks/matrix/run_matrix.py all
```

plus a `matrix:` target in `ad-detection-model/Makefile` that wraps it, matching the existing stage convention.

---

## 6. What each cell measures

### 6.1 Metrics, reusing the frozen evaluator

From `admodel.v3_evaluate.evaluate_operating_point` and `v3_metrics`, per cell, per slice:

`adRecall` · `contentLoss` · `earlyContentSeconds` · `earlyStartRate` · `sub60MissRate` · `gtBlocks` / `predictedBlocks` · `ece` (model cells only; undefined for `model=none` and recorded as `null`, not 0) · hard-negative `episodeFpr` and `timeFpr`.

Cost columns, carried from the measured reports (`005-coreml-benchmark.json`, `018-v3-benchmark.json`, `021-v4-benchmark.json`): artifact bytes and 60-minute latency per model version; `0` for `model=none`. A version with no measured latency is `not-measured`, not estimated.

### 6.2 The toggle comes free

`Pipeline.swift:674` sets `emitModelOnly = modelIsCalibrated && AdModelSettings.skipModelBlocks`, and `:697` drops `source == .model` blocks when it is false. Fused blocks that include a lexical interval are unaffected either way. So running every cell with `--emit-model-only true` and then filtering `source == "lexical"` reproduces the **"Skip model-detected ads" = off** behaviour exactly, with no extra runs. Both variants are reported.

### 6.3 Attribution — the part that answers *why*

For each cell, over gold ad seconds and separately over wrongly-skipped content seconds, split the total four ways:

`lexicalOnly` · `modelOnly` · `both` · `neither`

computed from the block `source` field (`AdEngine.swift:227`: `includesLexical ? .detector : .model`) intersected with gold. This is what distinguishes "the model earned its 33 MB" from "the model re-found what the parser already had".

### 6.4 Interaction — is the pair additive?

Per cell, with recall measured on the 41-episode slice:

```
interaction(P,M) = adRecall(P,M) − adRecall(P,none) − adRecall(none,M) + adRecall(none,none)
```

Negative ⇒ redundant layers (the model finds what the parser finds). Near zero ⇒ additive. Positive ⇒ the union genuinely unlocks blocks neither finds alone. The same contrast is computed on `contentLoss`, where positive is the bad direction.

---

## 7. Selection rule — preregistered

Written before the matrix runs. Not edited afterwards; if it produces an unwelcome answer, the answer is reported.

**Gate** (on the 41-episode SponsorBlock slice, except where noted). Limits are `v3_evaluate.DEFAULT_GATE`, unchanged:

| Criterion | Limit |
|---|---|
| `contentLoss` | ≤ 0.0041 |
| `earlyContentSeconds` | ≤ 8.0 |
| `earlyStartRate` | ≤ 1/13 |
| `sub60MissRate` | ≤ 0.15 |
| `episodeFpr` on the 12 hard negatives | ≤ 0.02 |
| `ece` where a model is present | ≤ 0.05 |

**Rank** survivors by `adRecall` descending. Tie-break in order: (1) lower `sub60MissRate`, (2) smaller bundle bytes — a parser-only cell beats a model cell on a tie, (3) fewer predicted blocks at equal recall (less fragmentation), (4) the incumbent.

**Incumbent protection.** The incumbent is `lexical-v3 × model-v3` under `engine-v1-passthrough`. Adopt a challenger only if it clears the gate *and* beats the incumbent by **≥ 0.05 `adRecall`** with `contentLoss` no worse. That threshold is `DEFAULT_GATE.adRecallGain`, reused deliberately. Otherwise the recommendation is "keep what ships", stated as a result.

**If nothing clears the gate:** report the Pareto frontier on (`adRecall`, `contentLoss`), name the binding constraint for every cell, and recommend the frontier point with the lowest `contentLoss`. Do not relax a limit to manufacture a winner.

---

## 8. The report

`benchmarks/matrix/REPORT.md`, and it must answer *why*, not just *which*:

1. **Result up front** — the winning combination, its metrics, and whether it beats the incumbent under the §7 rule.
2. **The two matrices** — 20 cells each, pass-through and semi-CRF, headline slice.
3. **Attribution table** (§6.3) for the winner, the incumbent, and the best parser-only cell. If `modelOnly` seconds are small, say plainly that the model is not paying for its bundle.
4. **Interaction table** (§6.4) across all cells, with the redundancy/additivity call.
5. **Why each loser loses** — for the three worst gate failures, name the failure mode with a concrete episode and timestamp from the trace, not an adjective. Expected candidates, from what the existing reports already show: v1's 0.4096 recall, v2's 889 s of early content, v4's hard-negative FPR.
6. **Policy effect** — the same cell under both policies, and what pass-through costs or buys (§1.1).
7. **Fitted-set column** — the four podcast episodes, labelled as contaminated for the parser axis (§4.2), never pooled.
8. **Cost** — bundle bytes and latency per winning combination; the `parser=v3, model=none` row is the zero-MB reference.
9. **Caveats and non-reproductions** — everything W0 could not reproduce, stated as such.
10. **Reproduction** — exact commands, every input sha, machine and OS versions.

---

## 9. Work items

### W0. Establish what is reproducible before adding anything
Re-run the existing SponsorBlock-only benchmark through the new harness with its own archived inputs and compare cell-for-cell against `reports/023-sponsorblock-only-model-benchmark.json`.
**Accept:** either the four rows reproduce exactly, or a written statement of each discrepancy with its cause and a newly pinned baseline. Do not proceed on the assumption that the old numbers are re-derivable — §1.2 predicts at least one will not be.

### W1. Vendor the historical parsers
Extract `lexical_detector.py` from `8e79591` and `ed2e26a` verbatim into `parsers/lexical_v1.py` and `parsers/lexical_v2.py`; record commit and blob sha256 in `PROVENANCE.json`; add `parsers/lexical_v3.py` as a re-export of the frozen `benchmarks/scripts/lexical_detector.py` (do not copy it — it must stay the single source shared with the Swift port).
**Accept:** `test_matrix.py` shows v1 reproduces `lexical_baseline.json@8e79591` exactly (9 blocks: indicator 2, everyday-things 2, p1-matt-tommy 2, waveform 3) and v2 reproduces `lexical_baseline.json@ed2e26a` exactly (13 blocks: 2/3/4/4) on the four podcast transcripts. No edits to vendored source beyond the module docstring.

### W2. Parser sweep
For each of the four parser settings, emit one immutable lexical file covering **all 57 episodes**, running the detector over both transcript sources (`data/normalized/v3/transcripts/<slug>.json` for YouTube, the benchmark transcript for the four podcasts). Never read `data/analysis/lexical_baseline.json` as an input — regenerate, or a v3-era artifact leaks into a v1 cell.
**Accept:** 4 files × 57 slugs, each with a sha; `parser=none` is an explicit empty-ads file, not a missing one; a per-parser block-count summary is printed.

### W3. Complete the model axis
Resolve the checkpoint↔release mapping for v1–v4 from `releases/adclassifier-vN/config.json` and `models/*/training.json` and record it. Reproduce each existing probability cache bit-exactly from its checkpoint; then extend v1 to the 12 hard negatives (§1.4).
**Accept:** four caches × 57 episodes × 137,997 lines, each with checkpoint and calibration sha. Any version that cannot be reproduced is recorded `not-measured` with the reason and is carried through the matrix as such — never silently re-derived from a different checkpoint.

### W4. Run the cells
Compile the engine once per policy mode, then run 20 cells per mode. Assert the §4.3 overlap checks before scoring. Record wall-clock and every input sha per cell.
**Accept:** 40 cell files; the `none`/`none` control emits zero blocks under both policies; re-running any cell reproduces its output sha.

### W5. Score and attribute
Score each cell with `evaluate_operating_point` on three slices (41 SponsorBlock, 4 fitted podcasts, 12 hard negatives), both toggle variants (§6.2), plus attribution (§6.3) and interaction (§6.4).
**Accept:** `results/matrix.json` with every cell, slice, and variant; `ece` null rather than 0 for `model=none`.

### W6. Select and write the report
Apply §7 mechanically, then write §8.
**Accept:** the report names the binding constraint for every gate failure and contains no metric that is not in `results/matrix.json`.

### W7. Curves for the finalists only
Top three cells plus the incumbent, nine thresholds. Vary `decode.enterThreshold` under `engine-v1-passthrough` and `acceptLogOdds` under `engine-v1` (§1.5).
**Accept:** the nine points differ under both policies. Nine identical points means the wrong knob was swept — fail the step rather than publishing a flat curve.

### W8. Decision record — no code
One section in `REPORT.md`: which model to bundle, whether the parser stays at v3, whether pass-through stays on, and whether "Skip model-detected ads" should default differently. If the answer is "change nothing", say that.

**Order:** W0 → (W1 ∥ W3) → W2 → W4 → W5 → W6 → W7 → W8.

---

## 10. Cost

Measured on this machine, 2026-08-27:

- `swiftc -O` over the five engine sources plus the two harness files: **10.7 s**, once per policy mode.
- One decode cell over the 45 test episodes: **24.8 s** → ≈ 31 s for all 57.
- Parser sweep: seconds per parser over the whole corpus (pure Python regex).

So W4 is ≈ **21 minutes** for 40 cells, and W7 ≈ **19 minutes** for 4 finalists × 9 thresholds. W3 is the only step with an unknown cost: it needs torch inference for v1 over the 12 hard negatives, and bit-exact reproduction runs for the other three caches. Everything else is cheap enough to re-run on demand — which is the point, given §1.2.

---

## 11. What I could not verify

- **Whether report 018's numbers are reproducible at all.** Its lexical input no longer exists on disk (§1.2) and the detector that produced it was never committed in that state. W0 will settle it; the honest expectation is that it is not reproducible and that report 023 becomes the parity target instead.
- **Why the committed `engine-lexical.json` differs from today's lexical-v3 on 15 of 41 episodes.** It was written at 20:03 on 2026-08-26, 71 minutes before `709a5ae`, from an uncommitted intermediate. The intermediate is not recoverable, so the difference is attributable but not explainable line by line.
- **The v1 checkpoint↔release mapping.** `models/minilm`, `models/minilm-aug`, and `models/minilm-aug-v2` all exist; the Makefile pins only `minilm-aug-v2 → v2`. W3 resolves it from the release configs rather than guessing.
- **The four audio-verified episodes include `waveform`**, which the v3 corpus rules exclude from the YouTube corpus entirely. It is in the frozen `test` partition as an audio-verified row. Reported, not silently dropped.

---

## 12. Deliberately out of scope

- No new corpus, no new labels, no re-training. The matrix scores what exists.
- No changes to `app/`, to `benchmarks/scripts/lexical_detector.py`, or to any `ad-detection-model` artifact. The lexical parser is frozen and shared with the Swift port; a matrix that edits its subject is not a benchmark.
- No new lexical-v4. If the report shows the parser is the binding constraint, that is a finding and a follow-up plan, not a step here.
- No device benchmarking. Latency and bundle size are carried from the existing measured reports.
