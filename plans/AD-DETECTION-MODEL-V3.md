# ad-detection-model — v3 outcome specification

**Status:** Outcome specification · **Created:** 2026-08-26 · **Owner:** @mattcarrollcode

**This document deliberately does not tell you how to build v3.** It specifies what v3 must achieve, how it will be measured, and what it may not do. Architecture, training data, corpus size, and training regime are yours to choose and yours to justify.

Where this document *is* rigid, it is rigid about **measurement integrity** — the frozen held-out set, the calibration discipline, the leakage checks, the honesty of the report. Those exist to stop a model grading its own homework. Everything else is method, and method is your call.

---

## 0. Why this plan has a different shape from the others

Two earlier versions of this document each named an architecture and told you to build it. The first asserted a 128/32 windowed classifier and justified it with a mechanism that turned out to be architecture-independent. The second retracted that and prescribed a two-way bake-off. Both were premature: **the evidence needed to make that choice does not exist yet**, and writing it down as settled twice in a row is good evidence that the author cannot make it from the armchair.

Meanwhile the one thing that *was* measured — replaying v2's predictions against ground truth — overturned the framing entirely (§2.2). That is the pattern: measurements moved this project, assertions did not.

So the genre changed. Set the target, fix the scale, and let whoever builds it work out what gets there.

**If you conclude the target is unreachable, or that v3 should not ship, say so with evidence.** That was v2's honest outcome and it was the right one.

---

## 1. The fixed contract

Five things you may not change. Everything not listed here is open.

1. **Output is one calibrated probability per transcript line.** Not blocks, not spans, not tokens. The engine (`plans/AD-DETECTION-ENGINE.md` §4) consumes `[Double]`, same count and order as the input lines, where 0.8 means an 80% chance that line is ad.
2. **You do not decode.** Thresholding, merging, duration handling, and segment structure belong to the engine's decoder, which must serve every model version and needs lexical evidence you do not have. See §2.2.
3. **It must run on-device.** Core ML exportable, ANE-friendly, and inside the budget in §4. A model that only works on a workstation has not solved the problem.
4. **Precision asymmetry.** Skipping real content is worse than playing an ad. Every trade-off in this document resolves that way, and the gate in §4 enforces it.
5. **Do not modify `app/`, `benchmarks/`, or `releases/adclassifier-v2/`.** v3 is a new sibling release. Read anything; write only under `ad-detection-model/`.

---

## 2. Where v3 sits, and what is already known

### 2.1 What v2 actually did

From `reports/016-final-report-v2.md` and a replay of `reports/015-final-eval-v2.json`:

| | v2 |
|---|---|
| Novel-block recall (blocks lexical misses) | 0.62 |
| Model-attributable false alarms | 0 |
| Gold blocks found | 13 of 13 |
| Gold content wrongly skipped | 24.4 s |
| Boundaries exact | 10 of 13 |
| **Sub-60 s ground-truth blocks missed entirely** | **30.4%** |
| Dev ad time actually skipped | 74.4% |

Two of v2's three failed gate criteria were unreachable by construction — fusion is a union, so lexical's own 5 dev false alarms dominate them at any threshold. That is a lesson about writing gates, and §4 is written to avoid repeating it.

### 2.2 The failure that is *not* yours

`plans/AD-DETECTION-ENGINE.md` §1.3 measured that **five ground-truth blocks, of 74, account for 37.8% of all unskipped ad time** — long single-advertiser host-reads that get split into two predictions with a hole in the middle. That is the decoder failing to hold a state, not the model failing to see: median ad 35 s ≈ 115 tokens, p95 115 s ≈ 375 tokens, so **95% of ads already fit in a single 512-token window.**

It is being fixed in the engine. **Do not optimise around it, and do not measure yourself through the old decoder** — you would be fitting to a broken instrument.

### 2.3 The failure that *is* yours

**30.4% of sub-60 s blocks are missed entirely.** Worst miss rate of any duration band, a property of the emissions, and no decoder recovers a block whose lines never score above threshold. This is the clearest single thing v3 exists to improve, though §4 does not require you to attack it any particular way.

---

## 3. Goal 0 — first, build a scale worth trusting

**The held-out test set is four episodes and thirteen blocks** (`data/manifests/splits-v2.json`: `everyday-things`, `indicator`, `p1-matt-tommy`, `waveform`). Every headline number v2 reported rests on it.

