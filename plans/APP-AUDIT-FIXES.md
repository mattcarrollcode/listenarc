# ListenArc — audit of `app/`, and the plan to fix it

**Status:** Implemented in `dce4ba6`; verified green · **Created:** 2026-08-26 · **Owner:** @mattcarrollcode

**Migration plan:** §10 — ad-detection-model v3, **full integration, no gates**: v3 ships active and contributes to persisted segments. The lexical parser is already on v3 as of `709a5ae`; no work outstanding there.

### Implementation status

`dce4ba6` implements §1–§6 and §10. Verified on this machine: `xcodebuild test`, iPhone 17 Pro simulator, **62 tests, 0 failures, 1 skipped**. §2's red test is green; v3 is live (`schemaVersion 3`, `modelVersion v3`, isotonic calibration, `threshold 0.88`), the shipped config is 219,456 bytes with no developer paths, detection runs off the main actor with one shared regex pass, and `installBundle` stages, compiles, and swaps atomically.

Three things were found wrong or missing during review and are now fixed:

| Issue | Resolution |
|---|---|
| **ATS narrowed to the wrong key.** `NSAllowsArbitraryLoadsForMedia` exempts AVFoundation loads only — but RSS, artwork, and *enclosure downloads* all use `URLSession`. HTTP publishers would have kept streaming and silently lost feed refresh and downloading. | Restored `NSAllowsArbitraryLoads`, kept the media key, and narrowed by domain instead: `itunes.apple.com` is pinned back to full ATS enforcement with a justification comment in `project.yml` (§6.1). |
| **No test covered the signal-sharing reconstruction.** §4.5.1's equality test guards `AdDetector` only; the risky part is `Signal.withoutFollowingText`, which rebuilds the look-ahead-free view `AdEngine` used to compute itself. | Added `testEngineFeaturesIgnoreTheDetectorLookAhead` (per-line) and `testPrecomputedSignalsProduceIdenticalEngineBlocks` (end-to-end). Both pass — the reconstruction is exact. |
| **The Core ML forward pass was unverified by any automated run.** §10.7.1's release-parity test `XCTSkip`s on the simulator, which is the only environment CI runs. | Added `testBundledV3ProducesNonDegenerateProbabilitiesEverywhere`, which runs the real model in the simulator and catches the degenerate failures (won't load, wrong count, out-of-range, all-zero tensor). Parity itself still needs macOS Core ML or a device — see the caveat below. |

**Known coverage gap, accepted:** exact release parity (§10.7.1) cannot run in CI. Xcode 26.6's iOS-simulator Core ML backends do not execute this v3 MIL program correctly — GPU/ALL returns an all-zero tensor, so `AdModelStore` forces `.cpuOnly` under `targetEnvironment(simulator)`, and CPU diverges from the release. Tokenizer and windowing parity *are* covered in CI; the forward pass is covered only for non-degeneracy. Run the full parity test on a physical device before shipping.

Baseline commit: `5b32064`. Scope: `app/` only. `ad-detection-model/` and `benchmarks/` are read-only here.

Everything below was **verified against a real build and a real run** on this machine — Xcode 26.6, iPhone 17 Pro simulator, iOS 26.5 SDK. Nothing here is inferred from reading alone. Where a number appears, the measurement that produced it is named.

**What is genuinely good, and must not regress:** the app compiles clean under Swift 6 strict concurrency with zero warnings. Concurrency annotations are careful and load-bearing (`ObserverBox`, the `nonisolated` artwork factory, the `CoreMLModelBox`), and the comments explaining them are accurate. `AdDetector` is a disciplined literal port. The transcript-rendering work in `PERFORMANCE-AND-FIXES.md` landed and its regression guard is real. This audit is about the layer above that.

---

## 0. Findings, ranked

| #                | Finding                                                                                                                                                                                                            | Severity              | Evidence |
| ---------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------- | -------- |
| **C**      | The shipped 32 MB Core ML model is**loaded on every episode and never used for a single prediction**. Detection is 100 % lexical.                                                                            | **Critical**    | §3      |
| **B**      | `main` ships a **failing test**. `** TEST EXECUTE FAILED **`, 46 tests / 1 failure.                                                                                                                      | **Critical**    | §2      |
| **D**      | **~833 ms of blocked main thread per episode**, of which ~368 ms is the identical regex pass run twice.                                                                                                      | **High**        | §4      |
| **A**      | **2,671 build artifacts (130 MB) committed to git**; `.gitignore` missed one directory. `.git` is 148 MB.                                                                                                | **High**        | §1      |
| **E1**     | Download filenames can**collide across episodes**, silently binding the wrong audio to an episode.                                                                                                           | **High**        | §5.1    |
| **E2**     | `installBundle` is **not atomic** and validates nothing before overwriting a working model release.                                                                                                        | **Medium**      | §5.2    |
| **F**      | ATS fully disabled; four podcasts auto-subscribed on first launch; debug hooks ship in release.                                                                                                                    | **Medium**      | §6      |
| **E3–E9** | Dead branches, an unsynchronized`var`, a leakable continuation, 25 silent `try? save()`.                                                                                                                       | **Low–Medium** | §5.3    |
| **H**      | Model v3 is to be**fully activated with no gate**. It carries a `calibration` block, so the activation path is already wired — the risks move to the operating point, main-actor cost, and stale UI copy. | **High**        | §10     |

The ordering is deliberate. **§3 is the finding that matters** — it means the entire model-integration effort in `MODEL-INTEGRATION-V2.md` and the fusion half of `AD-DETECTION-ENGINE.md` is, in production, dead code. Fix it or delete it, but do not ship it in its current state.

---

## 1. The repository is carrying 130 MB of build output

### 1.1 What is committed

```
tracked files under app/ ......... 2,731
of which app/.build-device/ ...... 2,671   (130 MB on disk, 3,605 objects in history)
actual source + resources ........    60
```

