# ListenArc — implementation plan: a real ad-detection engine

**Status:** Ready to implement · **Created:** 2026-08-26 · **Owner:** @mattcarrollcode

Self-contained work order. Every design decision is made — implement, don't re-litigate.

Builds one component, `AdEngine`, that becomes the **only** producer of `AdSegment`s. It fuses the lexical detector, the learned model, and a rule layer under a single versioned policy, and it is designed so that **dropping in a new model version is a config change, not a code change.**

**Do not modify `Sources/AdDetector.swift`.** Its precision depends on being a literal port of the Python reference. The engine consumes it; it does not edit it.

All app changes are inside `app/Dop`. `ad-detection-model/` and `benchmarks/` are read-only here — a v3 model is a separate work order (`plans/AD-DETECTION-MODEL-V3.md`).

Baseline commit: `cdcaab8`.

---

## 1. Why this exists: there is no engine today

Detection is three unrelated pieces of inline code with no shared policy, no shared vocabulary, and no shared gate.

| Where | What it does today |
|---|---|
| `Sources/AdDetector.swift:216` | Lexical `detect(_:)` → `[Block]`. Its own `minSec = 8.0`, its own edge exception, its own merge gap of 3 lines. |
| `Sources/Pipeline.swift` `insertModelSegments` | The *actual* fusion: run the model, drop any block "fully covered by lexical", insert the rest as separate `AdSegment`s. Nine lines, no gates. |
| `Sources/AdModel/AdModelDetector.swift:281–300` | Model decode: `p >= threshold`, merge within `mergeGapLines`, drop blocks shorter than `minBlockSec`. |
| `Sources/Models.swift` `activeAdSegments` | A *fourth* policy: filter out `.notAnAd`, and hide `.model` blocks unless a UserDefaults switch is on. |

### 1.1 The fusion the tests verify is not the fusion the app runs

`AdFusion.union` — the union-never-veto algorithm the whole v2 integration was designed around, with its 1.0 s merge gap and lexical provenance — **is never called from production code.** Verified: the only references outside its own file are in `app/Tests/AdFusionTests.swift` and `app/Tests/AdModelSampleTests.swift`.

The app instead uses the `insertModelSegments` loop, which:
- has **no duration floor** on what it inserts,
- has **no confidence floor** beyond the model's own τ,
- never merges an abutting lexical and model block, so one ad break becomes two adjacent `AdSegment`s,
- uses `coveredByLexical` (full containment) rather than overlap, so a model block that merely *overlaps* a lexical block is inserted as a duplicate.

So the test suite is green about an algorithm the user never runs. Fixing this is the single highest-value item here.

### 1.2 The reported false positive — where a sub-5-second block can come from

Reported: a host said something like *"that would be sponsored by XYZ"*, and a single transcript row (<5 s) was tagged as an ad.

There are exactly two mechanisms that can emit a block that short, and they must both be closed:

**A. The lexical edge exception.** `AdDetector.swift`:

```swift
let edge = startSec <= 1.0 || endSec >= segments[count - 1].end - 1.0
let strong = openerHits > 0 || ctaHits >= 2 || commercialHits >= 2
if endSec - startSec < minSec && !(edge && strong) { continue }
```

`"sponsored by"` matches the opener pattern `(\b(?:is\s+)?sponsored\s+by\b)`, which alone sets `strong`. At the very start or end of an episode the `minSec = 8.0` floor is **waived entirely**, so a one-line, sub-second block ships. The intent was to catch clipped pre/post-rolls; the effect is that the weakest evidence gets the weakest gate exactly where the position prior should have made us *more* careful about duration, not less.

**B. A single long transcript line.** `AdModelDetector` enforces `minBlockSec = 8.0` on *time*, but a block is one or more whole transcript lines. `SpeechAnalyzer` emits lines of very uneven length; one line of ≥ 8 s passes the floor while still being "one row" in the UI. The user sees a single highlighted row and reasonably calls it a one-row ad.

**Neither is fixed by tuning a number.** "Would be sponsored by" is a *counterfactual* — grammatically and semantically not an ad read. No probability threshold distinguishes it from "this episode is sponsored by", because lexically they are nearly identical. It needs a rule layer that understands the framing, plus a duration/evidence gate that is applied to the *fused* output rather than three times independently.

---

## 2. Decisions (already made)

