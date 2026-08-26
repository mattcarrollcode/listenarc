# ListenArc — implementation plan: a real ad-detection engine

**Status:** Implemented; production gate passed; uncalibrated W5 activation rejected · **Created:** 2026-08-26 · **Owner:** @mattcarrollcode

Self-contained work order. Every design decision is made — implement, don't re-litigate.

Builds one component, `AdEngine`, that becomes the **only** producer of `AdSegment`s. It fuses the lexical detector, the learned model, and a rule layer under a single versioned policy, and it is designed so that **dropping in a new model version is a config change, not a code change.**

**Do not modify `Sources/AdDetector.swift`.** Its precision depends on being a literal port of the Python reference. The engine consumes it; it does not edit it.

All app changes are inside `app/Dop`. `ad-detection-model/` and `benchmarks/` are read-only here — a v3 model is specified separately, as an outcome spec rather than a work order (`plans/AD-DETECTION-MODEL-V3.md`).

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

### 1.3 Long ads fragment, and that is where most of the leaked ad time is

Measured by replaying `reports/015-final-eval-v2.json`'s dev predictions against
`data/manifests/labels-v2.json` — 18 episodes, 74 ground-truth blocks:

| Ground-truth duration | n | avg # predicted blocks | % covered | % missed entirely |
|---|---:|---:|---:|---:|
| < 60 s | 23 | 0.70 | 64.1% | **30.4%** |
| 1–2 min | 30 | 0.97 | 82.9% | 3.3% |
| 2–5 min | 20 | 1.10 | 74.8% | 10.0% |

**Coverage collapses precisely when a block fragments.** Every long block that
got *one* predicted block is 98–100% covered. Every one that got *two* is
32–59% covered — the model leaves the AD state mid-block, `mergeGapLines: 3`
(about 10–15 s) cannot bridge the dip, and a hole opens in the middle of the ad.

The loss is extremely concentrated:

```text
dev ground-truth ad time      7139 s
unskipped                     1829 s  (25.6%)

blocks split into >= 2 predictions:  5  of 74
  their ground-truth time     1260 s, only 45.1% covered
  ad the user actually hears   692 s  = 37.8% of ALL unskipped ad time
```

**Five blocks account for 38% of every ad-second that gets through.** They are
not stitched multi-advertiser pods — advertiser count does not correlate with
duration at all (1 advertiser: median 35.2 s; 6 advertisers: 37.4 s). They are
single-advertiser host-reads and self-promo, talked around discursively for
minutes, which locally reads like content.

**This is a decoding failure, not an encoding one.** Median ad 35 s is ~115
tokens; p95 of 115 s is ~375 tokens. **95% of ads already fit inside one
512-token window.** The encoder can see them; the decoder cannot hold on to
them. The entire long-range mechanism today is `mergeGapLines: 3` at τ = 0.96,
which cannot represent "stay in AD across a low-confidence dip."

---

## 2. Decisions (already made)

