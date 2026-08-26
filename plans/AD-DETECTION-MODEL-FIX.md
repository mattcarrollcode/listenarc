# ad-detection-model — fixing the model so it actually detects ads

**Status:** Ready to implement · **Updated:** 2026-08-25 · **Owner:** @mattcarrollcode

Self-contained work order to replace the v1 corpus and model. Every decision, threshold, schema, and stopping rule is specified. Implement, don't re-litigate.

**Work happens inside `ad-detection-model/`.** Never create, edit, or delete anything under `app/` or `benchmarks/` (read both freely). Keep every v1 artifact — new outputs are `*-v2` files beside them, so the failure stays on the record.

**No API calls for labeling.** You label the corpus yourself by reading transcripts. There is no Anthropic API step in this plan, no `labeler.py` usage, and no spend. `src/admodel/labeler.py` and `offline_labeler.py` are v1 relics — do not call them.

---

## 1. What went wrong (established by inspection — do not re-derive)

v1 shipped a model that detects **nothing**: 0 of 13 blocks on gold, and 0 of 46 blocks on its own dev split, at the frozen τ=0.99. Below that threshold it is noise — 34 false-alarm blocks at τ=0.50. The three root causes, with evidence:

**1. Labels were seeded from the lexical detector's own output.** `reports/002-labeling.md` says labeling ran "using the frozen lexical spans as a review queue," and every rationale in `data/manifests/labels-v1.json` reads like this one:

> `"Codex offline evidence review; lexical evidence: youtube.com; slash premium; terms apply."`

The labeler reviewed lexical candidates. It never went looking for anything else.

**2. Twenty-nine of ninety-nine episodes are labeled as containing no ads at all.** These are top-100 chart podcasts; essentially all of them carry advertising. Those 29 episodes are the ones where lexical found nothing — so the corpus asserts, on ~30% of its mass, that unannounced host reads are *not ads*. That is not merely a missing signal; it is training the model to suppress precisely the class we need it to learn.

**3. The consequence is a degenerate model.** Trained mostly on "no ad here," it never becomes confident: it produces nothing above τ=0.99 anywhere, and garbage below. The v1 "all targets pass" verdict came entirely from the lexical floor inside the union fusion — `metrics.predictionBlocks.fused` in the release config is 100% `"category": "lexical"`.

**A fourth problem is structural, and it is why the failure went unnoticed:** the 4-episode gold set cannot measure what this project exists to improve. Lexical already scores 1.0000 content preservation and 1.0000 ad-time removal on it. Every v1 target was satisfiable by a model that does nothing. **The fix plan therefore has to build an evaluation set that can fail.**

---

## 2. The one idea this plan turns on

The model's only job is to find ad blocks **that the lexical detector misses** — unannounced host reads with no "brought to you by," no URL, no promo code. Everything below is organized around one measurable quantity:

> **Novel block** — a labeled ad block that the lexical detector does not find (IoU < 0.5 against every lexical block for that episode).

A corpus with no novel blocks cannot teach anything. A model that finds no novel blocks is worthless regardless of its other numbers. Novel blocks are counted at every stage, and they are the pass/fail criterion at three separate gates.

---

## 3. Ground rules for labeling

**You are the labeler.** You read transcripts and decide. Three rules make that trustworthy:

**Rule 1 — Lexical-blind.** While labeling an episode you must not look at that episode's lexical output. Do not open `benchmarks/data/analysis/top100/*.lexical.json`, do not run `src/admodel/lexical.py`, and do not read v1 labels (`labels-v1.json`) for the episode in hand. Comparison happens only after an episode's labels are written and checkpointed. If you break this rule, the corpus is contaminated in exactly the way v1 was — discard that episode's labels and redo it.

**Rule 2 — Exhaustive.** Read every line of every episode in order, in chunks of 200 transcript lines. No sampling, no jumping to "likely" regions. The ads you are hunting are the ones that do not announce themselves, so scanning for markers finds nothing new by construction.