1. **One engine, one entry point.** `AdEngine.detect(transcript:episodeDuration:policy:) -> AdEngineResult` is the only thing that decides what an ad is. `Pipeline` calls it and persists what it returns. The inline logic in `insertModelSegments` is deleted, not extended.
2. **The model contract is a calibrated per-line probability, nothing else.** Any model — v2's 512-token tagger, v3's 128/32 window classifier, anything later — is adapted to `[Double]`, one calibrated P(ad) per transcript line. **This is the whole answer to "slot in a future model without an adjustment period":** the engine never sees tokens, windows, strides, or architecture. See §4.
3. **Probabilities are calibrated by the model release, not by the engine.** Each release ships a calibration mapping (isotonic or Platt) so that "0.8 from v2" and "0.8 from v3" mean the same thing: an 80% chance this line is ad. Without this, every new model forces a τ re-tune, which is precisely the adjustment period to be avoided. A release with no calibration block is treated as uncalibrated and its blocks are shadow-only.
4. **Fusion is union-never-veto, and it is `AdFusion.union`.** The existing, tested algorithm becomes the real one. Precision asymmetry stands: the model may extend or add, never shrink or delete a lexical block.
5. **Gates apply once, to the fused block.** Minimum duration, minimum evidence density, and single-line handling are properties of the *final* block. No stage applies its own private floor to output that another stage will merge with.
6. **The position prior is a prior, not a rule.** Ads cluster at the head and tail of an episode. That shifts the decision threshold in log-odds; it never hard-accepts or hard-rejects. Notably it moves the threshold in the *opposite* direction to today's edge exception: near an edge we should require *less* corroborating evidence to accept a well-formed block, but never waive the duration floor for a one-line fragment.
7. **Rules are vetoes and confirmations with named reasons, and every one is recorded on the segment.** A block that survives says why; a block that was vetoed says which rule killed it. This is what makes the engine debuggable in the field instead of a black box.
8. **Nothing ships without scoring.** Every change to the policy is scored against `benchmarks/golden/` and the 99-episode corpus before it is committed. A change that improves recall while dropping content-preservation below the current 0.9959 is a regression.
9. **The policy is data, versioned, and shipped in the bundle**, overridable by the same Settings → Developer importer that already replaces the model. Tuning must not require a rebuild.
10. **No new stored SwiftData properties.** `AdSegment` already has `confidence`, `evidence: [String]`, `source`, and `detectorVersion`. Reasons go in `evidence`; the engine version goes in `detectorVersion`.

---

## 3. Architecture

```text
transcript lines ─┬─→ Lexical stage    ─→ candidate spans + evidence phrases
                  ├─→ Model stage      ─→ calibrated P(ad) per line   ← adapter, §4
                  └─→ Feature stage    ─→ per-line rule signals (counterfactual,
                                          CTA density, entity repetition, position)
                              │
                              ▼
                      Candidate assembly        union-never-veto (AdFusion.union)
                              │
                              ▼
                      Scoring                   log-odds: model + lexical + priors
                              │
                              ▼
                      Rule layer                vetoes / confirmations, named
                              │
                              ▼
                      Gates                     duration · evidence density · single-line
                              │
                              ▼
                      AdEngineResult            blocks + per-block reasons + trace
```

Every arrow is a pure function over values. No SwiftData, no UI, no I/O. That is what makes the whole thing testable without a simulator, which §8 depends on.

---

## 4. The model adapter — the "slot in a new version" contract

New file `Sources/AdModel/AdModelAdapter.swift`.

```swift
/// The only thing the engine knows about a model.
protocol AdModelAdapter: Sendable {
    var version: String { get }
    var isCalibrated: Bool { get }
    /// One calibrated P(ad) per transcript line, same count and order as input.
    func lineProbabilities(for transcript: [TranscriptSegment]) async throws -> [Double]
}
```

- `AdModelV2Adapter` wraps today's `AdModelDetector`. It already computes per-line probabilities internally before decoding into blocks (`AdModelDetector.swift:272–300`); expose them and **stop decoding in the model layer entirely.** Thresholding, merging, and the minimum-duration rule move out of the model and into the engine, where they belong and where they can see lexical evidence too.
- A future `AdModelV3Adapter` maps its 32-token target windows onto lines by temporal overlap and returns the same array. The engine is unchanged.
- `AdModelStore.makeAdapter()` picks the adapter from `config.json`'s `schemaVersion`. **Adding v3 means adding one adapter and one schema case.** Everything downstream — fusion, priors, rules, gates, UI, persistence — is untouched.
- Calibration lives in the release: `config.json` gains an optional `calibration` block (`{"method": "isotonic", "knots": [[raw, calibrated], …]}`). The adapter applies it. No calibration ⇒ `isCalibrated == false` ⇒ §6 forces the blocks shadow-only regardless of the user's switch, and Settings says so.

**Acceptance:** swapping the shipped release from v2 to a v3 bundle changes no Swift file except the added adapter, and the engine's policy file needs no re-tuning because both models emit calibrated probabilities.

---