1. **One engine, one entry point.** `AdEngine.detect(transcript:episodeDuration:policy:) -> AdEngineResult` is the only thing that decides what an ad is. `Pipeline` calls it and persists what it returns. The inline logic in `insertModelSegments` is deleted, not extended.
2. **The model contract is a calibrated per-line probability, nothing else.** Any model — v2's 512-token tagger, v3's 128/32 window classifier, anything later — is adapted to `[Double]`, one calibrated P(ad) per transcript line. **This is the whole answer to "slot in a future model without an adjustment period":** the engine never sees tokens, windows, strides, or architecture. See §4.
3. **Probabilities are calibrated by the model release, not by the engine.** Each release ships a calibration mapping (isotonic or Platt) so that "0.8 from v2" and "0.8 from v3" mean the same thing: an 80% chance this line is ad. Without this, every new model forces a τ re-tune, which is precisely the adjustment period to be avoided. A release with no calibration block is treated as uncalibrated and its blocks are shadow-only.
4. **Fusion is union-never-veto, and it is `AdFusion.union`.** The existing, tested algorithm becomes the real one. Precision asymmetry stands: the model may extend or add, never shrink or delete a lexical block.
5. **Segment structure is decoded, not filtered.** A semi-Markov (segmental) CRF over per-line emissions owns where blocks start and stop (§W5). Duration, position, and evidence density become **potentials inside that decode**, not post-hoc gates — because a hard 8 s floor cannot express "8 s is unlikely here but not impossible", and a fixed merge gap cannot express "stay in AD through a quiet stretch of a long host-read". This replaces both the merge-gap decode and the standalone gate stage.
6. **The duration model is non-parametric.** Fit log-spaced bins on the 651 labelled blocks. The distribution is bimodal — programmatic spots around 35 s, host-reads around 250 s — so a single parametric duration would buy long blocks at the expense of short ones. Binned mass in both regimes is what lets a 5-minute ad be recovered *without* making a 40-second ad less likely.
7. **The position prior is a prior, not a rule.** Ads cluster at the head and tail of an episode. That shifts the decision in log-odds; it never hard-accepts or hard-rejects. Notably it moves the threshold in the *opposite* direction to today's edge exception: near an edge we should require *less* corroborating evidence to accept a well-formed block, but never waive the duration floor for a one-line fragment.
8. **Rules are vetoes and confirmations with named reasons, and every one is recorded on the segment.** A block that survives says why; a block that was vetoed says which rule killed it. This is what makes the engine debuggable in the field instead of a black box.
9. **Nothing ships without scoring.** Every change to the policy is scored against `benchmarks/golden/` and the 99-episode corpus before it is committed. A change that improves recall while dropping content-preservation below the current 0.9959 is a regression.
10. **The policy is data, versioned, and shipped in the bundle**, overridable by the same Settings → Developer importer that already replaces the model. Tuning must not require a rebuild.
11. **No new stored SwiftData properties.** `AdSegment` already has `confidence`, `evidence: [String]`, `source`, and `detectorVersion`. Reasons go in `evidence`; the engine version goes in `detectorVersion`.

---

## 3. Architecture

