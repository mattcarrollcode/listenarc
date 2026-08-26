# ListenArc — implementation plan: integrating the learned ad detector

**Status:** Ready to implement · **Updated:** 2026-08-25 · **Owner:** @mattcarrollcode

Self-contained work order for wiring `ad-detection-model/releases/adclassifier-v1` into the iOS app. Every design decision is made; implement, don't re-litigate.

**Do not edit anything under `ad-detection-model/`.** That project is finished and its outputs are read-only inputs here. Copy what you need into `app/`.

---

## 0. Read this before planning any work

**The shipped model currently detects nothing, and would hurt if naively enabled.** This is not a reason to skip the integration — it is the reason the integration is built behind a gate. The evidence, all from the model project's own reports:

| Finding | Source |
|---|---|
| On the 4 gold episodes the model alone found **0 of 13** ad blocks (ad-time removal `0.0000`, block-miss `13/13`) | `reports/004-final-eval.md` |
| Every block in the "fused" gold result carries `"category": "lexical"` — the model contributed zero blocks to the headline numbers | `releases/adclassifier-v1/config.json` → `metrics.predictionBlocks.fused` |
| At the frozen threshold τ=0.99 the model still produced **3 false-alarm blocks on dev**, and `flaggedNoZero: true` records that *no* threshold in the 0.50–0.99 grid reached zero false alarms | same file → `metrics.devSelection` |
| Training labels were not independently produced: W4 ran offline with **no API calls**, "using the frozen lexical spans as a review queue", and its calibration row is a "frozen gold lexical replay" scoring F1 1.0000 against itself | `reports/002-labeling.md`, `reports/006-final-report.md` |
| The final report states it plainly: "The fused result therefore proves safety and packaging, not learned recall improvement on held-out gold." | `reports/006-final-report.md` |

The root cause is label provenance. The plan called for Claude Opus 5 to label a silver corpus independently; that step was executed offline against lexical-derived spans instead, so the model was trained to imitate the lexical detector. A student of the lexical detector cannot, by construction, find the ads the lexical detector misses — which was the entire purpose of the project.

Two consequences that shape everything below:

1. **The 32 MB artifact must not ship to users in this state.** It would add download size and inference time for zero detections, while carrying a measured tendency to flag content the lexical detector correctly leaves alone.
2. **The bundled acceptance test cannot detect this.** `releases/adclassifier-v1/sample/expected.json` contains two blocks, both `"category": "lexical"` — the sample passes identically whether the model runs or is absent entirely. Do not treat it as proof the model works; use it only as a fusion/plumbing regression test (W6).

**Therefore this plan builds the integration in full but ships it dark.** The Swift runtime, tokenizer, fusion, and pipeline stage are all model-version agnostic and will be needed by whatever model eventually earns its place. The model is loaded from a developer-installed file, never from the app bundle, until the §6 gate passes on evidence.

---

## 1. What the artifact actually is

Verified by inspection today. These are the facts the Swift code must match exactly.

| Property | Value |
|---|---|
| Base model | `microsoft/MiniLM-L12-H384-uncased` (ModernBERT was recorded hardware-blocked in W3/W6) |
| Core ML inputs | `input_ids` shape `[1, 512]` **int32**, `attention_mask` shape `[1, 512]` int32 |
| Core ML output | **`var_918`**, shape `[1, 512, 2]` — raw traced name, not a friendly one; bind to it by name and treat a rename as a breaking change |
| Tokenizer | `BertTokenizer`, **WordPiece**, lowercase, vocab 30522, shipped as both `tokenizer.json` and `vocab.txt` |
| Window / stride | 512 / 256 tokens |
| Decode constants | τ `0.99`, `mergeGapLines` 3, `minBlockSec` **12.0** (raised from 8.0 by the W7 remediation rule) |
| Fusion | `union-never-veto` |
| Artifact size | `AdClassifier.mlpackage` 32 MB, tokenizer 936 KB |
| Measured latency | 0.853 s per 60-minute transcript, 47 windows, M1 Pro, mostly ANE-resident (291 ANE ops / 17 CPU) |

Budget context: the on-device transcription this feeds from runs ~91 s per 60-minute episode, and the model inference budget is ≤ 45 s. At sub-second on an M1 Pro, even a several-times-slower phone lands far inside budget. **Latency is not a risk here; value is.**

**One subtlety that will otherwise waste a day.** `INTEGRATION.md` says to prepend `"\n"` to each line before tokenization. With a BERT WordPiece tokenizer, whitespace is stripped during pre-tokenization and produces no token, so that prefix is a no-op — it cannot carry line boundaries. Line boundaries survive only because §4.1 tokenizes **each line separately** and concatenates, recording the token→line mapping as it goes. Implement it that way and ignore the `"\n"`.