**Rule 3 — Two passes per episode.** Pass A reads for content and marks obvious ad blocks. Pass B re-reads the same chunks asking only one question: *"is there a stretch here where the host is selling something without saying so?"* Record Pass B findings separately (`foundInPass: "B"`). An episode whose Pass B finds nothing anywhere is normal; a *corpus* whose Pass B finds nothing is a failed corpus.

### What is an ad

Taxonomy and edge rules are inherited verbatim from `benchmarks/ground_truth/ads.json` `_notes` — that file is the project's label standard. Restated:

**Mark as an ad block** when any of these hold:
- Second-person pitch for a product or service with an offer, URL, discount code, or purchase directive.
- A register shift into scripted delivery — different cadence or vocabulary, disclosure language, "our sponsor," "supported by."
- Host endorsement combining personal-use framing with a directive ("I've been using X for months — go to x.com").
- A programmatic spot: different voice or announcer, unrelated to the episode's topic, abrupt in and out.
- Cross-promotion for another show or a paid membership that includes a subscribe/join directive.
- A PSA occupying an ad slot — it displaces the same listener time.

**Do not mark:**
- Network idents ("X is a Y production") and show credits.
- Topical discussion of a company, product, or the hosts' own merchandise with no purchase directive and no sponsorship framing. *This is the error that destroys precision — the v1-era LLM flagged hosts discussing their own AirPods. When genuinely unsure, do not mark it.*
- Listener mail, guest introductions, and content teases without a purchase directive.