```text
transcript lines ─┬─→ Lexical stage    ─→ candidate spans + evidence phrases
                  ├─→ Model stage      ─→ calibrated P(ad) per line   ← adapter, §4
                  └─→ Feature stage    ─→ per-line rule signals (counterfactual,
                                          CTA density, entity repetition, position)
                              │
                              ▼
                      Per-line evidence         model log-odds + lexical hits
                              │                  + position + long-range features
                              ▼
                      Segmental decode          semi-Markov CRF: emissions +
                              │                  duration model + transitions
                              ▼
                      Lexical reconciliation    union-never-veto (AdFusion.union):
                              │                  a lexical block is never shrunk
                              ▼
                      Rule layer                vetoes / confirmations, named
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
  "decode": {
    "mode": "semiCRF",
    "enterThreshold": 0.96,
    "stayThreshold": 0.50,
    "maxSegmentLines": 250,
    "enterAdCost": 2.5,
    "leaveAdCost": 2.5,
    "durationBinsSeconds": [4, 8, 15, 25, 40, 60, 90, 150, 250, 400, 700, 1300],
    "durationLogMass": []
  },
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

### W0. Hysteresis first — the experiment that sizes W5

**Do this before building anything.** A two-threshold decode is ~10 lines and
may capture most of the 692 s that §1.3 measured. If it does, W5's CRF is a
refinement rather than a necessity, and that is worth knowing before paying for
it.

- In `AdModelDetector.decode`, replace the single τ with **enter** and **stay**
  thresholds: begin a run at `p >= enterThreshold` (0.96, unchanged), continue it
  while `p >= stayThreshold` (start at 0.5), end it below that. Keep
  `mergeGapLines` for now.
- Re-run the §1.3 replay: per-duration-band coverage, blocks split into ≥2
  predictions, and ad-seconds recovered. **Also re-run content preservation** —
  hysteresis can only ever *extend* blocks, so it can only ever eat content.
- Record both numbers in §8 before deciding.

**Acceptance:** a decision, written down. Either "hysteresis recovers N of the
692 s at a cost of M s of content, so W5 proceeds/does not proceed", or evidence
that the dips are deeper than 0.5 and only a real duration model will hold the
block together.

**Do not skip to W5 because the CRF is more interesting.** A cheap experiment
that can retire an expensive one comes first.

**Result (2026-08-26):** W0 recovered 162.0 s of the 691.6 s fragmentation
loss and reduced split blocks from 5 to 4, but content preservation fell from
0.9947 to 0.9873 (846.5 s of content skipped, 495.2 s more than v2 union).
W0 therefore fails the precision gate and W5 proceeds.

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

1. **Per-line evidence.** For every line: calibrated model log-odds (W1) + `openerLogOdds × min(openerHits,1)` + `ctaLogOdds × min(ctaHits,3)` + `commercialLogOdds × min(commercialHits,3)` + position and long-range features (W3).
2. **Segmental decode** (W5) — the line sequence becomes AD/CONTENT segments, with duration modelled rather than filtered. Behind `policy.decode.mode`, so `"hysteresis"` from W0 and `"semiCRF"` are both selectable without a rebuild.
3. **Lexical reconciliation.** `AdFusion.union` with `policy.mergeGapSeconds`, preserving `includesLexical`. Union-never-veto: the decode may extend a lexical block, never shrink or drop one.
4. **Rules** (§W4) — vetoes and confirmations.
5. **Emit**, recording every contribution in `evidence` and every rejection in `rejected`.

**A lexical block with an opener always survives**, whatever the model or the decoder says — decision 4. It may be *extended*, never dropped. The decoder proposes; reconciliation guarantees the lexical floor.

**Acceptance:** pure-logic tests. No SwiftData, no simulator.

### W3. Position and long-range features

These are **per-line features feeding the decode in W5**, not a separate scoring pass.

Position, from `normalizedPosition = line.start / max(episodeDuration, 1)`:

- `start <= preRollSeconds` → `+preRollLogOdds`
- `normalizedPosition >= postRollFraction` → `+postRollLogOdds`
- otherwise → `+midRollLogOdds`

Use the **measured** duration (`Episode.duration` after transcription writes the decoded value — `Pipeline.swift` already does this), never the feed's claim, which dynamic ad insertion makes wrong by construction (`plans/previous/FIXES.md` §1).

Long-range features, which is how a local encoder gets long-range behaviour
without a longer context window:

- **seconds since the last opener match** — decays; a host-read stays "recently opened" for minutes.
- **brand-entity persistence** — a capitalised or repeated non-dictionary token that recurs within a rolling window. A 358 s Ploopy read keeps saying *Ploopy*; that is the signal that minute 4 is still an ad.
- **seconds to the nearest CTA match**, forward and backward.

These three are what let the decoder hold a long block together through a
stretch that locally reads like content — §1.3's actual failure.

**Delete the lexical edge exception's duration waiver.** The prior replaces it, and does so in the right direction: near an edge a block needs *less corroboration*, but still has to clear the duration model. The one-line pre-roll fragment now fails, which is the reported bug.

**Acceptance:** a test asserting an identical line scores higher at 0:30 than at 25:00; and that entity persistence stays high across a 300 s single-advertiser read built from a real `hostReadSponsor` block in the corpus.

### W4. The rule layer

New `Sources/AdRules.swift`. Each rule is a named function over a block's lines.

- **`counterfactualVeto`** — the reported bug. Veto when an opener match sits inside counterfactual or hypothetical framing and the block has no independent CTA evidence. Detect: `would be`, `would have been`, `could be`, `if … were`, `imagine`, `hypothetically`, `let's say`, `suppose`, within the same line as the opener or the one before it. *"That would be sponsored by XYZ"* → vetoed. *"This episode is sponsored by XYZ"* → untouched.
- **`interrogativeVeto`** — an opener inside a question (`?`, or leading `is this`/`are you`/`who`/`what`) with no CTA. Hosts discussing sponsorship, not reading one.
- **`selfPromoDemote`** — the show promoting itself (its own title, `patreon`, `our merch`, `subscribe to the show`) is not a paid ad. Demote rather than veto; some shows do read their own.
- **`entityRepetitionConfirm`** — the same brand-like token three or more times inside the span is strong confirmation. Real ad reads repeat the sponsor.

Every rule returns a reason string that lands in `evidence` (`"rule:counterfactualVeto"`), so the annotation UI already shows it — `DetectedRow` renders `evidence.first`.

**Acceptance:** a fixture test per rule, built from the real phrasing in `benchmarks/golden/`, including the exact reported case.

### W5. The segmental decoder

Only if W0 says it is needed. This is the item that fixes §1.3.

A **semi-Markov CRF** over the line sequence, states `{AD, CONTENT}`. Unlike a
per-line threshold it scores whole *segments*, so segment length is a modelled
quantity rather than a filter applied afterwards.

