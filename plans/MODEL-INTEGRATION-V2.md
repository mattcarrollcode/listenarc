# ListenArc — implementation plan: putting the v2 ad detector in the app

**Status:** Ready to implement · **Updated:** 2026-08-25 · **Owner:** @mattcarrollcode

Self-contained work order for wiring `ad-detection-model/releases/adclassifier-v2` into the iOS app so it can be exercised by hand and judged on real listening. Every design decision is made; implement, don't re-litigate.

**Do not edit anything under `ad-detection-model/` or `benchmarks/`.** Read both freely. Copy what you need into `app/`.

---

## 0. What this model is, and why it is not simply switched on

Unlike v1 — which detected nothing — **v2 works.** On held-out dev shows it finds 62% of the ad blocks the lexical detector misses, while adding **zero** false alarms beyond what the lexical detector already produces on its own. On the four audio-verified gold episodes it finds 13 of 13 blocks with zero false alarms.

It nonetheless failed its release gate, for two reasons that must both be understood before writing code:

**1. Two of the three failing criteria are not the model's.** The criteria are stated on the *fused* system, and fusion is a union that can never shrink a lexical block. Scored with the model fully disabled, the lexical detector alone already produces 5 false-alarm blocks on dev and a content-preservation rate of 0.9959 — so `zeroFusedFalseAlarmsDev` (requires 0) and `fusedCprDev` (requires ≥ 0.999) are unreachable at any threshold, with or without a model. Inspection of those lexical false alarms found hosts discussing YouTube viewing habits, a guest reciting their own website at an interview outro, and a story about buying a domain name. They are lexical's errors, not the model's, and not fixable here.

**2. The one failure that *is* the model's is boundary over-extension.** On gold the model detects every block but starts three of thirteen early — by 1.3 s, 7.6 s and 10.4 s — for 24.4 s of content wrongly skipped across four episodes. The other ten boundaries are exact. **This is the thing to watch for in hands-on use:** if block skipping is enabled, the audible symptom is the last words of a sentence being clipped before an ad break.

**3. The headline number is not independently validated.** Novel-block recall of 0.62 is measured against labels produced by the same model family that the detector was trained on. Held-out episodes, but the same labeller. The gold set validates only *announced* ads, which is the class that needs no help. Hands-on use is partly how that gets validated — see W7.

**Therefore: build the integration in full, install the model from a file, default to shadow mode, and put the skip switch in the UI** so it can be flipped mid-session without a rebuild.

---

## 1. What the artifact actually is

Verified by inspection of `releases/adclassifier-v2/` today. The Swift code must match these exactly.