---

## 2. Where this lands in the app

Current shape of the relevant code (all under `app/Dop`):

| File | Role today |
|---|---|
| `Sources/AdDetector.swift` | The lexical detector. **Never modify it** — precision 1.000 depends on it being a literal port of the Python. |
| `Sources/Pipeline.swift` | `process(_:)`: download → transcribe → `AdDetector.detect` → insert `AdSegment`s → `.ready` → chapters. Also `redetect(_:)` and `reprocess(_:from:)`, both of which delete segments filtered by `source == .detector`. |
| `Sources/Models.swift` | `enum SegmentSource: Int { case detector = 0, user }`; `AdSegment` with `source`, `evidence`, `confidence`, `override`. |
| `Sources/Player.swift` | `AnnotationExport.build` — exports `predictions` filtered to `source == .detector`, plus user annotations and transcript windows. This is the evidence channel the §6 gate depends on. |
| `Views/AnnotationView.swift` | Shows detected segments with evidence strings; user marks missed ads / rejects false ones. |

**Stage placement:** model inference runs inside `process(_:)` as stage 3b — after `AdDetector.detect`, before `episode.processing = .ready`. Ads gate playback, so they must be complete before an episode is presented as ready; chapters stay after `.ready` as they are today. Sub-second inference does not justify a second async stage.

---

## 3. Decisions (already made)

1. **The model never vetoes or shrinks a lexical block.** Fusion is union only. A model block overlapping or abutting (gap ≤ 1.0 s) a lexical block merges with it and may extend it; a model block alone becomes its own segment. This is the one invariant that makes shipping the model safe at all.
2. **A new `SegmentSource` case, `model = 2`.** Raw-value enums extend safely (unknown raws already fall back to `.detector`), and provenance is required so reprocessing can clear model output and the gate can tell model blocks from lexical ones. Adding a case means auditing every `source == .detector` filter — see W5.
3. **The model file is never in the app bundle in Phase A.** It is discovered at `Documents/models/AdClassifier.mlpackage`, compiled to `.mlmodelc` on first use and cached. Absent file ⇒ the stage is skipped silently and the app behaves exactly as it does today. Bundling happens in W8, only after the gate passes.
4. **Shadow mode is the default and the only mode in Phase A.** Model blocks are persisted with `source == .model` but **excluded from playback skipping** and clearly labeled in the annotation UI. `Episode.activeAdSegments` — which the player snapshots — must keep returning lexical + user segments only, until a single settings flag flips.
5. **Constants come from a config file shipped beside the model, not from Swift literals.** Parse `config.json` for `windowTokens`, `strideTokens`, `threshold`, `mergeGapLines`, `minBlockSec`. A retrained model changes these; recompiling the app to track them is a trap.
6. **Tokenizer parity is a test, not a hope.** A Swift WordPiece implementation that silently diverges from Python produces different windows, different line probabilities, and different blocks. W2 ships a fixture-based parity test or the integration does not proceed.
7. **No backend.** Everything above is on-device, consistent with R6.

---

## 4. Work items

### W1 — Model runtime scaffolding (no inference yet)

**Goal.** The app can find, compile, and load a Core ML ad classifier if one is installed, and reports what it found.

**Where.** New `Sources/AdModel/AdModelStore.swift`.

**Steps.**
1. `AdModelStore` (an actor): resolves `Documents/models/AdClassifier.mlpackage`; if present, compiles with `try await MLModel.compileModel(at:)` into `Documents/models/AdClassifier.mlmodelc` (skip if the compiled artifact is newer than the source), loads with `MLModelConfiguration` set to `.all` compute units, and caches the `MLModel`.
2. Parse the sibling `config.json` into a `AdModelConfig` struct (decision 5). Validate `schemaVersion == 1`; refuse to load and log otherwise.
3. Expose `func availability() -> AdModelAvailability` — `.absent`, `.ready(version:String)`, `.failed(String)`.
4. Add a Developer section row in `SettingsView` showing availability, plus a `fileImporter` that copies a chosen `.mlpackage` + `config.json` + `tokenizer/` into `Documents/models/`. This is how the model gets onto a device without shipping it.

**Accept.** Build clean. With no model installed, the row reads "Not installed" and nothing else changes. After importing the release folder, it reads "Ready · v1"; relaunching keeps it ready without recompiling.

---

### W2 — WordPiece tokenizer with a parity test

**Goal.** Swift tokenization byte-matches HuggingFace `BertTokenizer` on real transcripts.

**Where.** New `Sources/AdModel/WordPiece.swift`, `Tests/` fixture.

