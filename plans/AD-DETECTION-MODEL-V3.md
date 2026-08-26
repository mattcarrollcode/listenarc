# ad-detection-model — implementation plan: v3, trained on podcast labels plus a SponsorBlock corpus

**Status:** Ready to implement · **Created:** 2026-08-26 · **Owner:** @mattcarrollcode

Self-contained work order. Every design decision is made — implement, don't re-litigate.

Produces **v3**: a released `adclassifier-v3` bundle trained on the existing 99-episode podcast corpus *plus* a new YouTube/SponsorBlock corpus, calibrated, and shipping the calibration block that `plans/AD-DETECTION-ENGINE.md` §4 requires.

All work is inside `ad-detection-model/`. **Do not modify `app/`** — v3 reaches the app as a release bundle through the adapter the engine plan defines. **Do not modify `benchmarks/`** — read it freely.

`plans/v3 Podcast Ad Dataset.md` is the detailed work order for the *data acquisition half* of this plan (§3). It is incorporated by reference and its 58 sections stand as written, with the amendments in §3.2 below.

---

## 1. What v2 got right and wrong, precisely

From `ad-detection-model/reports/016-final-report-v2.md`, measured, not recalled:

| | v2 |
|---|---|
| Novel-block recall (blocks lexical misses) | **0.62** |
| False alarms attributable to the model | **0** |
| Gold blocks found | 13 of 13 |
| Gold content wrongly skipped | **24.4 s across 4 episodes** |
| Boundaries exact | 10 of 13; 3 start early by 1.3 s, 7.6 s, 10.4 s |
| Release gate | **FAIL** — `fusedCprDev`, `goldCpr`, `zeroFusedFalseAlarmsDev` |

Two of those three failures were never the model's: fusion is a union, so lexical's own 5 dev false alarms and 0.9959 CPR make `zeroFusedFalseAlarmsDev` and `fusedCprDev` unreachable at any τ. **The one real failure is boundary over-extension**, and it has a clear cause.

**v2 is a token tagger.** It emits P(ad) per token over 512-token windows and decodes runs. Token-level labels near a boundary are inherently ambiguous — the model is asked to place a cut inside a sentence that is half sign-off and half ad read, and it is trained on labels that were themselves derived from block spans, so the supervision at the boundary is noise. Over-extension is the predictable result.

**That is the thing v3 changes.** Everything else about v2 was working.

---

## 2. Decisions (already made)

1. **The architecture is an open question, decided by a bake-off in §4.1 — not up front.** An earlier draft of this plan asserted that v3 must be a 128/32 windowed target classifier because token-level supervision causes v2's boundary over-extension. **That argument was wrong and is retracted.** See §2.1. The dataset is built architecture-neutral (§3.4) so the question can be answered with a measurement instead of an assertion.
2. **The base model is `sentence-transformers/all-MiniLM-L6-v2`**, as the dataset plan specifies. Smaller than v2's L12; the window is 128 rather than 512, so per-episode latency stays far inside budget (v2 measured 0.853 s per 60-minute transcript against a 45 s budget, with 4× the window).
3. **Two corpora, one label schema, kept separable.** The existing 99-episode podcast corpus (`data/manifests/labels-v2-*.json`) and the new SponsorBlock corpus are converted into the *same* window records. Every row keeps `source_label: "codex" | "sponsorblock"` so any result can be re-scored per source, and so a corpus can be ablated out without a rebuild.
4. **Podcast audio remains the evaluation authority.** SponsorBlock/YouTube is *training* signal. The release gate is scored on the podcast corpus and the four audio-verified gold episodes — never on YouTube. YouTube ads are not podcast ads: different read style, different placement, and SponsorBlock labels are crowd-sourced with their own boundary sloppiness.
5. **The output contract is per-line calibrated P(ad).** v3 windows are mapped to transcript lines by temporal overlap inside the Swift adapter. The engine never learns that v3 is windowed — see `plans/AD-DETECTION-ENGINE.md` §4.
6. **v3 does not decode.** Segment structure — where a block starts, stops, and whether it survives a quiet stretch — belongs to the engine's segmental decoder (`plans/AD-DETECTION-ENGINE.md` §W5), because it needs lexical evidence too and must apply to every model version. **v3's job is emissions that are well-calibrated line by line, nothing more.** See §2.2.
7. **The metric v3 is optimised for is per-line calibration, not block F1.** A model whose blocks look good under one decoder and fall apart under another is overfitted to that decoder. Report per-line reliability, and report block metrics only through the engine's decoder.
8. **v3 ships a calibration block or it does not ship.** `config.json` gains `calibration` (isotonic, fit on the calibration partition, never on train or test). Without it the engine treats v3's blocks as shadow-only, which defeats the point of the release.
9. **The gate is restated to be reachable.** v2's gate was partly impossible by construction. v3's gate is stated on the **model's own contribution**, not on the fused system — see §7.
10. **Determinism.** Seed 42 everywhere, inputs sorted before sampling, raw fetches cached immutably. A rebuild from cache must reproduce the same rows and IDs.
11. **`releases/adclassifier-v2/` is never modified.** v3 is a new sibling directory. The app can be pointed back at v2 by importing it.

