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

1. **v3 is a windowed target classifier, not a token tagger.** Per `plans/v3 Podcast Ad Dataset.md` §24–28: a 128-token window is `[CLS] · 46 left · [unused1] · 32 target · [unused2] · 46 right · [SEP]`, and the label describes **only the 32 target tokens**. Boundary-straddling targets are `DISCARD`ed at training time rather than taught as noise, and a ±10 s `IGNORE` buffer around every sponsor edge keeps ambiguous supervision out of the training set entirely. This directly attacks the one failure that was v2's.
2. **The base model is `sentence-transformers/all-MiniLM-L6-v2`**, as the dataset plan specifies. Smaller than v2's L12; the window is 128 rather than 512, so per-episode latency stays far inside budget (v2 measured 0.853 s per 60-minute transcript against a 45 s budget, with 4× the window).
3. **Two corpora, one label schema, kept separable.** The existing 99-episode podcast corpus (`data/manifests/labels-v2-*.json`) and the new SponsorBlock corpus are converted into the *same* window records. Every row keeps `source_label: "codex" | "sponsorblock"` so any result can be re-scored per source, and so a corpus can be ablated out without a rebuild.
4. **Podcast audio remains the evaluation authority.** SponsorBlock/YouTube is *training* signal. The release gate is scored on the podcast corpus and the four audio-verified gold episodes — never on YouTube. YouTube ads are not podcast ads: different read style, different placement, and SponsorBlock labels are crowd-sourced with their own boundary sloppiness.
5. **The output contract is per-line calibrated P(ad).** v3 windows are mapped to transcript lines by temporal overlap inside the Swift adapter. The engine never learns that v3 is windowed — see `plans/AD-DETECTION-ENGINE.md` §4.
6. **v3 ships a calibration block or it does not ship.** `config.json` gains `calibration` (isotonic, fit on the calibration partition, never on train or test). Without it the engine treats v3's blocks as shadow-only, which defeats the point of the release.
7. **The gate is restated to be reachable.** v2's gate was partly impossible by construction. v3's gate is stated on the **model's own contribution**, not on the fused system — see §7.
8. **Determinism.** Seed 42 everywhere, inputs sorted before sampling, raw fetches cached immutably. A rebuild from cache must reproduce the same rows and IDs.
9. **`releases/adclassifier-v2/` is never modified.** v3 is a new sibling directory. The app can be pointed back at v2 by importing it.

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

### 3.3 Converting the existing podcast corpus

New `tools/data/build_podcast_windows.py`.

- Read `data/manifests/labels-v2-*.json` and the benchmark transcripts, and emit **the same window records** as the SponsorBlock pipeline: same 128/32/46 layout, same `IGNORE` buffers, same 0.80 overlap rule, same row-ID scheme, `source_label: "codex"`.
- Podcast transcripts have per-line times from `SpeechAnalyzer`, so token timestamps interpolate within a line exactly as §22 describes.
- **Preserve the existing splits.** The four gold episodes and the dev/test shows keep their v2 assignment. A show that is dev or test for v2 must not become train for v3, or every v2-to-v3 comparison is meaningless.

**Acceptance:** `validate_dataset.py` passes over the merged dataset, and its leakage checks are extended to assert no podcast show appears in more than one partition and no YouTube channel crosses partitions.

---

## 4. Part B — training

New `tools/train_v3.py`, or extend the existing trainer if the shapes allow.

- Binary classification on the `[CLS]` representation. Class weighting or focal loss to handle the ~40/60 AD/CONTENT mix.
- **Report validation per source.** A single blended number hides the failure mode where YouTube dominates and podcast performance quietly rots.
- Early-stop on **podcast** calibration-partition loss, never on the blend. Decision 4.
- Log the confusion matrix on hard negatives every epoch. If hard-negative false positives climb while overall accuracy climbs, the model is learning "commercial-sounding" rather than "is an ad" — stop and rebalance.
- Devices: `mps|cuda|cpu`, matching the existing trainer's contract.

**Acceptance:** a training report at `reports/017-training-v3.md` with per-source metrics, per-epoch hard-negative confusion, and the chosen checkpoint justified against the calibration partition.

---

## 5. Part C — decode, calibrate, export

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

Fused CPR and total fused false alarms are **reported, not gated** — they are dominated by lexical and no model choice can move them.

**If v3 misses `goldContentWronglySkipped`, it does not ship**, however good its recall. Over-skipping real content is the failure the user hears, and precision asymmetry is the standing rule.

---

## 8. Order of work

1. §3.1 — the SponsorBlock corpus, through `make run0-data`. Report §58 statistics. **Stop and review** — the size and quality of that dataset decides whether Part B is worth running, and the source document says so.
2. §3.3 — convert the podcast corpus to the same window records; merge; validate leakage.
3. §4 — train, with per-source reporting.
4. §5 — decode reference, calibrate, export, parity.
5. §7 — score the gate. Write `reports/018-final-report-v3.md` with the same honesty as v2's: if it fails, say which criteria and which are the model's.
6. §6 — the Swift adapter, only once the gate passes.

## 9. What must be reported

Per `plans/v3 Podcast Ad Dataset.md` §58, plus:

- Per-source validation metrics (podcast vs SponsorBlock), never blended alone.
- The full τ / gate table, as v2's report did.
- Reliability curve and ECE on the podcast test partition.
- Hard-negative confusion, including the 5 known lexical false alarms individually.
- An explicit statement of whether `goldContentWronglySkipped` improved on v2's 24.4 s. **That single number is the reason this plan exists.**