**Steps.**
1. Implement BERT basic tokenization then WordPiece: lowercase, NFD normalize and strip combining marks, split on whitespace, split punctuation into separate tokens, then greedy longest-match-first subword lookup with `##` continuations, `[UNK]` fallback, and the standard 100-character word cap. Load `vocab.txt` into a `[String: Int32]` at init.
2. Generate a fixture from the model project (read-only): tokenize every line of the four gold `*.segments.jsonl` transcripts with the Python tokenizer and write `line index → token ids` as JSON into `app/Dop/Resources/tokenizer-parity.json`. Do this by running a throwaway script from a scratch directory — **do not add files to `ad-detection-model/`**.
3. Unit test: Swift tokenizer output equals the fixture for every line. Any mismatch fails.

**Accept.** `xcodebuild test` passes with the parity test green across all four gold transcripts (thousands of lines). Deliberately corrupting one vocab entry makes it fail.

---

### W3 — Windowing, inference, decoding

**Goal.** Transcript lines in, model blocks out, matching the reference implementation.

**Where.** New `Sources/AdModel/AdModelDetector.swift`.

**Steps.**
1. **Windowing** (§4.1 of the model plan, and `coreml-bench/Sources/coreml-bench/BenchMain.swift` is the 120-line reference — read it): tokenize each line separately; greedily pack whole lines up to `windowTokens − 2`; next window starts at the first line whose start token exceeds `previousStart + strideTokens`; keep a per-window `[tokenIndex: lineIndex]` map. Truncate any single line longer than `windowTokens − 2` and count it.
2. **Inference**: build `MLMultiArray` `[1, windowTokens]` int32 for `input_ids` (with `[CLS]`/`[SEP]`) and `attention_mask` (1 for real tokens, 0 for padding). Read output `var_918` as `[1, windowTokens, 2]`, softmax over the last axis, take index 1 as P(ad).
3. **Aggregation**: line probability = mean over that line's tokens within a window, then mean across windows containing the line.
4. **Decode**: threshold at τ; merge runs of ad lines separated by ≤ `mergeGapLines` non-ad lines; block = first line `start` → last line `end`; drop blocks shorter than `minBlockSec`.
5. Run inference off the main actor; the whole pass is sub-second but it is not main-thread work. Batch windows sequentially — do not spawn concurrent `MLModel.prediction` calls, which fight over the ANE and add memory pressure inside `BGProcessingTask`.

**Accept.** Build clean. A unit test on the bundled `sample/indicator.segments.jsonl` runs end to end and produces a deterministic block list; running it twice gives identical output. Log the per-episode wall clock — record it for W7.

---

### W4 — Fusion and persistence

**Goal.** Model blocks are stored with provenance and unioned with lexical blocks without ever shrinking one.

**Where.** `Sources/Models.swift`, new `Sources/AdModel/AdFusion.swift`, `Sources/Pipeline.swift`.

**Steps.**
1. `SegmentSource` gains `case model = 2` (decision 2).
2. `AdFusion.union(lexical:model:)` → merged intervals: sort by start, merge when `next.start - current.end <= 1.0`, and tag each output with whether any lexical block contributed. Property test: for every input, each lexical block is fully contained in exactly one output block.
3. In `Pipeline.process`, after inserting lexical segments and before `.ready`: if `AdModelStore.availability()` is `.ready`, run `AdModelDetector`, then insert **only model-originated intervals that are not already covered by a lexical block** as `AdSegment(source: .model)` with `evidence: ["model p=0.97"]`-style strings and `confidence` scaled 0–100. Where a model block extends a lexical block, do not mutate the lexical segment in Phase A — record the extension as its own `.model` segment so shadow-mode accounting stays honest. Failure of any model stage is caught and logged; the episode still reaches `.ready`.
4. Same call added to `redetect(_:)` so re-running detection refreshes model output too.

**Accept.** Build clean. With a model installed, processing an episode yields `.model` segments alongside `.detector` ones; with no model installed the segment set is byte-identical to today's.

---

### W5 — Audit every `source == .detector` filter

**Goal.** Adding a third source does not silently orphan rows or corrupt exports.

**Where.** `Sources/Pipeline.swift`, `Sources/Player.swift`, `Views/AnnotationView.swift`, `Sources/Automation.swift`.

**Steps.** Grep `source == .detector` and `.source ==` and fix each site deliberately:
- `Pipeline.redetect` and `Pipeline.reprocess(_:from:)` currently delete only `.detector` segments — they must delete `.detector` **and** `.model`, or reprocessing leaves stale model rows behind forever.
- `AnnotationExport.build` filters `predictions` to `.detector` — it must include `.model`, tagged with its source, because that export is the evidence channel the §6 gate runs on.
- `Episode.activeAdSegments` (used by the player snapshot) must **exclude** `.model` while shadow mode is on — this is the switch in decision 4. Implement as `activeAdSegments` filtering on a static `AdModelSettings.skipModelBlocks` flag, default `false`.
- `EpisodeAutomation.cleanupPlayed` deletes all `adSegments` already; confirm it still does.