Thirteen blocks cannot distinguish a real 5-point improvement from noise. Since this plan hands you the method, it must not also hand you a scale you can move by luck. **Before training anything, expand the held-out evaluation set and freeze it.**

Requirements, not a recipe:

- Enough held-out ad blocks that the §4 gate is a measurement rather than a coin flip. State the number you targeted and why — a power calculation, a bootstrap CI on the metric, or an explicit argument. **Show the reasoning; the number is yours.**
- Labels must be **verifiable by someone who did not build the model**. Audio-verified boundaries (as the current four are) and SponsorBlock intervals both qualify. Labels produced by the same model family being trained do not.
- Spread across shows, ad categories, and the full duration range — including the 2–5 min host-reads, which are where the current corpus is thinnest (20 blocks in dev, 1 in test).
- Register it in `data/manifests/splits-v3.json` with a content hash, **before** any training run touches it.

**Once frozen, the test set is used exactly once, at the end.** Every intermediate decision comes from dev and calibration. If you look at test and then change something, it is no longer a test set — say so in the report and treat the result as dev.

---

## 4. The gate

### 4.1 Establish the baseline first

Absolute recall targets written today would be guesses, because the decoder is changing underneath. So the gate is **relative to a baseline you measure first**:

> **B0** = the frozen engine decoder + v2's emissions, scored on the frozen §3 test set.

Measure and record B0 before training v3. Everything below compares against it, with the decoder policy identical for both.

### 4.2 Primary objective

**Maximise the fraction of ground-truth ad time that gets skipped, subject to being no less safe than shipping no model at all.**

- `adRecall` = ground-truth ad seconds skipped ÷ ground-truth ad seconds
- `contentLoss` = content seconds skipped ÷ content seconds *(= 1 − content preservation rate)*

Report the **whole `adRecall` vs `contentLoss` curve**, not a point. A single operating point hides whether you found a better model or just a more aggressive threshold.

### 4.3 Ship criteria

| # | Criterion | Threshold |
|---|---|---|
| 1 | `adRecall` on the frozen test set | **≥ B0 + 0.05 absolute** |
| 2 | `contentLoss` | **≤ 0.0041** — the lexical-only floor. Never worse than shipping no model. |
| 3 | Content wrongly skipped before a true ad start, on audio-verified episodes | **≤ 8.0 s total** (v2: 24.4 s) |
| 4 | Blocks whose start is > 2 s early | **≤ 1 in 13**, or the same rate on a larger set (v2: 3 in 13) |
| 5 | Expected calibration error, per line, on held-out podcasts | **≤ 0.05** |
| 6 | Sub-60 s block miss rate | **≤ 0.15** (v2: 0.304) |
| 7 | Inference, 60-minute transcript, on-device | **≤ 5 s** |
| 8 | Release bundle size | **≤ 60 MB** (v2: 33 MB) |
| 9 | Hard-negative false-positive rate — commercial-sounding content that is not an ad | **≤ 0.02** |

Criteria 2, 3 and 4 are the safety criteria and are **not tradeable against 1**. A v3 that recalls more ads by clipping more sentences has failed, however good criterion 1 looks.

Every block-level criterion is scored **through the engine's decoder with its policy frozen and identical to B0's.** Changing the model and the decoder in one measurement tells you nothing about either.

### 4.4 Report but do not gate

Fused false-alarm count and fused content-preservation rate. Both are dominated by the lexical detector and no model choice moves them — that is exactly the mistake v2's gate made.

Also report, as diagnostics that should not silently regress: per-duration-band coverage, per-category performance (`hostReadSponsor`, `programmaticSpot`, `selfPromo`, `networkCrossPromo`), and per-show worst case.

---

## 5. Deliberately open

You choose, and you justify in the report:

- **Architecture.** Token tagger, windowed classifier, span model, something else. Any base model. Any context length. Any labelling scheme. The only constraints are §1 and criteria 7–8.
- **Corpus composition and size.** What data, how much, what mix, what balance, what augmentation.
- **Training regime.** Objective, schedule, class weighting, curriculum, ensembling.
- **Whether to use the existing 99-episode Codex-labelled corpus at all**, and how much to trust it. It is one labeller's output and it has been relabelled several times (`data/manifests/labels-v2-attempt*.json`). Treating it as noisy is legitimate; so is discarding parts of it, if you say which and why.
- **Whether the 2.9% of blocks over 3 minutes deserve special handling**, or whether the engine's decoder makes that moot.