Score of a segmentation = for each segment, the sum of its per-line emission
log-odds (W1 + W3) + `log P(duration | state)` + a transition cost. Solve by the
standard O(N·L) dynamic program, `L` capped at the 99.5th percentile of labelled
block length in lines. For N ≈ 1,300 lines and L ≈ 250 that is a few hundred
thousand operations — negligible next to inference.

**The duration model is a non-parametric histogram**, log-spaced bins fit on the
651 labelled blocks with Laplace smoothing and a non-zero floor, shipped in the
policy file. Decision 6: the distribution is bimodal, and a single log-normal
would recover long blocks by making short ones less likely. Binned mass in both
regimes is the whole reason this does not compromise the 10 s–2 min case.

This subsumes the old gate stage:

| Old gate | Becomes |
|---|---|
| `minBlockSeconds` floor | low duration-bin mass — unlikely, not impossible |
| `minBlockSecondsAtEdge` | duration mass × position prior on the segment's lines |
| `mergeGapLines` | transition cost: leaving and re-entering AD is paid for twice |
| evidence density | emission log-odds averaged over the segment |

Two hard floors survive as sanity limits, not policy: `absoluteMinBlockSeconds`,
and the **single-line rule** — one transcript line, whatever its duration, needs
both an opener and a CTA. That closes mechanism **B** from §1.2, which no
duration model can catch because the line is genuinely long.

**Acceptance:**
- On the §1.3 replay, blocks split into ≥2 predictions drops from 5, and recovered ad time is reported against the 692 s baseline.
- Content preservation does not fall below the lexical floor of 0.9959. **A decoder that recovers long ads by eating content has failed**, and the split is visible because both numbers are reported.
- The four gold episodes keep all 13 true blocks.
- Short-band behaviour is reported separately: the 10 s–2 min bands must not lose coverage. Decision 6 exists to prevent it; W5 is where it is verified.

**Result (2026-08-26):** the exact Swift semi-CRF replay over the 18 dev
episodes reduced split blocks from 5 to 3 and fragmentation loss from 691.6 s
to 371.7 s, while increasing coverage in every duration band. It nevertheless
failed the non-negotiable precision gate: CPR was 0.9663, with 16 false-alarm
blocks and 2,244.5 s of content skipped. Model-only novel recall was 22/58
(0.3793), also below v2's 36/58. These inputs are raw, uncalibrated v2 scores,
so the failed experiment is not activated: the shipped v2 adapter is
shadow-only and cannot influence model-only output or lexical boundaries. The
semi-CRF implementation and policy remain available for a calibrated release,
which must pass this same replay before activation.

### W6. Wire into `Pipeline`, delete the inline fusion

- `Pipeline.process` stage 3 becomes: lexical → adapter probabilities (best-effort; `nil` on any failure) → `AdEngine.detect` → persist.
- **Delete `insertModelSegments`.** The engine returns final blocks; `Pipeline` inserts them.
- `redetect(_:)` runs the same path, so re-running detection and first-run detection can never disagree.
- `detectorVersion` on each segment becomes `"engine-v1+lexical-v2+model-v2"` — the full provenance triple, so the audit export can attribute a block to the exact combination that produced it.
- **`activeAdSegments` keeps only the user override filter.** The `skipModelBlocks` switch moves into the engine as a policy input (a model-only block is emitted or not), because that decision now needs the fused context. Uncalibrated model ⇒ model-only blocks are never skipped, whatever the switch says (decision 3).

**Acceptance:** `AdFusionTests` now exercises the production path. An episode processed before and after this change on the same transcript produces blocks that differ only where a gate or rule fired, and every difference is explained by a recorded reason.

### W6b. Fold the §1.3 replay into the scoring harness

The measurement in §1.3 was a one-off script. Make it a committed tool, because
every item below is judged by it.

- `benchmarks/` gains a replay that takes predicted blocks + ground truth and emits: per-duration-band coverage and miss rate, count of blocks split into ≥2 predictions, and ad-seconds lost to fragmentation.
- Run it for lexical-only, v2-as-shipped, W0, and W5 so §8's columns are all produced the same way.

**Acceptance:** re-running it against `reports/015-final-eval-v2.json` reproduces §1.3's numbers exactly. If it does not, §1.3 is wrong and must be corrected before anything is built on it.

### W7. Score before shipping

Not optional, and not "run the unit tests".