**Signals for unannounced reads** (Pass B's whole purpose — none of these are lexical patterns):
- An abrupt topic discontinuity followed, 60–180 s later, by a return to the previous topic.
- Product benefits enumerated in the second person ("you get," "it saves you").
- Price, discount, trial length, or shipping terms mentioned in passing.
- One brand named three or more times inside a short span alongside benefit language.
- A conversational hand-off ("before we get back to it…", "quick word…") with no formulaic opener after it.

**Boundaries.** `startLine` is the first line of the transition *into* the ad, including "we'll be right back." `endLine` is the last line before content resumes. Use only line indices as shown; seconds are derived from those lines.

### Ad-free episodes are nearly always a labeling failure

If an episode genuinely has no advertising, record `"adFree": true` with a one-sentence justification naming what you checked. **Hard check: if more than 10% of labeled episodes are ad-free, stop labeling and re-read three of them.** v1's 29% ad-free rate is the signature of the bug this plan exists to fix.

---

## 4. Data formats

Everything new lives beside the v1 files; nothing is overwritten.

`data/manifests/labels-v2.json` — one entry per episode:

```json
{"slug": "r001-the-daily-1200361736",
 "labeler": "sonnet-manual-read", "protocolSha": "<sha256 of §3 in this file>",
 "labeledAt": "2026-08-26T...", "adFree": false,
 "linesRead": 412, "passBFindings": 1,
 "blocks": [
   {"startLine": 15, "endLine": 29, "startSec": 86.28, "endSec": 152.22,
    "category": "hostReadSponsor", "advertisers": ["Progressive"],
    "announced": true, "foundInPass": "A", "confidence": 0.95,
    "rationale": "Quotes the transcript text that decided it — not a pattern name."}]}
```

Field rules that matter:
- `announced` — **true** if the block contains a formulaic opener or call-to-action (the kind of language a pattern matcher can see: "this message comes from", "dot com slash", "terms apply", "promo code"); **false** otherwise. You set this by reading, never by running the detector. This field is what makes corpus novelty measurable before any training.
- `foundInPass` — `"A"` or `"B"`.
- `rationale` — must quote or closely paraphrase actual transcript wording. A rationale that names a lexical pattern instead of transcript content is the v1 failure mode returning.

`data/manifests/novelty-v2.json` — written by tooling (W3), never by hand: per block, whether lexical finds it, and the resulting corpus counts.

`data/manifests/splits-v2.json` — `{"test": [...], "dev": [...], "train": [...]}` over **shows**, never episodes. Reuse v1's deterministic rule (sort show names, sha256 each, lowest 15% by hash → dev), with two additions: the 4 gold episodes stay in `test`, and any show appearing in both gold and top100 goes to `dev`, never `train`.

---

## 5. The work

### W0 — Reproduce the failure, then leave it on the record

**Goal.** Confirm the three root causes numerically so the retrain is aimed at real problems, and so a future reader can see what was fixed.

**Steps.**
1. Compute the **positive-token rate** of the v1 training set: build windows from `labels-v1.json` exactly as `dataset.py` does and report the fraction of tokens labeled 1. Expect it to be low. If it is under 2%, there is a label-projection bug on top of the label-quality problem — find it (candidate causes: line indices in labels not matching the transcript reader's line ordering; off-by-one between `startLine/endLine` inclusivity; windows built from a different transcript field than the one labeled).
2. Confirm from `labels-v1.json` that the 29 ad-free episodes are exactly the episodes where lexical found nothing.
3. Run the v1 model over the dev split at τ ∈ {0.5, 0.9, 0.99} and record blocks emitted by the **model alone** at each.

**Accept.** `reports/010-v1-postmortem.md` states the positive-token rate, the ad-free/lexical-empty overlap, the model-alone block counts, and — if found — the projection bug with the line of code responsible. No code changes yet.

---

### W1 — Labeling harness

**Goal.** A CLI that makes lexical-blind, resumable, exhaustive labeling mechanical.

**Where.** New `src/admodel/label_cli.py`; do not modify v1 modules.

**Steps.**
1. `uv run python -m admodel.label_cli next` — prints the next unlabeled episode's slug, total line count, and the first 200 lines rendered as `[<index>] <mm:ss> <text>`. `--chunk N` prints chunk N. It reads only the transcript file; it must be structurally incapable of printing lexical output or v1 labels.
2. `uv run python -m admodel.label_cli save <slug> <path-to-json>` — validates one episode entry against §4 (indices in range, `endLine >= startLine`, blocks non-overlapping and sorted, seconds derived from the referenced lines and matching within 0.05 s, `rationale` non-empty, `announced` present) and appends it to `labels-v2.json` atomically.
3. `uv run python -m admodel.label_cli status` — episodes labeled / remaining, block count, ad-free rate, Pass B count.
4. Reads both transcript shapes: gold `*.segments.jsonl` and the top100 transcript JSON (v1's `schema.py` readers already handle both — reuse, don't rewrite).

**Accept.** `make test` covers the validator (a block with a bad index, an unsorted pair, and a mismatched second all rejected). `status` on an empty `labels-v2.json` prints 0/99.

---

### W2 — Calibrate yourself against real ground truth

**Goal.** Prove your labeling matches audio-verified truth before spending effort on 99 episodes.

**Steps.**
1. Label all four gold episodes (`indicator`, `everyday-things`, `p1-matt-tommy`, `waveform`) under §3, blind — do not open `benchmarks/ground_truth/ads.json` first.
2. Score against `ads.json`: block match at IoU ≥ 0.5, plus boundary error on matches.
3. **Bar: block F1 ≥ 0.90 and boundary p50 ≤ 3 s.** Up to **3** attempts. Between attempts you may only refine your reading of §3's rules — write down what you got wrong (missed block? boundary drift? false positive on product chatter?) before the next attempt.
4. If the bar is not met in 3 attempts, stop and report. Do not label the corpus with a protocol you cannot calibrate.

**Accept.** `reports/011-calibration-v2.md` with per-attempt F1, boundary percentiles, and a list of every disagreement with `ads.json` and its cause. These four episodes remain the test set — the labels you produce here are calibration evidence only and must not enter training.

---

### W3 — Tranche 1: thirty episodes, then the corpus gate

**Goal.** Find out whether reading-based labeling produces novel blocks *before* labeling all 99.

**Steps.**
1. Label the first 30 top100 episodes (rank order) under §3, both passes, checkpointing after each episode.
2. Then — and only then — run `uv run python -m admodel.novelty` to write `novelty-v2.json`: for every labeled block, whether any lexical block for that episode reaches IoU ≥ 0.5 with it.
3. **Corpus gate. All three must hold:**
   - **≥ 30% of labeled blocks are novel** (lexical does not find them).
   - **≥ 0.5 novel blocks per episode** on average — i.e. at least 15 novel blocks across the 30.
   - **Ad-free rate ≤ 10%.**
4. If the gate fails, the labeling protocol is not working. One diagnosis pass: re-read three episodes that produced zero novel blocks and check whether Pass B was applied. Then one retry of those episodes. If it still fails, **stop and report** — the honest conclusion is that reading-based labeling reproduces lexical, and no retrain will help.

**Accept.** `reports/012-tranche1.md` with the three gate numbers, the novel-block count broken down by `announced` and `foundInPass`, and three verbatim transcript excerpts of novel blocks (evidence that they are real ads and genuinely unannounced).

---

### W4 — Tranche 2: the remaining 69, plus a consistency check

**Goal.** Complete the corpus and show the labeling is self-consistent.

**Steps.**
1. Label episodes 31–99 under the same protocol.
2. **Consistency re-label:** pick 5 already-labeled episodes at random (seed 42), re-label them from scratch without opening your previous labels, and score the two passes against each other at IoU ≥ 0.5. **Bar: block F1 ≥ 0.85.** Below that, your labeling is too noisy to train on — report and stop.
3. Re-run the W3 corpus gate over all 99 episodes; the same three thresholds apply.
4. Build `splits-v2.json` per §4.

**Accept.** `reports/013-corpus-v2.md` with final counts (episodes, blocks, novel blocks, ad-free rate, `announced` distribution), the consistency F1, and the split summary. `labels-v2.json` covers all 99 episodes.

---

### W5 — Retrain, with the projection bug proven absent

**Goal.** A model trained on the new corpus, with the data path verified rather than assumed.

**Where.** Reuse `dataset.py` / `train.py` / `augment.py`; add assertions.

**Steps.**
1. Point `dataset.py` at `labels-v2.json`. Add three hard assertions that fail the build, not warnings: (a) every block's line indices are in range for its transcript; (b) the positive-token rate of the assembled training set is **between 3% and 30%** — outside that range, stop and fix the projection; (c) at least 25% of training-set positive *blocks* are novel per `novelty-v2.json`.
2. Print the positive-token rate and novel-block share at the start of every training run; both go in the report.
3. Train MiniLM-L12 with v1's hyperparameters (`configs/`: lr 3e-5, 3 epochs, batch 16 × accum 2, weighted CE with inverse-frequency class weights capped at 5.0, fp32, seed 42, window 512 / stride 256). Then a second run with `augment.py` enabled.
4. **Learnability probe:** dev ad-token F1 must exceed **0.5**. Below that, something is still wrong with data or projection — debug before proceeding, do not tune around it.
5. ModernBERT stays out of scope; W3/W6 of the original plan recorded it hardware-blocked on this Mac.

**Accept.** `reports/014-training-v2.md` with the positive-token rate, novel-block share, per-run dev ad-token F1, and the decoded dev metrics. Checkpoints under `models/` with provenance sidecars.

---

### W6 — Evaluate on something that can fail

**Goal.** Measure the only thing that matters: novel-block recall, under a hard precision constraint.

**Steps.**
1. **Primary evaluation set** = the dev shows' episodes from `labels-v2.json` (never trained on). The 4 gold episodes are a **safety regression only** — lexical scores 1.0000 there, so they can prove the model breaks nothing, and can never prove it helps.
2. Metrics, computed with the existing `score.py` definitions (`COVER=0.5`, `RES=0.1`) plus:
   - **Novel-block recall** — of GT blocks marked novel in `novelty-v2.json`, the fraction the **model alone** detects at ≥ 50% coverage. *This is the headline number.*
   - **False-alarm blocks** for the fused system, which must be zero.
   - Content-preservation rate, fused, which must stay ≥ 0.999.
3. **τ selection — replaces v1's rule, which is what produced a silent model.** Over τ ∈ {0.50 … 0.99}: discard every τ with any fused false-alarm block on dev; among the survivors choose the τ with the **highest novel-block recall**; break ties toward the higher τ. **If no τ survives with novel-block recall > 0, the model has failed — say so and do not ship it.** Never raise τ merely to make false alarms disappear; a silent model is a failure, not a pass.
4. Re-run the gold safety regression at the chosen τ: fused CPR must be 1.0000 with zero false alarms and all 13 blocks still detected.

**Accept.** `reports/015-final-eval-v2.md` with the τ curve (false alarms *and* novel-block recall at each τ), the chosen τ, the headline novel-block recall, the gold regression, and — for every novel block the model missed — the transcript excerpt. A clear PASS or FAIL verdict against §6.

---

### W7 — Ship v2, or declare failure

**Ship only if all three hold** at the chosen τ:
1. **Novel-block recall ≥ 0.30** on the dev evaluation set — the model finds at least three in ten of the ads lexical misses.
2. **Zero fused false-alarm blocks** on dev *and* gold, with fused CPR ≥ 0.999.
3. Gold regression unchanged: 13/13 blocks, CPR 1.0000.

**If it ships:** export per v1's §9 recipe (`export/export_coreml.py`, int8, fp16 fallback if parity breaks), run `parity_check.py` for decoded-block equality on all four gold episodes, benchmark with `coreml-bench`, and assemble `releases/adclassifier-v2/` with the same file contract as v1 — but with a `config.json` whose `metrics` block records **novel-block recall** alongside the rest, and a `sample/` whose `expected.json` contains **at least one model-originated block**. v1's sample was all-lexical, which is why it could not detect a dead model; v2's must not repeat that.

**If it fails:** write the failure up plainly in `reports/016-final-report-v2.md` — the corpus numbers, the τ curve, and which of the three criteria failed. Do not raise τ, relax the false-alarm constraint, or fall back to reporting fused numbers that the lexical floor earned. A documented negative result is the correct deliverable, and the app plan (`plans/MODEL-INTEGRATION.md`) already assumes the model stays dark until a gate like this one passes.

---

## 6. Sequencing and stopping rules

| Order | Item | Stops the plan if… |
|---|---|---|
| 1 | W0 postmortem | — |
| 2 | W1 harness | — |
| 3 | W2 calibration | block F1 < 0.90 after 3 attempts |
| 4 | W3 tranche 1 + corpus gate | < 30% novel blocks, or < 0.5 novel/episode, after one retry |
| 5 | W4 tranche 2 + consistency | re-label F1 < 0.85 |
| 6 | W5 retrain | positive-token rate outside 3–30%, or dev ad-token F1 < 0.5 |
| 7 | W6 evaluation | no τ with novel-block recall > 0 |
| 8 | W7 release or failure report | — |

Commit per work item, prefixed `ADMFIX-W<n>:`. Every number quoted anywhere must appear in a checked-in report with the git SHA that produced it.

**Effort note.** W3 and W4 are the bulk of this plan: ~108 hours of transcript, roughly 1.3M tokens, read in ~200-line chunks across two passes. That is a long run by design — it is the work v1 skipped, and it is the only part of this plan that can create signal the lexical detector does not already have. Checkpoint after every episode so the run is resumable, and never batch-approve episodes to move faster.

## 7. Do not

- Do not look at lexical output, v1 labels, or `ads.json` for an episode you are currently labeling.
- Do not call the Anthropic API, `labeler.py`, or `offline_labeler.py`.
- Do not modify `benchmarks/scripts/lexical_detector.py`, `score.py`, or anything under `app/`.
- Do not overwrite v1 artifacts; v2 files sit beside them.
- Do not report fused metrics as evidence the model works — always report model-alone novel-block recall next to them.
- Do not raise τ to hide false alarms. A model that detects nothing has failed, however clean its precision looks.