### 2.1 Why the architecture is not pre-decided — a retraction

The case for switching to a 128/32 target classifier rested on three claims. All
three fail on inspection:

**The cited mechanism is architecture-independent.** Discarding boundary-straddling
supervision and applying a ±10 s `IGNORE` buffer is a good idea, and it is the
strongest idea in the dataset document — but nothing stops a token tagger from
masking boundary tokens out of its loss. That is standard practice. The win was
attributed to an architecture it does not belong to.

**The window classifier has coarser boundary resolution, not finer.** A 32-token
target at stride 16 quantizes boundaries to roughly 2.5 s. v2's three boundary
errors were 1.3 s, 7.6 s and 10.4 s. The design structurally cannot fix the
smallest of them, and adds a quantization floor v2 does not have.

**And the boundary error is probably not the model's.** `AdModelDetector.decode`
indexes `probabilities` **by line**, merges by line gap, and sets block edges to
`lines[run.start].start` / `lines[run.end].end`. v2's effective resolution is one
transcript line no matter how finely it tags tokens — and the engine contract
(`plans/AD-DETECTION-ENGINE.md` §4) keeps that true for v3. An ad starting
mid-line contributes the whole line, which matches a 1.3 s error. Errors of 7.6 s
and 10.4 s exceed a typical line and point at `mergeGapLines: 3` pulling in
preceding content lines. **Both are decode problems, and both live in the engine
plan.** No classifier swap addresses either.

There is also a real cost to the switch. A 128-token window holds ~124 content
tokens — roughly 95 words, ~38 s of speech — and its *target* is ~25 words. A
512-token window sees ~2.6 minutes. Ad reads run 30–90 s with the signal spread
across opener → body → CTA, so a 128-token window frequently cannot see the
opener and the CTA together. That long-range structure is much of what separates
"the host mentions a brand" from "the host is reading an ad."

What the window design genuinely buys is **data efficiency**: many more
independent labelled examples from the same audio, and explicit control of the
AD/CONTENT balance. On a corpus this small that is a serious advantage. It is
just not a boundary argument.

Hence: build the dataset so it can feed either, train both, and let the gate in
§7 decide.

### 2.2 What the app's biggest failure is, and why it is not v3's to fix

Replaying v2's dev predictions against ground truth (`plans/AD-DETECTION-ENGINE.md`
§1.3) found that **five ground-truth blocks, of 74, account for 37.8% of all
unskipped ad time.** They are long single-advertiser host-reads that get split
into two predicted blocks with a hole in the middle: coverage falls from 98–100%
when a long block is predicted once, to 32–59% when it is predicted twice.

That is `mergeGapLines: 3` at τ = 0.96 failing to hold a state, not a model that
cannot see. **95% of ads fit inside a single 512-token window** (median 35 s ≈
115 tokens; p95 115 s ≈ 375 tokens). Enlarging the context window is not the
lever, and a v3 that chased block-level metrics under the *existing* decoder
would be optimising against a broken measuring device.

So the split of responsibility is:

