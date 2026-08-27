# ListenArc — audit of `app/`, and the plan to fix it

**Status:** Audit complete; fixes not started · **Created:** 2026-08-26 · **Owner:** @mattcarrollcode

Baseline commit: `5b32064`. Scope: `app/` only. `ad-detection-model/` and `benchmarks/` are read-only here.

Everything below was **verified against a real build and a real run** on this machine — Xcode 26.6, iPhone 17 Pro simulator, iOS 26.5 SDK. Nothing here is inferred from reading alone. Where a number appears, the measurement that produced it is named.

**What is genuinely good, and must not regress:** the app compiles clean under Swift 6 strict concurrency with zero warnings. Concurrency annotations are careful and load-bearing (`ObserverBox`, the `nonisolated` artwork factory, the `CoreMLModelBox`), and the comments explaining them are accurate. `AdDetector` is a disciplined literal port. The transcript-rendering work in `PERFORMANCE-AND-FIXES.md` landed and its regression guard is real. This audit is about the layer above that.

---

## 0. Findings, ranked

| # | Finding | Severity | Evidence |
|---|---|---|---|
| **C** | The shipped 32 MB Core ML model is **loaded on every episode and never used for a single prediction**. Detection is 100 % lexical. | **Critical** | §3 |
| **B** | `main` ships a **failing test**. `** TEST EXECUTE FAILED **`, 46 tests / 1 failure. | **Critical** | §2 |
| **D** | **~833 ms of blocked main thread per episode**, of which ~368 ms is the identical regex pass run twice. | **High** | §4 |
| **A** | **2,671 build artifacts (130 MB) committed to git**; `.gitignore` missed one directory. `.git` is 148 MB. | **High** | §1 |
| **E1** | Download filenames can **collide across episodes**, silently binding the wrong audio to an episode. | **High** | §5.1 |
| **E2** | `installBundle` is **not atomic** and validates nothing before overwriting a working model release. | **Medium** | §5.2 |
| **F** | ATS fully disabled; four podcasts auto-subscribed on first launch; debug hooks ship in release. | **Medium** | §6 |
| **E3–E9** | Dead branches, an unsynchronized `var`, a leakable continuation, 25 silent `try? save()`. | **Low–Medium** | §5.3 |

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

The app bundles a 32 MB Core ML model, a 228 KB WordPiece vocabulary, a windowing implementation, a token-level decoder, a calibration layer, an adapter protocol, and a fusion engine. **In production, not one of them influences a single ad segment.** Detection is `lexical-v2` and nothing else.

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
- **Provenance that misrepresents what ran.** Every `AdSegment` is stamped `detectorVersion = "engine-v1+lexical-v2+model-v2"`. The `model-v2` component asserts a contribution that did not happen. Any future analysis of exported annotations will read this as model-influenced output.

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

**Option B — finish the calibration and turn the model on.** This is the `AD-DETECTION-MODEL-V3.md` track. Until a release ships with a valid `calibration` block *and* `gatePassed: true`, Option A is what should be in the binary.

Either way, do these three now, independent of the choice:
1. **Guard against silent inertness.** Add a test asserting that if a model is bundled, `AdModelStore.shared.makeAdapter().isCalibrated` is true — so "we shipped a model that cannot fire" is a red build, not a discovery six months later.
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

| Where | Defect |
|---|---|
| `Transcription.swift` `availability()` | `if installed.contains(…) { return .ready }` followed by `return .ready`. **Both arms are identical**, so the `await SpeechTranscriber.installedLocales` fetch is pure cost and the intended distinction between "installed" and "downloadable" was lost. Either use it or delete it. |
| `BackgroundWork.swift` | `systemCompletionHandler` is an unsynchronized `var` on an `@unchecked Sendable` class, **written from the main thread** (`AppDelegate`) and **read/cleared on the URLSession delegate queue**. Every other mutable field on this class is lock-guarded. Put it behind the same lock. |
| `BackgroundWork.swift` | A second `download(guid:)` for the same GUID **overwrites the first continuation**, which is then never resumed — that task hangs forever, holding a `Pipeline` admission slot. `Pipeline` prevents this today, but nothing at this layer enforces it. Resume the displaced continuation with an error. |
| `Services.swift` `FeedParser` | `if item != nil { } else if feed.artworkURL == nil { … }` — an **empty branch**; episode-level `<itunes:image>` is silently dropped. Separately, `private var path: [String]` is appended and popped but **never read** — dead state. |
| `AdEnginePolicy.swift` | `Decode.Mode.init(from:)` silently coerces an unknown mode to `.hysteresis`, **directly contradicting** `Decode.init(from:)`, which throws on an unknown mode. The `Mode` decoder is unreachable from the real path — dead code encoding the opposite policy. Delete it. |
| `AdEnginePolicy.swift` | `validate()` requires `!brandStopwords.isEmpty`, but both the memberwise init and the decoder **default it to `[]`** — a default that can never validate. Make the parameter required. |
| `AdFusion.swift` | `var hasLexical: Bool { includesLexical }` — a redundant alias with no callers. |
| App-wide | **25 `try? …save()` sites.** Every SwiftData write silently swallows failure; a full disk or a constraint violation produces no user signal and no log entry. At minimum route them through one helper that logs via `Logger` and sets `Pipeline.lastError`. |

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
9. §5.2 — atomic, validated `installBundle`.
10. §5.3 — the table, top to bottom.

**Before any release**
11. §6.1 — narrow ATS.
12. §6.3 — `#if DEBUG` the debug hooks.
13. §6.2 — replace first-run auto-subscribe with real onboarding, or gate it.

---

## 8. Non-goals

- **Do not touch `AdDetector`'s patterns, constants, or control flow.** `AD-DETECTION-ENGINE.md` is right about this: its precision depends on being a literal port of the Python reference. §4.5.1 changes only *how many times* `evidence` is called, never what it computes — hence the equality test.
- **Do not tune the engine policy.** Nothing in this audit is a detection-quality claim. Policy values belong to `AD-DETECTION-MODEL-V3.md` and its score harness.
- **Do not rewrite git history without deciding §1.4.3 first.** That is a call about who has already cloned this repo, not a code change.