`.gitignore` ignores `.build/`, `app/.build/`, `app/.build-release/`, and `app/.build-agents/` — and **misses `app/.build-device/`**, which is where the device build lands. So object files, `.swiftmodule`s, header maps, `.dia` diagnostics, and entitlement plists for every `arm64` build since Aug 24 are in the history. `.git` is **148 MB** for a repo whose source is ~11k lines of Swift.

```
$ git check-ignore -q app/.build-device && echo YES || echo NO
NO
```

### 1.2 There are two Xcode projects in `app/`, and it breaks the build

```
$ cd app && xcodebuild -list
xcodebuild: error: The directory app contains 2 projects,
including multiple projects with the current extension (.xcodeproj).
Specify the project to use with the -project option.
```

`Dop.xcodeproj` (last written Aug 24) sits alongside the `xcodegen`-generated `ListenArc.xcodeproj`. Both are gitignored, so this is local-only — but **every `xcodebuild` invocation that does not pass `-project` fails**, including the obvious ones a new contributor or an agent will try first.

### 1.3 There is no CI

No `.github/`, no workflow file anywhere in the repo. This is the direct cause of §2: a red test was committed and nothing objected.

### 1.4 Fix

1. Add `app/.build-device/` and `app/.uv-cache/` to `.gitignore`.
2. `git rm -r --cached app/.build-device` and commit. This stops the bleeding; it does **not** shrink `.git`.
3. **Decide explicitly** whether to rewrite history. The 130 MB is already in every clone. If this repo is private and single-author, `git filter-repo --path app/.build-device --invert-paths` followed by a force-push is cheap and worth it. If anyone else has cloned it, leave history alone and accept the size. *This is a judgement call about the repo's collaborators, not about the code — decide it before doing it.*
4. Delete `app/Dop.xcodeproj`. It is stale and generated output; `xcodegen generate` reproduces the real one.
5. Replace the ignore pattern `app/.build*` for all four build directories rather than listing them individually, so the next new build directory cannot repeat this.
6. Add a minimal GitHub Actions workflow: `xcodegen generate` → `xcodebuild test` on an iOS simulator. §2 is the proof it is needed.

---

## 2. `main` ships a failing test

```
Test Suite 'AdModelAdapterTests' failed
  AdModelAdapterTests.testDecodeReferenceStillUsesOriginalThresholdAndDurationConstants
  AdModelAdapterTests.swift:128: XCTAssertTrue failed —
      "each reference run is five seconds and must be dropped"
Executed 46 tests, with 1 failure (0 unexpected)
** TEST EXECUTE FAILED **
```

Introduced by `07984a8` ("Implement policy-driven ad detection engine") — the most recent substantive commit.

### 2.1 The test is wrong, not the code

`app/Tests/AdModelAdapterTests.swift:105`:

```swift
let lines = (0..<3).map { TranscriptSegment(start: Double($0 * 5),
                                            end: Double($0 * 5 + 5), ...) }
let config = AdModelConfig(..., threshold: 0.96, mergeGapLines: 3, minBlockSec: 8)
let blocks = AdModelDetector.decode(lines: lines,
                                    probabilities: [0.99, 0.1, 0.99], config: config)
XCTAssertTrue(blocks.isEmpty, "each reference run is five seconds and must be dropped")
```

Trace it through `AdModelDetector.decode`:

- `adLineIndices` = `[0, 2]` (0.99 and 0.99 clear the 0.96 threshold).
- Merge test for line 2: `2 - 0 - 1 = 1` lines of gap, and `1 <= mergeGapLines (3)` → **merge**.
- One run, `(0, 2)`. Duration = `lines[2].end - lines[0].start` = `15 - 0` = **15 s** ≥ `minBlockSec` 8 → kept.

The assertion assumes two independent 5-second runs. The config it passes merges them into one 15-second run, exactly as `mergeGapLines: 3` specifies. The premise contradicts the fixture.

### 2.2 Fix

Rewrite the fixture so it tests what its name claims — that the duration floor still bites. Either separate the two ad lines by more than `mergeGapLines` (so they stay independent 5 s runs and are both dropped), or set `mergeGapLines: 0`. **Do not** change `decode` to make the current assertion pass; the merge behaviour is correct and `AdModelDecodeTests` and `WindowingParityTests` both depend on it.

Then land §1.6 (CI) so this cannot recur.

---

## 3. The Core ML model is inert. This is the finding that matters.