| Failure | Owner |
|---|---|
| Long blocks fragmenting mid-ad | Engine — `plans/AD-DETECTION-ENGINE.md` §W0, §W5 |
| 30.4% of sub-60 s blocks missed entirely | **v3** — a recall problem in the emissions |
| Boundaries 1–10 s early | Shared: line quantisation is engine-side; genuine early firing is v3's |

**The sub-60 s miss rate is v3's headline target.** It is the worst miss rate of
any duration band, it is a property of the emissions, and no decoder recovers a
block whose lines never score above threshold at all.

---

## 3. Part A — the corpora

### 3.1 The SponsorBlock corpus

Implement `plans/v3 Podcast Ad Dataset.md` in full: manifest, preflight, SponsorBlock fetch, transcript fetch, normalisation, AD/CONTENT/IGNORE timelines, tokenisation, 128-token windows, deduplication, sampling, validation, reports, `make run0-data`.

Its §57 completion checklist is the acceptance criteria for this half. Report its §58 statistics before proceeding to Part B.

### 3.2 Amendments to that document

Four, and only four:

1. **Paths.** It assumes a repo root; everything lands under `ad-detection-model/` instead — `ad-detection-model/config/run_0_videos.yaml`, `ad-detection-model/tools/data/…`, `ad-detection-model/data/run0/…`. Wire `make run0-data` into the existing `ad-detection-model/Makefile`, and use the existing `uv` environment rather than a new `requirements.txt`.
2. **Tokenizer.** It names `all-MiniLM-L6-v2`'s tokenizer. That is a `BertTokenizer` with the same 30,522 WordPiece vocabulary the Swift `WordPiece` already implements and has a parity test for (`app/Tests/WordPieceParityTests.swift`). **Confirm this before building windows** — assert vocab size and that `[unused1]`/`[unused2]` map to distinct real IDs (its §25 already demands the second check). If the vocabulary differs from `app/Dop/Resources/vocab.txt`, stop: the Swift tokenizer would have to change and that is a separate work order.
3. **Hard negatives are used, not just stored.** Its §30 says hard negatives are for later stress testing only. Include them in v3 training as `CONTENT`. Coffeezilla is *the* hard case — long-form commercial language that is not an ad — and it is exactly the class v2's over-extension gets wrong. Keep them in a separate partition file so the ablation is one flag.
4. **The stress-test partition also gets podcast hard negatives.** Add the 5 dev false alarms the lexical detector produces (`reports/016-final-report-v2.md`) as labelled `CONTENT`: hosts discussing YouTube viewing habits, a guest reciting their own website, a story about buying a domain name. These are the real-world negatives that matter, and they are already identified.

### 3.4 Keep the dataset architecture-neutral

The dataset document's 128/32 window layout is a *storage* choice, not a
commitment. Its §21–23 already produce **timestamped WordPiece tokens**, which is
the architecture-neutral representation both candidates need.

- Treat `data/processed/tokens/<id>.json` as the canonical artifact, and both
  window formats as derived views over it.
- `build_windows.py` gains `--format window128 | tagger512`. The first emits the
  document's layout unchanged. The second emits 512-token windows at stride 256
  with a per-token label array and a boolean mask, where `IGNORE` spans are
  masked out of the loss — the transferable idea from §2.1, applied to the
  tagger.
- Both formats share row IDs, partitions, dedup decisions, and sampling, so the
  two trainings differ **only** in architecture. Anything else and the bake-off
  measures the wrong thing.

### 3.3 Converting the existing podcast corpus

New `tools/data/build_podcast_windows.py`.

- Read `data/manifests/labels-v2-*.json` and the benchmark transcripts, and emit **the same window records** as the SponsorBlock pipeline: same 128/32/46 layout, same `IGNORE` buffers, same 0.80 overlap rule, same row-ID scheme, `source_label: "codex"`.
- Podcast transcripts have per-line times from `SpeechAnalyzer`, so token timestamps interpolate within a line exactly as §22 describes.
- **Preserve the existing splits.** The four gold episodes and the dev/test shows keep their v2 assignment. A show that is dev or test for v2 must not become train for v3, or every v2-to-v3 comparison is meaningless.

**Acceptance:** `validate_dataset.py` passes over the merged dataset, and its leakage checks are extended to assert no podcast show appears in more than one partition and no YouTube channel crosses partitions.