`plans/v3 Podcast Ad Dataset.md` is **one worked approach, not a specification.** Its evaluation hygiene — IGNORE buffers around boundaries, deduplicating repeated sponsor reads, hard negatives, leakage checks — is well thought through and worth stealing. Its specific window geometry, its 36-video manifest, and its partition assignment are starting points you may change or ignore. **If you follow it, say why. If you deviate, say why.**

---

## 6. Data acquisition — you have authority, with rules

**You may go and get more data.** If error analysis says the model is weak on a category, a duration band, or a show format, go find more of it. You do not need permission for each acquisition; you need to record what you did.

YouTube transcripts plus SponsorBlock `sponsor` intervals are the intended source — cheap, timestamped, and labelled by people with no stake in this model.

Rules:

1. **Acquisition must be driven by a stated diagnosis.** Record the causal claim before fetching: *"dev error analysis shows sub-60 s programmatic spots are missed at 2× the rate of host-reads; adding N videos of category X to address it."* Data added without a diagnosis is how corpora become junk.
2. **Never acquire anything that touches the frozen test set** — no episode, show, or channel that appears there, and no video whose sponsor read is a near-duplicate of one in it. Run the cross-partition similarity check and report the result even when it is clean.
3. **Transcripts and SponsorBlock responses only.** Do not download audio or video.
4. **Cache raw responses immutably**, refetch only behind an explicit `--force`, and be polite to SponsorBlock's API — it is a free community service.
5. **Record provenance for every row**: source, retrieval date, label origin, and which diagnosis motivated it. A future reader must be able to ask "why is this in the corpus?" and get an answer.
6. **Deduplicate sponsor reads.** The same script read across twenty episodes is one training example wearing twenty hats, and it will inflate every number you compute.
7. **YouTube is training signal; podcasts are the authority.** Different read styles, different placement, crowd-sourced boundaries. The gate is scored on podcasts. If YouTube data improves YouTube performance and nothing else, it has not helped.
8. **Report the corpus you ended up with** — size, composition, sources, what you rejected and why.

---

## 7. Method discipline

The freedom in §5 and §6 is paid for here.

- **State the hypothesis before the experiment**, in `reports/`. What you expect, what would falsify it. An experiment that can only confirm is not an experiment.
- **Report failures.** Every architecture tried, every corpus that did not help, every number that moved the wrong way. A report with no negative results is a report with a filter on it.
- **Never fabricate a measurement.** If something was not run, write "not measured". This project has an explicit precedent (`plans/previous/PERFORMANCE-AND-FIXES.md` §5) where the honest answer was that the protocol could not be run as written, and that was the most useful finding in the document.
- **One shot at the test set**, per §3.
- **Calibration is fit on the calibration partition only** — never train, never test.
- **Determinism.** Seed everything, sort before sampling, hash the manifests. A rebuild from cache reproduces the rows.
- **"Do not ship" is a respected outcome.** If v3 misses the gate, report which criteria and which are actually the model's. Do not raise a threshold to make a number pass.

---

## 8. What to report

`reports/018-final-report-v3.md`, with:

1. **B0**, measured, with the decoder policy stated.
2. The frozen §3 test set: how it was built, how large, why that size, and the reasoning behind it.
3. **The architecture you chose and why**, with the alternatives you rejected and the evidence that decided it.
4. **The corpus you built**: composition, provenance, every acquisition with its motivating diagnosis, what you deduplicated, what you rejected.
5. The full `adRecall` vs `contentLoss` curve, not a point.
6. Every §4.3 criterion, pass or fail, with the number.
7. Per-line reliability curve and ECE.
8. Per-band, per-category, and per-show breakdowns.
9. Everything that did not work.
10. A recommendation: ship, do not ship, or ship shadow-only — and why.

---

## 9. Suggested first moves

Not requirements. If a different order serves better, take it and say so.

1. Establish **B0** (§4.1). Nothing can be judged before it exists.
2. Build the **frozen evaluation set** (§3) — it constrains everything downstream and is the least reversible decision here.
3. **Error-analyse v2 on dev**, by category, duration band, and show. The 30.4% sub-60 s miss rate is a summary statistic; find out what those blocks actually are before deciding what data or architecture would fix them.
4. Only then decide what to build.