## 5. The policy file

New bundled resource `Resources/AdModel/engine-policy.json`, decoded into `AdEnginePolicy`. Ships with the values below; the Developer importer can replace it.

```json
{
  "policyVersion": "engine-v1",
  "minBlockSeconds": 8.0,
  "minBlockSecondsAtEdge": 6.0,
  "absoluteMinBlockSeconds": 4.0,
  "singleLine": { "minSeconds": 12.0, "requireOpenerAndCTA": true },
  "mergeGapSeconds": 1.0,
  "acceptLogOdds": 1.0,
  "prior": {
    "preRollSeconds": 180,      "preRollLogOdds":  0.8,
    "postRollFraction": 0.90,   "postRollLogOdds": 0.6,
    "midRollLogOdds": -0.3
  },
  "evidence": { "minPhrasesPerMinute": 0.75, "openerLogOdds": 1.6,
                "ctaLogOdds": 0.7, "commercialLogOdds": 0.4 },
  "rules": {
    "counterfactualVeto": true,
    "interrogativeVeto": true,
    "selfPromoDemote": true
  }
}
```

Every constant the engine uses appears here. **A Swift literal that affects a detection decision is a bug.**

---

## 6. Work items

### W1. Extract per-line probabilities; stop decoding in the model layer

- Add `AdModelAdapter` (§4) and `AdModelV2Adapter`.
- `AdModelDetector` gains `lineProbabilities(_:)`; its `decode` becomes test-only (the parity tests in `AdModelDecodeTests` keep using it — it is the pinned reference implementation and must not change behaviour).
- `AdModelStore.makeAdapter()` alongside the existing `makeDetector()`.
- Apply the `calibration` block if present; set `isCalibrated`.

**Acceptance:** `AdModelDecodeTests` and `WindowingParityTests` still pass unchanged — the reference path is untouched. A new test asserts `lineProbabilities` has one entry per line and that decoding those probabilities with the old constants reproduces `decode`'s blocks exactly.

### W2. `AdEngine`, pure and testable

New `Sources/AdEngine.swift`.

```swift
struct AdEngineResult: Sendable {
    struct Block: Sendable {
        let start: Double, end: Double
        let confidence: Int              // 0–100, calibrated
        let source: SegmentSource        // .detector when lexical contributed, else .model
        let evidence: [String]           // phrases + "prior:pre-roll" + "rule:…"
    }
    let blocks: [Block]
    let rejected: [(start: Double, end: Double, reason: String)]   // for the audit UI
}

enum AdEngine {
    static func detect(transcript: [TranscriptSegment],
                       episodeDuration: Double,
                       lexical: [AdDetector.Block],
                       modelProbabilities: [Double]?,
                       policy: AdEnginePolicy) -> AdEngineResult
}
```

Stages in order:

1. **Candidates.** Lexical blocks as intervals; model runs of lines with `p >= 0.5` (a permissive floor — the real decision is §3, not a threshold) as intervals. `AdFusion.union` merges them with `policy.mergeGapSeconds`, preserving `includesLexical`.
2. **Score.** Per block, log-odds = mean calibrated model log-odds over its lines + `openerLogOdds × min(openerHits,1)` + `ctaLogOdds × min(ctaHits,3)` + `commercialLogOdds × min(commercialHits,3)` + the position prior (§W3).
3. **Rules** (§W4) — vetoes and confirmations.
4. **Gates** (§W5) — duration and evidence density.
5. **Emit**, recording every contribution in `evidence` and every rejection in `rejected`.

**A lexical block with an opener always survives**, whatever the model says — decision 4. It may be *extended* by the model, never dropped.

**Acceptance:** pure-logic tests. No SwiftData, no simulator.

### W3. Position prior

`normalizedPosition = block.start / max(episodeDuration, 1)`.

- `start <= preRollSeconds` → `+preRollLogOdds`
- `normalizedPosition >= postRollFraction` → `+postRollLogOdds`
- otherwise → `+midRollLogOdds`

Use the **measured** duration (`Episode.duration` after transcription writes the decoded value — `Pipeline.swift` already does this), never the feed's claim, which dynamic ad insertion makes wrong by construction (`plans/previous/FIXES.md` §1).

**Delete the lexical edge exception's duration waiver.** The prior replaces it, and does so in the right direction: near an edge a block needs *less corroboration*, but still has to clear `minBlockSecondsAtEdge`. The one-line pre-roll fragment now fails on duration, which is the reported bug.

**Acceptance:** a test asserting an identical block scores higher at 0:30 than at 25:00, and that a 2-second edge fragment is rejected where today it ships.

### W4. The rule layer

New `Sources/AdRules.swift`. Each rule is a named function over a block's lines.