---

## 4. Part B — training

### 4.1 The bake-off

Train both candidates on identical data and score both against §7. The corpus is
small enough that this costs hours, not days, and it replaces the argument in
§2.1 with a number.

| | A — tagger512 | B — window128 |
|---|---|---|
| Base | `MiniLM-L12-H384` (v2's) | `all-MiniLM-L6-v2` |
| Window / stride | 512 / 256 | 128 / 16, 32-token target |
| Supervision | per-token, `IGNORE` masked from loss | per-target, boundary targets discarded |
| Output → lines | mean token P(ad) per line | duration-weighted mean of overlapping targets |

Ship whichever wins on `goldContentWronglySkipped` and `goldBoundariesExact`,
with `novelBlockRecall` not regressing. **If they tie, ship A** — it reuses v2's
proven export, windowing parity test, and Swift path, so its integration risk is
already retired.

Report both, including the loser. A bake-off with one row reported is an
assertion wearing a table.

New `tools/train_v3.py`, or extend the existing trainer if the shapes allow.

- Binary classification on the `[CLS]` representation. Class weighting or focal loss to handle the ~40/60 AD/CONTENT mix.
- **Report validation per source.** A single blended number hides the failure mode where YouTube dominates and podcast performance quietly rots.
- Early-stop on **podcast** calibration-partition loss, never on the blend. Decision 4.
- Log the confusion matrix on hard negatives every epoch. If hard-negative false positives climb while overall accuracy climbs, the model is learning "commercial-sounding" rather than "is an ad" — stop and rebalance.
- Devices: `mps|cuda|cpu`, matching the existing trainer's contract.

**Acceptance:** a training report at `reports/017-training-v3.md` with per-source metrics, per-epoch hard-negative confusion, and the chosen checkpoint justified against the calibration partition.

---

## 5. Part C — decode, calibrate, export

### 5.0 Emissions, not blocks

The reference implementation emits **one calibrated probability per line** and
stops. It does not threshold, merge, or apply a minimum duration — those moved
to the engine (decision 6). Keep v2's `decode` available for the parity tests as
the pinned reference, but it is no longer the product path.

### 5.1 Window → line probabilities

The reference implementation lives in Python (`src/admodel/infer.py`) and is what the Swift adapter is pinned to, exactly as v2's windowing was.

- Score overlapping 32-token targets at stride 16, so every token is covered by two targets.
- A **line's** probability is the duration-weighted mean of the calibrated probabilities of the targets overlapping it. Mean, not max: max is what over-extends, because one confident target drags a whole neighbouring line in.
- Emit one probability per line. That is the contract in `plans/AD-DETECTION-ENGINE.md` §4 and the boundary between the two plans.

### 5.2 Calibration

- Fit **isotonic regression** on the calibration partition only (Waveform for YouTube, the v2 calibration shows for podcasts). Never on train, never on test.
- Emit into `config.json` as `{"method": "isotonic", "knots": [[raw, calibrated], …]}`.
- **Verify calibration on the podcast test partition**: reliability curve, and expected calibration error. Report both. If ECE on podcasts is worse than 0.05, the model is not calibrated *for the domain that matters* and §7's gate fails.

### 5.3 Export

- Core ML export mirroring v2's: fixed `[1, 128]` `input_ids` and `attention_mask`, int32. **Bind the output by name and record that name in `config.json`** — v2 learned this the hard way with the traced name `var_918`.
- Parity test: Python and Core ML must agree on per-line probabilities for all four gold episodes to 1e-4, **and produce non-empty blocks.** v1's parity was green only because both sides produced nothing; that trap is documented and must not be re-entered.
- `config.json` carries `schemaVersion: 3`, `modelVersion: "v3"`, window/stride/target sizes, the calibration block, the output name, and honest `experimental` / `gatePassed` / `failedCriteria` stamps.

---

## 6. Part D — the Swift adapter

One file in the app, added under the engine plan's contract: `AdModelV3Adapter` implementing `AdModelAdapter`, plus a `schemaVersion == 3` case in `AdModelStore.makeAdapter()`.

- Windowing ported from the Python reference, with a parity fixture, exactly as v2's `WindowingParityTests` does.
- Applies the calibration knots.
- Returns per-line probabilities. **Nothing else in the app changes** — that is the test of whether the engine plan's §4 abstraction actually holds.

**Acceptance:** with the engine in place, importing `adclassifier-v3` through Settings → Developer switches the app to v3 with no policy re-tune and no rebuild.

---

## 7. The release gate — restated to be reachable

v2's gate was partly unreachable by construction. v3's is stated on what the model controls.

Scored on the **podcast** dev and gold sets, with the engine's policy fixed at whatever shipped with v2:

| Criterion | Threshold |
|---|---|
| `novelBlockRecall` — blocks lexical misses, found | **≥ 0.62** (do not regress v2) |
| `modelAttributableFalseAlarms` — dev false alarms beyond lexical's own 5 | **0** |
| `goldBlocksFound` | **13 of 13** |
| `goldContentWronglySkipped` | **≤ 8.0 s** (v2: 24.4 s — this is the criterion v3 exists to move) |
| `goldBoundariesExact` | **≥ 12 of 13** (v2: 10) |
| `podcastECE` — expected calibration error on the podcast test partition | **≤ 0.05** |
| `hardNegativeFalsePositiveRate` — Coffeezilla + the 5 known lexical false alarms | **≤ 0.02** |
| `shortBlockMissRate` — sub-60 s ground-truth blocks missed entirely | **≤ 0.15** (v2: **0.304**) |
| Coverage, 1–2 min band | **≥ 82.9%** (do not regress) |
| Coverage, 2–5 min band | **≥ 74.8%** (do not regress) |

Every block-level row is scored **through the engine's decoder with its policy
frozen**, so v3 and v2 are compared under identical decoding. Changing the model
and the decoder in the same measurement tells you nothing about either.

`shortBlockMissRate` is the criterion v3 most has to move — see §2.2.

Fused CPR and total fused false alarms are **reported, not gated** — they are dominated by lexical and no model choice can move them.

**If v3 misses `goldContentWronglySkipped`, it does not ship**, however good its recall. Over-skipping real content is the failure the user hears, and precision asymmetry is the standing rule.

---

## 8. Order of work

0. **Prerequisite, in the app repo:** `plans/AD-DETECTION-ENGINE.md` W0 and W6b. v3 cannot be scored fairly until the committed replay harness exists and the decoder question is settled, because otherwise every block-level number here is measured through the fragmenting decoder §2.2 describes. Emissions work (§3–§5) may proceed in parallel; the **gate in §7 may not be evaluated** until this lands.

1. §3.1 — the SponsorBlock corpus, through `make run0-data`. Report §58 statistics. **Stop and review** — the size and quality of that dataset decides whether Part B is worth running, and the source document says so.
2. §3.3 — convert the podcast corpus to the same window records; merge; validate leakage.
3. §4 — train **both** candidates (§4.1) on identical data, with per-source reporting.
4. §5 — decode reference, calibrate, export, parity.
5. §7 — score the gate. Write `reports/018-final-report-v3.md` with the same honesty as v2's: if it fails, say which criteria and which are the model's.
6. §6 — the Swift adapter, only once the gate passes.

## 9. What must be reported

Per `plans/v3 Podcast Ad Dataset.md` §58, plus:

- Per-source validation metrics (podcast vs SponsorBlock), never blended alone.
- The full τ / gate table, as v2's report did.
- Reliability curve and ECE on the podcast test partition.
- Hard-negative confusion, including the 5 known lexical false alarms individually.
- Both bake-off candidates' full results, including the loser's.
- Per-line reliability curves, which are what v3 is actually optimised for (decision 7).
- Per-duration-band coverage and miss rate, from the engine's replay harness, with the decoder policy stated and frozen.
- `shortBlockMissRate` against v2's 0.304 — the criterion §2.2 identifies as v3's own.
- An explicit statement of whether `goldContentWronglySkipped` improved on v2's 24.4 s. **That single number is the reason this plan exists** — and if neither candidate moves it, that is the finding: the boundary error was decode-side all along, and the fix belongs in `plans/AD-DETECTION-ENGINE.md`, not here.