**Accept.** Build clean. A test asserts that with `skipModelBlocks == false`, `activeAdSegments` returns exactly the lexical + user set even when `.model` rows exist. Reprocessing an episode with model rows leaves zero `.model` rows before the new pass inserts fresh ones.

---

### W6 — Surface model blocks in the annotation UI

**Goal.** The user can see what the model would have skipped and tell us whether it was right — this is what generates the gate's evidence.

**Where.** `Views/AnnotationView.swift`, `Views/PlayerView.swift`.

**Steps.**
1. In the "Detected" section, render `.model` segments with a distinct icon (`brain` / `sparkles`) and a caption like "Model · not skipped" while shadow mode is on. Keep the existing "Not an ad" action working — a rejection on a model block is exactly the signal the gate needs.
2. `AdTimeline` in `PlayerView`: draw `.model` segments in a different, muted colour so they read as informational rather than as skipped regions.
3. Add the fusion regression test using `releases/adclassifier-v1/sample/`: feed `indicator.segments.jsonl` through lexical + model + fusion and assert the output equals `expected.json`. **Note in the test's comment that both expected blocks are lexical**, so this test proves plumbing only, never model value.

**Accept.** Build clean; with a model installed the sample episode shows model segments distinctly and they are visibly not skipped during playback.

---

### W7 — Measure on device, in shadow

**Goal.** Know what the model costs and what it would have done, on real listening, before deciding anything.

**Steps.**
1. Add to the Developer settings section: model availability, last inference wall-clock, windows processed, and counts of `.model` segments (total, and how many overlap lexical blocks).
2. Install the release artifact on a physical iPhone via W1's importer. Process at least 10 real episodes across different shows.
3. Record: inference seconds per episode against the ≤ 45 s budget, peak memory during `BGProcessingTask`, and the model-block inventory.
4. Export annotation data (existing Settings → "Export annotation data") after normal listening and keep the JSONL.

**Accept.** A short written record (paste into `plans/` or the PR description) with measured latency, memory, and — the number that matters — **how many `.model` blocks were produced that the lexical detector did not already find, and how many of those the user confirmed were real ads.**

---

### W8 — The gate, and only then shipping

**Goal.** The model is enabled for users only on evidence, and bundled only once enabled.

**Enabling criteria — all three must hold** on the W7 evidence (minimum 10 episodes, and re-run whenever the model version changes):
1. The model produces at least one block per two episodes that the lexical detector missed and the user confirmed as a real ad. (The current v1 artifact will fail this immediately: it produced zero blocks on all gold episodes.)
2. Zero user-rejected model blocks — any confirmed false positive fails the gate outright, because skipping real content is the one error this project refuses to make.
3. Measured inference ≤ 45 s per 60-minute episode with no `BGProcessingTask` memory kills.

**If the criteria pass:** flip `AdModelSettings.skipModelBlocks` to `true` by default, add the `.mlpackage` + tokenizer + `config.json` to the app target as bundle resources (updating `project.yml`), remove the Documents-import path from release builds, and add a user-facing Settings toggle "Use the learned detector" defaulting on.

**If the criteria fail — the expected outcome for v1:** leave everything dark, keep the code (it is model-agnostic and correct), and record that the blocker is upstream. The model project must first produce labels that are **independent of the lexical detector** — the W4 step that was specified as Claude Opus 5 batch labeling and was instead run offline against lexical spans. Without that, no amount of app-side work can make the model find what lexical misses.

**Accept.** A written gate decision with the numbers, and either the shipping changes above or an explicit "held dark, here is why".

---

## 5. Sequencing

| Order | Item | Notes |
|---|---|---|
| 1 | W1 model store | No behaviour change with no model installed |
| 2 | W2 tokenizer + parity | Hard prerequisite for W3 |
| 3 | W3 inference + decode | |
| 4 | W4 fusion + persistence | Introduces `.model` |
| 5 | W5 source audit | Must land with W4, not after |
| 6 | W6 UI + sample test | |
| 7 | W7 device measurement | Needs a physical iPhone |
| 8 | W8 gate decision | Ships or holds |

W1–W6 are safe to land on `main`: with no model file present the app is byte-identical in behaviour to today. Commit per item, prefixed `MI-W<n>:`.

## 6. Do not

- Do not add the 32 MB `.mlpackage` to the app bundle before W8's gate passes.
- Do not modify `AdDetector.swift`.
- Do not let model output remove, shrink, or override a lexical block, in any code path.
- Do not treat `sample/expected.json` as evidence the model works — both its blocks are lexical.
- Do not edit anything under `ad-detection-model/` or `benchmarks/`.