- Extend `benchmarks/` scoring to run the engine over the 99-episode corpus and the 4 gold episodes, reporting: false-alarm blocks, content-preservation rate, novel-block recall, and **a per-rule and per-gate rejection census** (how many blocks each rule killed, and on which shows).
- Record the result in `plans/AD-DETECTION-ENGINE.md` §8 before this plan is closed.
- **Gate:** content preservation must not drop below the lexical-only floor of 0.9959, and all 13 gold blocks must survive. Recall may go up or down; precision may not go down.
- If a rule kills a true block anywhere in the corpus, that rule is wrong — fix the rule, do not special-case the episode.

---

## 7. Order of work

**W0 → W6b → W1 → W2 → W3 → W4 → (W5 if W0 says so) → W6 → W7.**

W0 comes first because it is cheap and can retire W5. W6b comes second because
W0's result is meaningless without a committed way to measure it — do not judge
W0 by the throwaway script that produced §1.3.

W1 is then a prerequisite for everything (the engine cannot score what it cannot
see). W2–W5 are pure and land with tests before anything touches `Pipeline`. W6
is the only behaviour-visible commit. W7 gates the release.

## 8. Scoring results

Fill in on completion of W7. Leave "not run" rather than an estimate.

| Metric | Lexical only (floor) | v2 union (today) | + W0 hysteresis | W5 raw-v2 experiment (rejected) | Engine v1 (shipped) |
|---|---:|---:|---:|---:|---:|
| False-alarm blocks, dev | 5 | 5 | 7 | 16 | 5 |
| Content preservation, dev | 0.9959 | 0.9947 | 0.9873 | 0.9663 | **0.9959** |
| Model-only novel-block recall | 0 | 0.6207 | 0.7241 | 0.3793 | 0 |
| Gold blocks found (of 13) | — | 13 | not run | not run | **13** |
| Gold content wrongly skipped | — | 24.4 s | not run | not run | **0 s** |
| **Unskipped dev ad time** | 4975.7 s | **1828.8 s (25.6%)** | 1460.2 s | 787.4 s | 5001.4 s |
| **Blocks split into ≥2 predictions** | 2 of 74 | **5 of 74** | 4 of 74 | 3 of 74 | 2 of 74 |
| **Ad time lost to fragmentation** | 496.8 s | **691.6 s (37.8% of unskipped)** | 529.6 s | 371.7 s | 506.2 s |
| Coverage, < 60 s band | 33.1% | 64.1% | 64.3% | 95.7% | 29.6% |
| Coverage, 1–2 min band | 38.0% | 82.9% | 90.7% | 95.7% | 37.5% |
| Coverage, 2–5 min band | 25.6% | 74.8% | 79.0% | 87.1% | 25.4% |

Production W7 compiled the checked-in Swift engine sources and scored all 99
top-100 episodes plus the four gold episodes. Top-100 precision/recall was
0.8990/0.3606, CPR was 0.9968, and there were 18 false-alarm blocks. Across all
334 authoritative `labels-v2.json` blocks, precision/recall was 0.9085/0.3870
and CPR was 0.9969. All 13 gold blocks survived with no content skipped.

The rejection census contains 1 `gate:absoluteDuration`, 10
`gate:singleLine`, and 2 `rule:interrogativeVeto` rejections. The full-corpus
overlap audit found no rule-vetoed candidate overlapping a labelled true ad.
The duration histogram is fitted to the authoritative 334-block
`labels-v2.json`; the older `labels-v2-attempt2.json` has 651 blocks and is
recorded in the replay artifact as stale rather than silently substituted.

The three per-band coverage rows are the guard on decision 6. **A change that
lifts the 2–5 min row while dropping the 1–2 min row has not worked**, however
good the headline looks.

### The other half of §1.3

30.4% of sub-60 s blocks are missed **entirely** — a worse miss rate than any
longer band. That is a recall problem in the emissions, not a structure problem,
and this plan does not fix it; W5 helps blocks it already finds. It is the
largest remaining hole in *block count* once fragmentation is closed, and it is
v3's headline target (`plans/AD-DETECTION-MODEL-V3.md` §2.3).

**What v3 needs from this plan, and cannot start without:**

1. **A frozen decoder policy.** v3's gate is scored through it, and its baseline
   B0 is measured through it. It must stop moving before v3 can be judged.
2. **The committed replay harness (W6b).** v3's per-band and per-category
   diagnostics are produced by it.

Ship both before v3 begins evaluation. v3's emissions work can proceed in
parallel; only its measurement is blocked.