The app bundles a 32 MB Core ML model, a 228 KB WordPiece vocabulary, a windowing implementation, a token-level decoder, a calibration layer, an adapter protocol, and a fusion engine. **In production, not one of them influences a single ad segment.** Detection is the lexical detector and nothing else. *(Version note: at this audit's `5b32064` baseline that detector was `lexical-v2`; `709a5ae` has since replaced it with `lexical-v3`. Nothing else in this section changes.)*

### 3.1 The proof, one link at a time

**Link 1 — the shipped release declares no calibration.**

```
$ python3 -c "import json; c=json.load(open('app/Dop/Resources/AdModel/admodel-config.json')); \
              print('calibration present:', 'calibration' in c)"
calibration present: False
```

**Link 2 — no calibration means `isCalibrated` is false.** `AdModel/AdModelAdapter.swift:288`:

```swift
var isCalibrated: Bool { calibration != nil }
```

**Link 3 — an uncalibrated adapter is never asked for probabilities.** `Sources/Pipeline.swift`, in `detectAndPersist`:

```swift
adapter = try await AdModelStore.shared.makeAdapter()   // loads the 32 MB MLModel
modelIsCalibrated = adapter.isCalibrated                // false
if modelIsCalibrated {
    modelProbabilities = try await adapter.lineProbabilities(for: transcript)
} else {
    // "Do not spend a Core ML pass on probabilities the engine is forbidden to consume."
    modelProbabilities = nil
}
```

**Core ML inference never runs.** The comment is honest about the intent; the effect is that the model is loaded and discarded.

**Link 4 — the engine's shadow path is also empty.** `AdEngine.detect` builds `shadowModelIntervals` only when `!suppliedModel.isEmpty`, and `suppliedModel` is `modelProbabilities ?? []` = `[]`. So there is not even an audit trace. Every model-related branch in `AdEngine` — model interval decoding, hysteresis, the semi-Markov decoder's model emissions, `modelOnly`, `meanModelProbability`, `confidencePercent` — is unreachable in production.

**Link 5 — `emitModelOnly` is false for the same reason**, so `mayPersistModelOnly` is false, so the `guard block.source != .model || mayPersistModelOnly` in the persistence loop can never admit a model block.

### 3.2 The costs this imposes for nothing

- **32 MB of app size.** `AdClassifier.mlpackage` is 32 MB; `vocab.txt` is another 228 KB.
- **A full `MLModel` load per detection pass.** `makeAdapter()` → `load()` → `MLModel(contentsOf:configuration:)` with `computeUnits = .all`. The `AdModelStore` actor caches it after the first load, but the first episode of every app launch pays a 32 MB model load and the memory stays resident for the process lifetime — to be used zero times.
- **Provenance that misrepresents what ran.** Every `AdSegment` is stamped `detectorVersion = "engine-v1+lexical-v2+model-v2"` (on `main`, now `engine-v1+lexical-v3+model-v2`). The `model-v2` component asserts a contribution that did not happen. Any future analysis of exported annotations will read this as model-influenced output.

### 3.3 The release failed its own quality gate

```json
"gatePassed": false,
"experimental": true,
"failedCriteria": ["fusedCprDev", "goldCpr", "zeroFusedFalseAlarmsDev"]
```

`AD-DETECTION-ENGINE.md` records the decision to reject "uncalibrated W5 activation" — so this state is *intentional*. The problem is that the intent is invisible at runtime: the app behaves as though a model is participating, ships its full weight, and stamps its version onto every row.

### 3.4 It also leaks a developer path into the shipped bundle

```json
"evaluationReport": "ad-detection-model/reports/015-final-eval-v2.json"
```

An absolute path from this machine, shipped inside the app bundle.

### 3.5 Fix — pick one, deliberately

This is a product decision, not a refactor. The two coherent end states:

**Option A — ship lexical-only, honestly.** Stop bundling the model until a calibrated release exists that passes its gate.

- Remove `AdClassifier.mlpackage` and `vocab.txt` from the target's resources (keep them in the repo for the v3 work).
- In `detectAndPersist`, skip `makeAdapter()` entirely when no model is bundled — do not load 32 MB to discard it.
- Set `modelVersion` to `"model-none"` so provenance tells the truth.
- **App shrinks by ~32 MB and behaviour does not change at all.**

**Option B — finish the calibration and turn the model on. This is the chosen path**, planned in full in **§10**. A calibrated v3 release exists; it is `gatePassed: false`, and the decision is to ship it active anyway as a deliberate recall-for-precision trade (§10.5). This supersedes Option A and the "until `gatePassed: true`" condition below it.

Either way, do these three now, independent of the choice:

1. **Guard against silent inertness.** Add a test asserting that if a model is bundled, `AdModelStore.shared.makeAdapter().isCalibrated` is true — so "we shipped a model that cannot fire" is a red build, not a discovery six months later. *(Carried forward as §10.7.2.)*
2. **Fix provenance.** `modelVersion` must be `"model-none"` whenever probabilities were not consumed, regardless of what the adapter reports.
3. **Strip the absolute path** from `admodel-config.json` before it is bundled.

---

## 4. ~833 ms of blocked main thread per episode, half of it duplicated work

### 4.1 Measured

`Pipeline` is `@MainActor`. `detectAndPersist` calls `AdDetector.detect` and `AdEngine.detect` **synchronously**, so both run on the main actor and block the UI for their full duration.

I measured this by adding a temporary test against the bundled 1,327-line / 82-minute fixture (`SampleTranscriptLarge.json`), with the real shipped `engine-policy.json`, warmed regex caches, Debug build, iPhone 17 Pro simulator. The temporary test has been removed; the numbers:

```
POLICY mode=semiCRF maxSegmentLines=250 version=engine-v1
LINES=1327 durationSec=4917.36

AdDetector.detect ....... 376 ms
AdEngine.detect ......... 457 ms
                          -------
TOTAL ................... 833 ms   ← main actor, blocked

AdDetector.evidence pass . 368 ms over 1,327 lines   ← and it runs TWICE
```

A Mac simulator in Debug is not a phone, and Release will be faster — but the shape is a **hang, not a hitch**, and it happens on first processing *and* on every `redetect`, which the Settings UI invites the user to trigger.

### 4.2 The dominant cost is the same regex pass computed twice

`AdDetector.detect` (`AdDetector.swift:216`):

```swift
let signals = segments.map { evidence($0.text) }
```

`AdEngine.buildLineFeatures` (`AdEngine.swift:~420`):

```swift
let signals = transcript.map { AdDetector.evidence($0.text) }
```

Identical input, identical pure function, identical result — computed twice, at **368 ms each**. That is ~44 % of the total detection cost, recomputed for nothing. `evidence` runs three large alternation `NSRegularExpression`s plus four normalisation regexes over every transcript line, so it is by far the most expensive thing in the pipeline.

### 4.3 A stale comment is actively misleading

`Pipeline.redetect`:

```swift
/// Re-run detection on a stored transcript. 31 ms measured, so it's fine to
/// call this after any detector change.
```

31 ms was true for `lexical-v2` alone. With the policy engine it is **~833 ms — 27× the documented figure.** The comment is now an argument for doing something that is no longer safe.

### 4.4 The policy is re-parsed from disk on every pass

`AdEnginePolicyStore` documents itself as "a single seam for the importer and for **future policy caching** with file-date invalidation" — but `load()` does a `Data(contentsOf:)` + `JSONDecoder().decode` + `validate()` on every call, and `detectAndPersist` calls it once per episode. The caching the comment describes was never written.

### 4.5 Fix

1. **Compute `evidence` once and pass it down.** Add an overload `AdDetector.detect(_:signals:)` and have `AdEngine` build line features from signals the caller already has. This is a pure-function refactor with no behaviour change and it removes ~368 ms — the single highest-value performance fix available. Guard it with an equality test: `detect(segments)` must equal `detect(segments, signals: segments.map(evidence))`.
2. **Get detection off the main actor.** `AdDetector` and `AdEngine` are already pure, `Sendable`-friendly, and free of SwiftData and UI. Move the call into a `Task.detached(priority: .userInitiated)` and hop back to the main actor only to persist. Nothing about the current types prevents this.
3. **Cache the policy** in `AdEnginePolicyStore` keyed on the imported file's modification date, which is what its own doc comment already promises.
4. **Update the `redetect` comment** with a re-measured figure once 1 and 2 land.
5. Add a performance regression test in the shape of `TranscriptPerformanceTests` — that file is the right precedent and already proves the team will maintain one.

---

## 5. Correctness defects

### 5.1 Download filenames can collide, binding the wrong audio to an episode — High

`BackgroundWork.swift`:

```swift
static func safeName(_ s: String) -> String {
    let allowed = CharacterSet.alphanumerics
    let scalars = s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
    return String(String(scalars).suffix(80))
}
```

Two lossy transforms compose badly: **every** non-alphanumeric collapses to `_`, and then only the **last 80 characters** survive.

- `https://ex.com/a/1` and `https://ex.com/a-1` → both `https___ex_com_a_1`.
- Any two GUIDs sharing a suffix past 80 characters collide — and long URL-shaped GUIDs with a common CDN prefix are the normal case in podcast RSS.

This is not cosmetic, because `reconcileDownloads` re-attaches audio **by recomputing this name**:

```swift
for episode in all where episode.localFileName == nil {
    let name = BackgroundDownloader.fileName(for: episode.guid, url: url)
    if FileManager.default.fileExists(atPath: path.path) {
        episode.localFileName = name    // ← may be another episode's audio
    }
}
```

On a collision the app silently plays the wrong episode's audio against this episode's transcript and ad segments.

**Fix:** derive the name from a SHA-256 of the full GUID (`import CryptoKit`), keeping the extension. Fixed length, collision-free, still deterministic across launches — which is the property `reconcileDownloads` actually needs. Migrate existing files by walking `Episode.localFileName` once on launch, or simply let the old names stand and only apply the new scheme to new downloads.

### 5.2 `installBundle` is not atomic and validates nothing — Medium

`AdModelStore.installBundle` deletes and copies `AdClassifier.mlpackage`, `config.json`, and `tokenizer` **one at a time**, after having already cleared the cache and removed the compiled model. A throw partway through (disk full, permissions, a security-scoped URL expiring) leaves the models directory holding a **new package with the old config**, or a package with no tokenizer. Both are silently wrong rather than absent: `source` reports `.installed` because `AdClassifier.mlpackage` exists, so the store commits to the broken release.

It also never checks that the incoming `config.json` decodes, or that `schemaVersion == 2`, **before** destroying the working release.

**Fix:** validate first — decode the config and assert the schema before touching anything. Then stage into a sibling temp directory and swap with `FileManager.replaceItemAt`, so the install is all-or-nothing.

### 5.3 Smaller defects

| Where                                      | Defect                                                                                                                                                                                                                                                                                                              |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Transcription.swift` `availability()` | `if installed.contains(…) { return .ready }` followed by `return .ready`. **Both arms are identical**, so the `await SpeechTranscriber.installedLocales` fetch is pure cost and the intended distinction between "installed" and "downloadable" was lost. Either use it or delete it.                  |
| `BackgroundWork.swift`                   | `systemCompletionHandler` is an unsynchronized `var` on an `@unchecked Sendable` class, **written from the main thread** (`AppDelegate`) and **read/cleared on the URLSession delegate queue**. Every other mutable field on this class is lock-guarded. Put it behind the same lock.           |
| `BackgroundWork.swift`                   | A second`download(guid:)` for the same GUID **overwrites the first continuation**, which is then never resumed — that task hangs forever, holding a `Pipeline` admission slot. `Pipeline` prevents this today, but nothing at this layer enforces it. Resume the displaced continuation with an error. |
| `Services.swift` `FeedParser`          | `if item != nil { } else if feed.artworkURL == nil { … }` — an **empty branch**; episode-level `<itunes:image>` is silently dropped. Separately, `private var path: [String]` is appended and popped but **never read** — dead state.                                                          |
| `AdEnginePolicy.swift`                   | `Decode.Mode.init(from:)` silently coerces an unknown mode to `.hysteresis`, **directly contradicting** `Decode.init(from:)`, which throws on an unknown mode. The `Mode` decoder is unreachable from the real path — dead code encoding the opposite policy. Delete it.                             |
| `AdEnginePolicy.swift`                   | `validate()` requires `!brandStopwords.isEmpty`, but both the memberwise init and the decoder **default it to `[]`** — a default that can never validate. Make the parameter required.                                                                                                                 |
| `AdFusion.swift`                         | `var hasLexical: Bool { includesLexical }` — a redundant alias with no callers.                                                                                                                                                                                                                                  |
| App-wide                                   | **25 `try? …save()` sites.** Every SwiftData write silently swallows failure; a full disk or a constraint violation produces no user signal and no log entry. At minimum route them through one helper that logs via `Logger` and sets `Pipeline.lastError`.                                           |

---

## 6. Shipping posture

### 6.1 App Transport Security is fully disabled

`project.yml:57` and `Info.plist`:

```yaml
NSAppTransportSecurity:
  NSAllowsArbitraryLoads: true
```

Plaintext HTTP for *any* host. Podcast RSS and enclosure URLs genuinely are still served over HTTP by some publishers, so a blanket exemption is the easy path — but App Store review asks for a justification for exactly this key, and it also covers the iTunes Search API calls, which are HTTPS and do not need it. Narrow it to what actually requires it, and record the reason in `project.yml` next to the key.

### 6.2 New users are auto-subscribed to four podcasts before any consent

`RootView.seedIfEmpty()` runs on first launch and, with no onboarding and no prompt, hits the iTunes Search API and four RSS feeds to subscribe the user to *The Indicator from Planet Money*, *The Economics of Everyday Things*, *Waveform*, and *Search Engine*. Its own comment says **"Remove once onboarding exists."** It is network activity and a library mutation on first launch that the user did not ask for.

### 6.3 Debug hooks ship in the release binary

`autoPlayIfRequested`, `seedQueueIfRequested`, and `autoProcessIfRequested` live in a plain `extension RootView` with **no `#if DEBUG`**. Each reads a `UserDefaults` key (`autoPlay`, `seedQueue`, `autoProcess`, `openSample`) that is settable by launch argument. They start playback, mutate the queue, and run the pipeline. Wrap them in `#if DEBUG`.

### 6.4 Smaller

- `addPodcast` silently caps at `parsed.items.prefix(50)`. Older episodes are simply invisible, with no UI indication that the feed was truncated.
- `Pipeline.progressObjects` is never cleaned (the comment says deliberately, to keep failure text readable) and so grows for the process lifetime — one `EpisodeProgress` per episode ever touched. Bound it, or clear entries on a successful terminal state.

---

## 7. Order of work

**Now — the build is red and the binary is misleading**

1. §2 — fix the failing test's fixture. *(minutes)*
2. §1.4 — gitignore, untrack `app/.build-device`, delete `app/Dop.xcodeproj`. *(minutes)*
3. §1.6 — CI running `xcodegen generate` + `xcodebuild test`. *(an hour)*
4. §3.5 — **decide Option A or B, and make the binary match the decision.** Plus the three unconditional items: the calibration guard test, honest provenance, strip the absolute path. *(Option A is a day; it removes 32 MB.)*

**Next — performance**
5. §4.5.1 — compute `evidence` once. Removes ~368 ms; pure refactor, no behaviour change.
6. §4.5.2 — move detection off the main actor.
7. §4.5.3–5 — policy caching, the stale comment, a regression test.

**Then — correctness**
8. §5.1 — hash-based download filenames. Highest-severity remaining bug.
9. §5.2 — atomic, validated `installBundle`. **Prerequisite for §10.3.7.**
10. §5.3 — the table, top to bottom.

**Alongside — the v3 model migration**
11. §10.3 — **pin the operating point** (recommended 0.88) in both `config.threshold` and `policy.decode.enterThreshold`. Settle this before the bundle swap; it decides what the model actually does.
12. §10.6.2 — schema-3 routing in `AdModelStore`. Small, and independent of the bundle.
13. §10.6.1, .4 — swap the bundle, ship the slimmed config. **Requires step 6 (§4.5.2) to have landed** — §10.6.5 is a hard prerequisite, not advice.
14. §10.6.3, .6, .7 — provenance, fixture regeneration, UI copy.
15. §10.7 — the six tests, release parity (§10.7.1) first.
16. §10.9 — re-measure per-episode cost and compare real-world false-alarm rate against the predicted 0.167.

**Before any release**
17. §6.1 — narrow ATS.
18. §6.3 — `#if DEBUG` the debug hooks.
19. §6.2 — replace first-run auto-subscribe with real onboarding, or gate it.

---

## 8. Non-goals

- **Do not touch `AdDetector`'s patterns, constants, or control flow.** `AD-DETECTION-ENGINE.md` is right about this: its precision depends on being a literal port of the Python reference. §4.5.1 changes only *how many times* `evidence` is called, never what it computes — hence the equality test.
- **Do not tune the engine policy.** Nothing in this audit is a detection-quality claim. Policy values belong to `AD-DETECTION-MODEL-V3.md` and its score harness.
- **English only.** The lexical patterns, the WordPiece vocabulary, and the MiniLM checkpoint are all English. Nothing here is a step toward other languages.
- **Do not add tests to the lexical parser.** `AdDetectorTests` covers it. It is frozen (see the first non-goal), and a frozen component does not need new coverage.
- **Do not add a `gatePassed` check.** Full activation is the decision (§10). `gatePassed: false` stays in the config as a release record that nothing reads; the `experimental` badge in Settings is the signal that remains.
- **Do not change `engine-policy.json` beyond the operating-point pin.** It is otherwise the policy v3 was evaluated with (§10.4), which is the only reason the release's numbers predict app behaviour. `decode.enterThreshold` moved 0.96 → 0.88 deliberately; anything further is a re-fit and needs its own re-measurement.
- **Do not rewrite git history without deciding §1.4.3 first.** That is a call about who has already cloned this repo, not a code change.

---

## 10. Migrate to ad-detection-model v3 — full integration, no gates

**Decision: v3 ships active.** No `gatePassed` guard, no shadow mode, no staged rollout. The model contributes to persisted ad segments from the first episode processed.

State the trade once, then build for it: v3 fails 6 of 9 of its own quality criteria, so this buys a large recall gain (§10.5 puts it at ~4.4× the lexical layer alone) and pays for it in occasional wrongly-skipped content (~0.74 % of content time, and at least one false block on roughly 1 in 6 ad-free episodes). Everything below is written to make that trade land cleanly and be measurable afterward — not to re-argue it.

### 10.1 Where the two sides stand

**Shipped, in `app/Dop/Resources/AdModel/admodel-config.json`:**

```
schemaVersion .... 2        modelVersion .... v2
calibration ...... absent   →  isCalibrated false  →  inference never runs (§3)
```

**Target, in `ad-detection-model/releases/adclassifier-v3/`:**

```
schemaVersion .... 3        modelVersion .... v3
calibration ...... isotonic, 7,762 knots     ECE 0.0091
artifact ......... 33.9 MB  (sha256 7a71361d…)  bundle 35.3 MB
latency .......... 0.862 s per 60 min audio  (ANE + CPU, release bench)
tokenizer ........ present  sample/expected.json — slug -lGj0zkLkz8, 32 lines
gatePassed ....... false    experimental .... true
```

### 10.2 What "no gates" means mechanically — it is smaller than it looks

The activation path is already wired end to end. It is dormant only because v2 has no calibration block:

- `Pipeline.swift:582` — `if modelIsCalibrated` is what decides whether inference runs at all.
- `AdEngine.swift:157` — shadow intervals are built only `if !modelIsCalibrated`. A calibrated model bypasses the shadow path entirely and goes straight into fusion.
- `AdEngine.swift:186` — `shouldEmitModelOnly = modelIsCalibrated ? (emitModelOnly ?? policy.modelOnly.emit)`, and the shipped policy sets `modelOnly.emit: true`.

**v3 carries a calibration block. So the moment schema 3 loads, v3 is live in fusion and emitting model-only blocks.** The integration is: open the schema gate, swap the bundle, then fix what that exposes. There is no activation switch to write.

Two flags stay in the config as metadata. `gatePassed: false` is read by nothing — **leave it that way; do not add a check.** `experimental: true` *is* read (`QueueSettings.swift:300` appends `· experimental`) — see §10.6.7.

### 10.3 Pin the operating point — the one thing that must be settled first

There is a discrepancy in the release's own numbers. `config.threshold` is `0.96` and the shipped policy's `decode.enterThreshold` is `0.96`, but the headline `finalEvaluation` adRecall of **0.728** corresponds to a curve row at threshold **≤ 0.88**. At 0.96 the same curve reports 0.662. The full measured curve:

| threshold      | adRecall        | contentLoss      | falseAlarmBlocks | earlyStartRate |
| -------------- | --------------- | ---------------- | ---------------- | -------------- |
| 0.50           | 0.728           | 0.0075           | 26               | 0.385          |
| 0.70           | 0.728           | 0.0074           | 25               | 0.385          |
| 0.80           | 0.728           | 0.0073           | 24               | 0.385          |
| **0.88** | **0.728** | **0.0072** | **23**     | 0.385          |
| 0.92           | 0.713           | 0.0071           | 22               | 0.385          |
| 0.96           | 0.662           | 0.0068           | 21               | 0.385          |
| 0.99           | 0.621           | 0.0067           | 21               | 0.385          |

**Recommendation: 0.88.** It is the knee — identical recall to every lower threshold with the fewest false-alarm blocks of that group. Against the currently-configured 0.96 it buys **+0.066 recall for +2 false-alarm blocks across 244 episodes**. Going below 0.88 is strictly worse: same recall, more false alarms.

Two consequences worth internalising:

1. **`earlyStartRate` (0.385) and `earlyContentSeconds` (57.06) are flat across the entire curve.** Threshold tuning cannot fix early starts — that is boundary placement, not a decision threshold. If early starts matter to the listening experience, it is a separate padding/boundary change and no choice made here will help.
2. **There are two thresholds and only one is authoritative for fusion.** `config.threshold` drives `AdModelDetector.decode` (the standalone decoder); `policy.decode.enterThreshold` drives `AdEngine.decodeModelIntervals` (`AdEngine.swift:531`), which is the path that actually produces persisted segments. They agree today at 0.96 purely by coincidence. Set both, and add the drift test in §10.7.3.

### 10.4 The de-risking fact: v3 was evaluated with the exact policy the app ships

```
sha256(app/Dop/Resources/AdModel/engine-policy.json)     = a0479bd370ec222a…
finalEvaluation.report.inputs.decoder.policySha256       = a0479bd370ec222a…
                                                  version = engine-v1
```

Byte-identical **as evaluated**. This is unusually good news and it carries two implications:

- **v3's measured numbers are a prediction of app behaviour, not a lab configuration.** §10.5's expectations can be trusted, and post-launch reality can be checked against them directly.
- **Any *further* change to `engine-policy.json` invalidates every number in this section.** If the policy ever needs re-fitting, that is a separate change with its own re-measurement.

**Resolved tension — read this before treating the sha as a guarantee.** §10.3 requires pinning the operating point in *both* places, and `decode.enterThreshold` lives in this file. Those two instructions could not both be satisfied. The pin won, correctly: leaving `enterThreshold` at 0.96 would have left the fusion path — the one that produces persisted segments — running at an operating point nobody chose, with `config.threshold` silently inert beside it.

As shipped, `engine-policy.json` is `d97948ee16c322ef…`: identical to the evaluated policy **except** `decode.enterThreshold`, moved 0.96 → 0.88. So §10.5's predictions still hold, and hold *better* than they would have — the release's headline `adRecall` of 0.728 is a curve row at threshold ≤ 0.88, which 0.96 would not have delivered (0.662). The sha no longer matches; the operating point now does. That is the right trade, but it means the guarantee above is now "one known, deliberate delta" rather than "byte-identical" — and every future edit to this file has to be measured, not assumed.

### 10.5 What users will actually experience

The six failing criteria, translated into behaviour (at the 0.88 operating point, over the release's evaluation set):

| Measure             | Value  | What a listener notices                                                                                                                                                             |
| ------------------- | ------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| adRecall            | 0.728  | Most ads now get caught. Lexical-v3 alone measures `recallSec` **0.164** over the 244-episode v3 corpus (`benchmarks/data/analysis/lexical_v3_corpora.json`) — so this is roughly a **4.4× improvement**, and it is the entire point of the migration. |
| hardNegativeFpr     | 0.167  | Roughly**1 in 6 ad-free episodes** gets at least one wrongly-skipped block.                                                                                                   |
| contentLoss         | 0.0074 | ~0.74 % of content time wrongly skipped — about**26 seconds in a 60-minute episode**.                                                                                        |
| earlyStartRate      | 0.385  | ~38 % of blocks start early, clipping the tail of the preceding content.                                                                                                            |
| earlyContentSeconds | 57.06  | Cumulative early-clipped content across the evaluation set.                                                                                                                         |
| sub60MissRate       | 0.357  | Short ads (< 60 s) are still missed about**a third** of the time.                                                                                                             |

Net: substantially more ads caught, at the cost of occasionally clipping content. The user's escape hatch already exists and stays — `Skip model-detected ads` in `QueueSettings.swift:146`, defaulting to `true` (`Models.swift:37`).

### 10.6 The work

**1. Swap the bundle.**

| Destination                                          | Source                                                                               |
| ---------------------------------------------------- | ------------------------------------------------------------------------------------ |
| `app/Dop/Resources/AdModel/AdClassifier.mlpackage` | `releases/adclassifier-v3/AdClassifier.mlpackage` (33.9 MB, sha256 `7a71361d…`) |
| `app/Dop/Resources/AdModel/admodel-config.json`    | v3`config.json`, **slimmed** — see item 4                                   |
| `app/Dop/Resources/vocab.txt`                      | `releases/adclassifier-v3/tokenizer/vocab.txt`                                     |
| `app/Dop/Resources/AdModel/engine-policy.json`     | **unchanged, byte-identical** — §10.4 depends on it                          |

**2. Open the schema gate.** `AdModelStore.swift:136` hard-guards `schemaVersion == 2` in `makeDetector()`; `:147` switches on it in `makeAdapter()` with only `case 2`. Replace the guard with a supported-set check and add an explicit `case 3`.

`AdModelConfig` decodes v3's config **unchanged** — every required key (`schemaVersion`, `modelVersion`, `experimental`, `gatePassed`, `failedCriteria`, `windowTokens`, `strideTokens`, `threshold`, `mergeGapLines`, `minBlockSec`) is present with the same name and type, and `calibration` is `method: "isotonic"` with `[[Double]]` knots — exactly `AdModelCalibration`'s shape. Verified against the release file. So this is routing, not parsing. `AdModelV2Adapter` may well serve v3 as-is; keep the switch case explicit anyway, per the store's own doc comment.

**3. Provenance becomes a true claim.** `Pipeline.swift:621` will stamp `engine-v1+lexical-v3+model-v3`. Keep §3.5.2's rule and keep it strict: `model-none` whenever probabilities were not consumed (e.g. inference threw and was swallowed at `Pipeline.swift:585`). This stops being cosmetic here — with v3 live, `model-v3` asserts a real contribution, so rows produced without a model pass must not carry it.

**4. Slim the shipped config and strip developer paths.** Measured:

```
full v3 config.json .................... 668,242 bytes
runtime keys + calibration only ........ 219,455 bytes   (−67 %)
of which the calibration itself ........ 219,219 bytes
```

Dropping `metrics`, `coremlParity`, `finalEvaluation`, `coremlBenchmark`, `trainingMetadata`, `artifact`, `base`, `gitSha`, and `trainedOnManifestSha` removes two thirds of the file **and every absolute developer path in one move** — v3 leaks `…` through `artifact`, `coremlParity.artifact`/`.checkpoint`/`.frozenManifest`, `finalEvaluation.report.inputs.predictionArtifact`, `.protocol.testReceipt`, and `.b0.report`. That is §3.4, now six paths instead of one.

Keep the full config in the repo as the release record; ship the slim one. **Retain `gatePassed`, `experimental`, and `failedCriteria`** — `AdModelConfig` decodes all three as required keys, so removing them breaks the decoder.

**5. Performance is now a prerequisite, not advice.** Activation puts real work in the hot path:

```
Core ML pass ............. 0.862 s per 60 min audio   (release bench)
model load ............... 33.9 MB, first episode of each launch
calibration decode ....... 7,762 [Double] pairs / 219 KB, every cache miss
existing main-actor block ... 833 ms  (§4)
```

`detectAndPersist` is `@MainActor`. **§4.5.2 — move detection off the main actor — is a hard prerequisite for this migration.** Without it an 82-minute episode adds well over a second of Core ML to an existing 833 ms hang. Land §4.5.1 (compute `evidence` once, −368 ms) in the same pass, and cache the decoded calibration alongside the cached `MLModel` in `AdModelStore` so the 7,762-knot decode happens once per process rather than once per cache miss.

**6. Regenerate every fixture the swap invalidates.**

| Fixture                                             | Action                                                                                                                                                                                                                     |
| --------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `sample-episode.jsonl` + `sample-expected.json` | Regenerate from a v3 pass. Current fixture is`r001-the-daily-1200361736`, 282 lines, 4 blocks / 4 modelBlocks; `AdModelSampleTests` asserts exactly **3** model-category blocks — a v2 number that will change. |
| `vocab.txt`, `tokenizer-parity.json`            | Regenerate from`releases/adclassifier-v3/tokenizer/vocab.txt`. Do not assume byte-identity with v2.                                                                                                                      |
| `windowing-parity.json`                           | v3 keeps`windowTokens: 512` / `strideTokens: 256`, so it likely holds — **assert it, do not assume it**.                                                                                                        |
| Hard-coded`schemaVersion: 2`                      | `AdModelDecodeTests.swift:95`, `AdModelAdapterTests.swift:46,66,113`, `WindowingParityTests.swift:37`.                                                                                                               |

**7. Fix the UI copy that activation makes false.**

- `QueueSettings.swift:305` footer reads *"Uncalibrated model releases remain shadow-only."* — no longer describes anything the app does. Rewrite.
- `QueueSettings.swift:295–300` will render `v3 · calibrated · policy engine-v1 · experimental`. **Recommend keeping the `experimental` badge** — v3 genuinely did not pass its gate, and the badge is the one honest signal left once `gatePassed` is deliberately unread.
- The `Skip model-detected ads` toggle does something for the first time. With `policy.modelOnly.emit: true`, a calibrated model, and the setting defaulting to `true`, **model-only blocks are persisted and skipped by default.** This is the single largest user-visible change in the migration and should be called out in whatever release note accompanies it.

**8. Keep rollback cheap.** With no gate, reverting is a bundle swap, so protect that path: keep v2's `mlpackage` and config in the repo, and **fix §5.2 first** — `installBundle` is non-atomic and validates no schema, which is exactly how a rollback leaves a v3 package sitting beside a v2 config while `source` cheerfully reports `.installed`.

### 10.7 Tests that must exist

1. **Release parity — the most valuable new test.** The bundled runtime must reproduce `releases/adclassifier-v3/sample/expected.json` (slug `-lGj0zkLkz8`, 32 lines, `lineProbabilityStatus: "available"`) within tolerance. This validates WordPiece, windowing, and isotonic calibration end to end against numbers the release itself published.
2. **Schema and calibration.** The bundled config decodes, `schemaVersion` is in the supported set, and `calibration` is non-nil — so a future uncalibrated bundle cannot silently return the app to §3's inert state.
3. **Operating-point drift.** `config.threshold == policy.decode.enterThreshold`. Red build if they diverge (§10.3).
4. **Bundle hygiene.** No `/Users/` substring in any shipped resource.
5. **Provenance.** A pass that consumed no probabilities stamps `model-none`, never `model-v3`.
6. **Performance regression**, in the shape of `TranscriptPerformanceTests`, now covering the Core ML pass and asserting detection is not on the main actor.

### 10.8 Why v3 and not v4

`ad-detection-model/releases/adclassifier-v4/` exists in the working tree, untracked, and is **not** the target. Its own `evaluation.json` compares the three releases directly:

```
             adRecall   contentLoss   hardNegativeEpisodeFpr
v2 .......... 0.897       0.0191            0.750
v3 .......... 0.728       0.0074            0.167
v4 .......... 0.659       0.0148            0.417
```

v4 is worse than v3 on recall, content loss, *and* false-alarm rate. v3 is the correct target.

### 10.9 Acceptance

- v3 loads, runs, and contributes to persisted segments; `detectorVersion` reads `engine-v1+lexical-v3+model-v3`.
- The operating point is pinned in both places, with the drift test green.
- Detection runs off the main actor, and the end-to-end per-episode cost is re-measured and recorded (replacing §4.3's stale 31 ms comment).
- Release-parity test green against `sample/expected.json`.
- No developer paths in any shipped resource; bundled config ≤ 220 KB.
- Reverting to v2 is one bundle swap, on a fixed atomic `installBundle`.
- Post-launch, real-world false-alarm rate is compared against the 0.167 predicted by §10.4/§10.5. If it comes in materially worse, the lever is the operating point (§10.3), not a gate.

---

## 11. Pass-through engine — tag everything the detector and the model find

**Decision: the shipped policy no longer filters.** `engine-policy.json` is now `engine-v1-passthrough` with `passthrough: true`. Every block the lexical detector produces and every model interval at or above the operating point is tagged.

This is the same shape of trade as §10, one layer up: §10 turned the model on despite its gate, and this removes the engine's own gates on top of it. Recall goes up; the engine no longer withholds anything it thinks is wrong.

### 11.1 What stopped applying

Under `passthrough`, none of these can reject a candidate any more:

| Gate | Was |
|---|---|
| `rule:counterfactualVeto` | "that *would be* sponsored by…" suppressed |
| `rule:interrogativeVeto` | "is this sponsored by…?" suppressed |
| `gate:absoluteDuration` | blocks under `absoluteMinBlockSeconds` (4 s) dropped |
| `gate:singleLine` | a single line needed ≥ 12 s *and* both an opener and a CTA |
| `gate:score` | model-only candidates below `acceptLogOdds` (1.0) dropped |
| semi-Markov decoding | `decode.mode: semiCRF` re-shaped model runs with transition costs and a duration prior |

Model lines now become intervals by plain thresholding at `decode.enterThreshold` (0.88 — the operating point pinned in §10.3): a line at or above it is an ad line, and contiguous ad lines form one interval. No hysteresis, no line-gap merging, no duration floor. `AdEngine.thresholdedModelIntervals` replaces `decodeModelIntervals` on this path, so the decode mode stops mattering — `testPassthroughIgnoresTheDecodeMode` pins that.

### 11.2 What deliberately still applies

Two things survive, because neither is engine filtering:

1. **An uncalibrated release still cannot produce an active block.** That is the model release contract (§10.2), not a gate. In practice it is moot — `Pipeline` only computes probabilities for a calibrated adapter.
2. **The user's `Skip model-detected ads` setting still suppresses model-only blocks.** It is a preference the Settings UI promises to honour.

Lexical and model intervals are still unioned (`AdFusion.union`, `mergeGapSeconds: 1.0`). Merging never drops coverage — it stops one region being tagged twice with overlapping segments, which would make playback skip twice.

Scores, rules, priors, and traces are all still computed. They no longer decide anything, but they keep the audit trail explaining what a gated policy *would* have rejected — visible in each block's evidence and in `result.trace`.

### 11.3 Honesty of the audit trail

Block evidence used to record `decode:semiCRF` plus a `duration-bin:N` drawn from the semi-Markov duration histogram. Under pass-through neither decoder runs, so both were claims nothing produced. Evidence now records `decode:passthrough` and omits the duration bin, and every accepted block carries a `policy:passthrough` reason.

Provenance reads `engine-v1-passthrough+lexical-v3+model-v3`, so exported annotations say which engine policy produced them.

### 11.4 Reversibility

`passthrough` decodes as `false` when the key is absent, so no older or imported policy can acquire this behaviour by omission (`testPolicyWithoutThePassthroughKeyStaysGated`). Every gated value — `absoluteMinBlockSeconds`, `singleLine`, `acceptLogOdds`, `decode` — is still present and still validated in the shipped file, so turning filtering back on is one key, not a re-fit.

### 11.5 Measured effect

On the bundled 82-minute fixture (`SampleTranscriptLarge.json`, lexical-only, no model probabilities), gated and pass-through produce **identical output**: 4 blocks, 317.5 s, zero rejections. The gated engine was not filtering those blocks in the first place.

That is worth knowing precisely because it bounds where this change bites: not on clean lexical spots, but on **model-only candidates and marginal lexical ones** — short blocks, single lines, counterfactual and interrogative phrasing, and anything the semi-CRF used to smooth away. Those are exactly the cases §10.5 predicted would be noisy. Expect the false-alarm rate to land above the 0.167 measured for the gated engine; that number was produced with these gates on (§10.4), so it no longer predicts app behaviour.

### 11.6 Follow-up

- Re-measure real-world false alarms against §10.5's table. The `engine-v1` numbers no longer apply.
- If it comes in worse than intended, the levers in order are: the operating point (`decode.enterThreshold`), then `passthrough: false` to restore filtering wholesale. Both are one-line policy edits.