- **`counterfactualVeto`** — the reported bug. Veto when an opener match sits inside counterfactual or hypothetical framing and the block has no independent CTA evidence. Detect: `would be`, `would have been`, `could be`, `if … were`, `imagine`, `hypothetically`, `let's say`, `suppose`, within the same line as the opener or the one before it. *"That would be sponsored by XYZ"* → vetoed. *"This episode is sponsored by XYZ"* → untouched.
- **`interrogativeVeto`** — an opener inside a question (`?`, or leading `is this`/`are you`/`who`/`what`) with no CTA. Hosts discussing sponsorship, not reading one.
- **`selfPromoDemote`** — the show promoting itself (its own title, `patreon`, `our merch`, `subscribe to the show`) is not a paid ad. Demote rather than veto; some shows do read their own.
- **`entityRepetitionConfirm`** — the same brand-like token three or more times inside the span is strong confirmation. Real ad reads repeat the sponsor.

Every rule returns a reason string that lands in `evidence` (`"rule:counterfactualVeto"`), so the annotation UI already shows it — `DetectedRow` renders `evidence.first`.

**Acceptance:** a fixture test per rule, built from the real phrasing in `benchmarks/golden/`, including the exact reported case.

### W5. Gates

Applied to the fused block, once:

- `duration >= minBlockSeconds`, or `>= minBlockSecondsAtEdge` when the prior says edge. Never below `absoluteMinBlockSeconds` under any rule or prior.
- **Single-line blocks** (one transcript line, whatever its duration) need `singleLine.minSeconds` *and*, when `requireOpenerAndCTA`, both an opener and a CTA. This closes mechanism **B** from §1.2 — a long line is no longer sufficient on its own.
- **Evidence density**: `phraseCount / durationMinutes >= minPhrasesPerMinute`. A 4-minute "ad" carrying one phrase is a false positive; this is the guard against the model over-extending into content, which is v2's known failure (`ad-detection-model/reports/016-final-report-v2.md`).

**Acceptance:** the reported case is rejected with `reason == "gate:singleLine"` or `"rule:counterfactualVeto"`, and the four gold episodes keep all 13 of their true blocks.

### W6. Wire into `Pipeline`, delete the inline fusion

- `Pipeline.process` stage 3 becomes: lexical → adapter probabilities (best-effort; `nil` on any failure) → `AdEngine.detect` → persist.
- **Delete `insertModelSegments`.** The engine returns final blocks; `Pipeline` inserts them.
- `redetect(_:)` runs the same path, so re-running detection and first-run detection can never disagree.
- `detectorVersion` on each segment becomes `"engine-v1+lexical-v2+model-v2"` — the full provenance triple, so the audit export can attribute a block to the exact combination that produced it.
- **`activeAdSegments` keeps only the user override filter.** The `skipModelBlocks` switch moves into the engine as a policy input (a model-only block is emitted or not), because that decision now needs the fused context. Uncalibrated model ⇒ model-only blocks are never skipped, whatever the switch says (decision 3).

**Acceptance:** `AdFusionTests` now exercises the production path. An episode processed before and after this change on the same transcript produces blocks that differ only where a gate or rule fired, and every difference is explained by a recorded reason.

### W7. Score before shipping

Not optional, and not "run the unit tests".

- Extend `benchmarks/` scoring to run the engine over the 99-episode corpus and the 4 gold episodes, reporting: false-alarm blocks, content-preservation rate, novel-block recall, and **a per-rule and per-gate rejection census** (how many blocks each rule killed, and on which shows).
- Record the result in `plans/AD-DETECTION-ENGINE.md` §8 before this plan is closed.
- **Gate:** content preservation must not drop below the lexical-only floor of 0.9959, and all 13 gold blocks must survive. Recall may go up or down; precision may not go down.
- If a rule kills a true block anywhere in the corpus, that rule is wrong — fix the rule, do not special-case the episode.

---

## 7. Order of work

W1 → W2 → W3 → W4 → W5 → W6 → W7.

W1 is a prerequisite for everything (the engine cannot score what it cannot see). W2–W5 are pure and land with tests before anything touches `Pipeline`. W6 is the only behaviour-visible commit. W7 gates the release.

## 8. Scoring results

Fill in on completion of W7. Leave "not run" rather than an estimate.

| Metric | Lexical only (floor) | v2 union (today) | Engine v1 |
|---|---:|---:|---:|
| False-alarm blocks, dev | 5 | 5 | |
| Content preservation, dev | 0.9959 | 0.9959 | |
| Novel-block recall | 0 | 0.62 | |
| Gold blocks found (of 13) | — | 13 | |
| Gold content wrongly skipped | — | 24.4 s | |