| Property | Value |
|---|---|
| Bundle | `ad-detection-model/releases/adclassifier-v2/` (33 MB) |
| Base model | `microsoft/MiniLM-L12-H384-uncased` |
| Core ML inputs | `input_ids` `[1, 512]` **int32**, `attention_mask` `[1, 512]` **int32** |
| Core ML output | **`var_918`**, `[1, 512, 2]` fp32 — raw traced name; bind by name and treat a rename as breaking |
| Tokenizer | `BertTokenizer`, WordPiece, lowercase, vocab 30522, shipped as `tokenizer.json` + `vocab.txt` |
| `schemaVersion` | **2** (v1 was 1 — accept 2, reject anything else) |
| Window / stride | 512 / 256 tokens |
| Decode constants | τ **0.96**, `mergeGapLines` 3, `minBlockSec` **8.0** |
| Fusion | `union-never-veto` |
| Honesty stamps | `experimental: true`, `gatePassed: false`, `failedCriteria: [...]` |
| Core ML parity | green, with **non-empty** blocks on all four gold episodes (v1's parity was green only because both sides produced nothing) |

Latency is not a risk: v1's identical architecture measured 0.853 s per 60-minute transcript on an M1 Pro, against a 45 s budget. Value and boundary accuracy are the risks.

**One subtlety that will otherwise waste a day.** The bundled `INTEGRATION.md` says to prepend `"\n"` to each line before tokenization. With a BERT WordPiece tokenizer, whitespace is stripped during pre-tokenization and produces no token, so that prefix is a no-op — it cannot carry line boundaries. Line boundaries survive only because §W3 tokenizes **each line separately** and concatenates, recording the token→line mapping as it goes. Implement it that way and ignore the `"\n"`.

---

## 2. Where this lands

All paths under `app/Dop`. Verified today:

| File | Role today |
|---|---|
| `Sources/AdDetector.swift` | The lexical detector. **Never modify it** — its precision depends on being a literal port of the Python. |
| `Sources/Pipeline.swift` | `process(_:)`: download → transcribe → `AdDetector.detect` → insert `AdSegment`s → `.ready` → chapters. Also `redetect(_:)` and `reprocess(_:from:)`, which delete segments filtered by `source == .detector`. |
| `Sources/Models.swift:26` | `enum SegmentSource: Int { case detector = 0, user }` |
| `Sources/Models.swift:104` | `Episode.activeAdSegments` — what the player snapshots for skipping. |
| `Sources/Player.swift:717` | `AnnotationExport` — the evidence channel W7 depends on. |
| `Views/QueueSettings.swift:100` | `SettingsView` — where the developer section and toggle go. |
| `Views/AnnotationView.swift` | Shows detected segments; user marks missed ads / rejects false ones. |

**Stage placement:** model inference runs inside `process(_:)` as stage 3b — after `AdDetector.detect`, before `episode.processing = .ready`. Ads gate playback, so they must be complete before an episode is presented as ready.

---

## 3. Decisions (already made)

1. **The model never vetoes or shrinks a lexical block.** Fusion is union only. A model block overlapping or abutting (gap ≤ 1.0 s) a lexical block merges with it and may extend it; a model block alone becomes its own segment.
2. **`SegmentSource` gains `case model = 2`.** Raw-value enums extend safely. Provenance is required so reprocessing can clear model output and so the evidence channel can tell model blocks from lexical ones. Adding a case means auditing all 8 `.detector` filter sites — see W5.
3. **The model file is never in the app bundle.** It is discovered at `Documents/models/AdClassifier.mlpackage`, compiled to `.mlmodelc` on first use and cached. Absent file ⇒ the stage is skipped silently and the app behaves exactly as it does today.
4. **Shadow mode is the default; the switch is in the UI.** Model blocks are always persisted with `source == .model` and always visible in the annotation UI. Whether they are *skipped during playback* is controlled by a user-visible Settings toggle, "Skip model-detected ads", **default off**. `Episode.activeAdSegments` honours it. This is the single line between "informational" and "affects playback", and it must be flippable without a rebuild.
5. **Constants come from `config.json`, never Swift literals.** Parse `windowTokens`, `strideTokens`, `threshold`, `mergeGapLines`, `minBlockSec`. A retrained model changes these.
6. **Tokenizer parity is a test, not a hope.** A Swift WordPiece that silently diverges produces different windows, different probabilities, different blocks. W2 ships a fixture-based parity test or the integration does not proceed.
7. **The UI must show that this model is experimental.** `config.json` carries `experimental: true` and `failedCriteria`. Surface it — the developer row reads "v2 · experimental" and not "Ready".
8. **No backend.** Everything on-device.

---

## 4. Work items

Commit per item, prefixed `MIV2-W<n>:`. W1–W6 are safe to land: with no model file installed the app is byte-identical in behaviour to today.

### W1 — Model runtime scaffolding (no inference yet)

**Goal.** The app can find, compile, and load the classifier if installed, and reports what it found.

**Where.** New `Sources/AdModel/AdModelStore.swift`; `Views/QueueSettings.swift`.

**Steps.**
1. `AdModelStore` (an actor): resolve `Documents/models/AdClassifier.mlpackage`; if present, compile with `MLModel.compileModel(at:)` into `Documents/models/AdClassifier.mlmodelc` (skip if the compiled artifact is newer than the source), load with `MLModelConfiguration` compute units `.all`, cache the `MLModel`.
2. Decode the sibling `config.json` into an `AdModelConfig` struct (decision 5). Require `schemaVersion == 2`; refuse to load and log otherwise. Decode `experimental`, `gatePassed`, `failedCriteria` too.
3. Expose `func availability() -> AdModelAvailability` — `.absent`, `.ready(version: String, experimental: Bool)`, `.failed(String)`.
4. Add a Developer section in `SettingsView` showing availability, and a `fileImporter` that copies a chosen folder's `AdClassifier.mlpackage` + `config.json` + `tokenizer/` into `Documents/models/`.

**Accept.** Builds clean. With no model installed the row reads "Not installed" and nothing else changes. After importing the release folder it reads "v2 · experimental"; relaunching keeps it ready without recompiling.

### W2 — WordPiece tokenizer with a parity test

**Goal.** Swift tokenization byte-matches HuggingFace `BertTokenizer` on real transcripts.

**Where.** New `Sources/AdModel/WordPiece.swift`; new test + fixture.

**Steps.**
1. Implement BERT basic tokenization then WordPiece: lowercase, NFD normalize and strip combining marks, split on whitespace, split punctuation into separate tokens, then greedy longest-match-first subword lookup with `##` continuations, `[UNK]` fallback, and the standard 100-character word cap. Load `vocab.txt` into `[String: Int32]` at init.
2. A fixture already needs generating from the model project **read-only**: tokenize every line of the four gold `*.segments.jsonl` transcripts with the Python tokenizer and write `line index → token ids` as JSON to `app/Dop/Resources/tokenizer-parity.json`. Run that from a scratch directory — **do not add files under `ad-detection-model/`**.
3. Unit test: Swift output equals the fixture for every line.

**Accept.** `xcodebuild test` green across all four gold transcripts (thousands of lines). Corrupting one vocab entry makes it fail.

### W3 — Windowing, inference, decoding

**Goal.** Transcript lines in, model blocks out, matching the Python reference.

**Where.** New `Sources/AdModel/AdModelDetector.swift`. `ad-detection-model/coreml-bench/Sources/coreml-bench/BenchMain.swift` is a 120-line reference implementation — read it.

**Steps.**
1. **Windowing:** tokenize each line separately; greedily pack whole lines up to `windowTokens − 2`; the next window starts at the first line whose start token exceeds `previousStart + strideTokens`; keep a per-window `[tokenIndex: lineIndex]` map. Truncate any single line longer than `windowTokens − 2` and count it.
2. **Inference:** build `MLMultiArray` `[1, windowTokens]` int32 for `input_ids` (with `[CLS]`/`[SEP]`) and `attention_mask` (1 real, 0 padding). Read `var_918` as `[1, windowTokens, 2]`, softmax the last axis, take index 1 as P(ad).
3. **Aggregation:** line probability = mean over that line's tokens within a window, then mean across windows containing the line.
4. **Decode:** threshold at τ; merge runs of ad lines separated by ≤ `mergeGapLines` non-ad lines; block = first line `start` → last line `end`; drop blocks shorter than `minBlockSec`.
5. Run off the main actor. Batch windows **sequentially** — concurrent `MLModel.prediction` calls fight over the ANE and add memory pressure inside `BGProcessingTask`.

**Accept.** Builds clean. A unit test on the bundled `sample/r001-the-daily-1200361736.segments.jsonl` runs end to end and produces a deterministic block list; twice gives identical output. Log per-episode wall clock.

### W4 — Fusion and persistence

**Goal.** Model blocks stored with provenance, unioned with lexical blocks, never shrinking one.

**Where.** `Sources/Models.swift`, new `Sources/AdModel/AdFusion.swift`, `Sources/Pipeline.swift`.

**Steps.**
1. `SegmentSource` gains `case model = 2`.
2. `AdFusion.union(lexical:model:)` → merged intervals: sort by start, merge when `next.start - current.end <= 1.0`, tag each output with whether any lexical block contributed. Property test: every lexical block is fully contained in exactly one output block.
3. In `Pipeline.process`, after inserting lexical segments and before `.ready`: if availability is ready, run `AdModelDetector`, then insert **only model intervals not already covered by a lexical block** as `AdSegment(source: .model)` with `evidence: ["model p=0.97"]`-style strings and `confidence` scaled 0–100. Where a model block *extends* a lexical block, do not mutate the lexical segment — record the extension as its own `.model` segment so shadow accounting stays honest. Any model-stage failure is caught and logged; the episode still reaches `.ready`.
4. Same call in `redetect(_:)`.

**Accept.** Builds clean. With a model installed, processing yields `.model` segments alongside `.detector`; with none installed the segment set is byte-identical to today's.

### W5 — Audit every `.detector` filter

**Goal.** A third source does not silently orphan rows or corrupt exports. There are 8 sites; fix each deliberately.

**Steps.**
- `Pipeline.redetect` and `Pipeline.reprocess(_:from:)` delete only `.detector` — they must delete `.detector` **and** `.model`, or stale model rows persist forever.
- `AnnotationExport.build` filters `predictions` to `.detector` — it must include `.model`, tagged with its source. This is the W7 evidence channel.
- `Episode.activeAdSegments` must exclude `.model` unless the decision-4 toggle is on.
- `EpisodeAutomation.cleanupPlayed` deletes all `adSegments` already; confirm.

**Accept.** Builds clean. A test asserts that with the toggle off, `activeAdSegments` returns exactly the lexical + user set even when `.model` rows exist; with it on, model rows are included. Reprocessing leaves zero `.model` rows before the new pass inserts fresh ones.

### W6 — Surface model blocks, and the switch

**Goal.** See what the model would skip, judge it, and flip skipping without a rebuild.

**Where.** `Views/AnnotationView.swift`, `Views/PlayerView.swift`, `Views/QueueSettings.swift`.

**Steps.**
1. In the "Detected" section render `.model` segments with a distinct icon (`sparkles`) and a caption — "Model · not skipped" when the toggle is off, "Model · skipped" when on. Keep the existing "Not an ad" action working: a rejection on a model block is exactly the signal W7 needs.
2. `AdTimeline` in `PlayerView`: draw `.model` segments in a distinct muted colour.
3. Settings: a "Skip model-detected ads" toggle (decision 4, default off) with a footnote naming the known risk — *"Experimental. The model sometimes starts a block a few seconds early, which can clip the end of a sentence."*
4. Fusion regression test using `releases/adclassifier-v2/sample/`: feed the sample transcript through lexical + model + fusion and assert the output equals `expected.json`. Unlike v1's sample, this one contains 3 model-originated blocks out of 4, so the test genuinely fails if the model stops contributing.

**Accept.** Builds clean; with a model installed the sample episode shows model segments distinctly, and the toggle visibly changes whether they are skipped.

### W7 — Hands-on evaluation (owner, not an agent)

Install the bundle via W1's importer, process real episodes, listen. What to record:
- How many `.model` blocks appear that lexical missed, and how many were real ads.
- How many were wrong — a single confirmed false positive is the serious one.
- With the toggle on: whether block starts clip content audibly (the known 1–10 s over-extension).
- Inference seconds per episode and any `BGProcessingTask` memory kills.

Then use `Settings → Export annotation data` to capture the JSONL. That, plus impressions, is what decides whether the model earns a default-on switch and a place in the app bundle.

---

## 5. Sequencing

| Order | Item | Notes |
|---|---|---|
| 1 | W1 store, W2 tokenizer | Independent; can run in parallel |
| 2 | W3 inference + decode | Needs W2 |
| 3 | W4 + W5 | Land together — both touch `Pipeline.swift` |
| 4 | W6 UI + toggle | |
| 5 | W7 hands-on | Owner |

## 6. Do not

- Do not add the 33 MB `.mlpackage` to the app bundle. It is imported from `Documents/`.
- Do not modify `AdDetector.swift`.
- Do not let model output remove, shrink, or override a lexical block, in any code path.
- Do not default the skip toggle to on.
- Do not edit anything under `ad-detection-model/` or `benchmarks/`.
- Do not present the model as validated. It is stamped `experimental: true` and the UI says so.
