# ListenArc — full audit of `app/`

**Status:** Implemented · **Created:** 2026-09-01 · **Completed:** 2026-09-01 · **Original scope:** `app/Dop` (renamed to `app/ListenArc`), `app/Tests`, and `app/project.yml`.

Implementation verification: Debug and Release simulator builds succeed; the
full simulator test suite passes (92 tests, 1 skipped, 0 failures); and the
Release bundle contains none of the debug/sample or test fixtures identified
below — its only resources are the Core ML model, `admodel-config.json`,
`engine-policy.json`, `vocab.txt`, and the asset catalog. Findings that called
for a product choice were resolved in code and UI copy (temporary passthrough remains
documented, the failed model gate is surfaced, charging copy now matches its
background-only behavior, pause retains the audio session, and the unused URL
scheme and microphone usage declaration were removed).

Baseline commit: `9f3f157`. Everything below was read out of the tree today, and the claims about what compiles were checked against a real build: `xcodegen generate && xcodebuild -scheme ListenArc -destination 'generic/platform=iOS Simulator' build` succeeds with **zero warnings and zero errors**. Where I am inferring rather than confirming, I say so.

---

## 0. Verdict

This is a well-built codebase. The concurrency model is coherent (`@MainActor` app state, actors for Core ML and policy loading, `Task.detached` for the pure detection pass), the hard parts have been thought about carefully (background task lifecycles, `setTaskCompleted` exactly-once, `endBackgroundTask` exactly-once, AVPlayer observer teardown from `deinit`), and the comment density is unusually high in exactly the places where the reasoning is non-obvious. Most of the comments explain *why*, not *what*, which is the right instinct. The detection stack is genuinely well-tested.

The problems are not "bad code". They are the accumulated cost of an evolving product:

1. **A large, sophisticated engine now runs in a mode that bypasses most of it.** The shipped policy is `passthrough: true`. Roughly 600 lines of decoder, scoring, priors, and rules still execute on every episode and **cannot change a single persisted row**. See §2.1 — this is the single biggest finding.
2. **One real user-facing bug**: "Undo skip" is defeated about one second after it fires (§1.1).
3. **~900 lines of removable code**, including a whole SwiftData model, a whole observable error channel plumbed through ~20 call sites, and six unused config fields (§3).
4. **Per-row filesystem `stat()` calls and unbounded `@Query`s** in list views (§4).
5. **Real duplication**: two transcript screens share ~90 near-identical lines; four copies of the "Prepare now" block; three copies of the queue toggle (§5).
6. **Zero test coverage on `PlayerService`** — the single most user-visible correctness surface (§8).

Nothing here is an emergency except §1.1. The rest is a strong argument for one consolidation pass before the next feature.

---

## 1. Correctness bugs

### 1.1 "Undo skip" re-skips one second later — **High**

`Dop/Sources/Player.swift:400`

```swift
func undoLastSkip() {
    guard let event = lastSkip else { return }
    skipSuppressedUntil = event.to      // ← intent: suppress until the ad ends
    seek(to: event.from)                // ← seek() overwrites it
    lastSkip = nil
}
```

`seek(to:)` unconditionally sets `skipSuppressedUntil = clamped + 1` (`Player.swift:392`). So the carefully chosen `event.to` is discarded and replaced with `event.from + 1`.

`event.from` is the playhead position *inside* the ad at the moment the skip fired, so:

- The user taps **Undo**.
- Playback resumes at `event.from`, inside the ad.
- One second later `tick` sees `safeTime > skipSuppressedUntil`, the same segment still matches `safeTime >= segment.start && safeTime < segment.end - 0.3`, and the player skips to `segment.end` again.

The undo affordance therefore buys the listener ~1 second and then undoes itself. The 8-second toast usually disappears before they can react a second time.

**Fix:** have `seek(to:)` take the suppression boundary as a parameter, or set `skipSuppressedUntil` *after* the `seek` call in `undoLastSkip`. The former is better — it makes the invariant explicit rather than order-dependent.

### 1.2 `redetect` is unreachable to `cancel` — **Medium**

`Pipeline.redetect` (`Pipeline.swift:399`) spawns a bare `Task` and never records it in `jobs`. `Pipeline.cancel(_:)` only cancels `jobs[guid]`. So:

- `isRunning(guid)` returns `true` for a redetect (it checks `redetecting`), which correctly disables the Reprocess section in `EpisodeDetailView`.
- But nothing can actually stop a redetect once started — not `cancel`, not `processAndWait`'s cancellation handler, not app backgrounding.

For a passthrough policy this pass is short, so it is currently latent rather than harmful. It becomes real the moment the semi-CRF decoder is re-enabled (that decoder is O(N·L·S²) — see §4.6).

### 1.3 `processAndWait` returns immediately for a redetecting episode — **Low**

`Pipeline.swift:169`. `process(_:)` returns early when `redetecting.contains(guid)`; `processAndWait` then finds `admission.isPending(guid) == false` and resolves at once. A `BGContinuedProcessingTask` driving that episode will report success and call `setTaskCompleted(success:)` while detection is still running. Harmless today (the work still completes in-process) but it makes the "await the work" contract untrue.

### 1.4 OPML import creates subscriptions that `addPodcast` explicitly refuses to create — **Low**

`addPodcast` (`RootView.swift:225`) opens with:

```swift
// A feed with no playable items is almost always an error page that
// happened to parse as XML. Never let one become a subscription.
guard !parsed.items.isEmpty else { return nil }
```

`importOPML` (`QueueSettings.swift:412`) then does exactly what that guard forbids, by a different route:

```swift
if existing == nil {
    let title = subscription.title.isEmpty ? feedURL : subscription.title
    context.insert(Podcast(feedURL: feedURL, title: title))   // no items, no validation
    added += 1
}
```

The footer text ("keep subscriptions whose feeds are temporarily unavailable") shows this is deliberate, so the contradiction is between the *policy* and the *comment asserting the policy*, not necessarily a defect. But the two paths should agree explicitly, and today an OPML file full of dead URLs silently becomes a library full of empty shows that `refreshStaleFeedsIfNeeded` will retry forever.

### 1.5 `PipelineProgress.isWorking` is `true` for an idle forecast — **Low, latent**

`Progress.swift:65` includes `download.phase == .waiting` in `isWorking`. `Pipeline.forecast(for:)` leaves `download.phase == .waiting` for any episode that is not yet downloaded. So `Pipeline.forecast(for: idleEpisode).isWorking == true`.

The four call sites all read `live?.value.isWorking ?? false` and so happen to dodge it, but the property is a trap for the next caller who passes a forecast in. Either rename it (`isWorkingOrQueued`) or drop the `.waiting` clause and let callers check `queuePosition`.

---

## 2. The largest architectural finding

### 2.1 The shipped policy bypasses the engine it is a policy for — **High**

`Dop/Resources/AdModel/engine-policy.json` ships `"policyVersion": "engine-v1-passthrough"`, `"passthrough": true`, `"decode": { "mode": "semiCRF", ... }`.

Under `passthrough: true`, `AdEngine.detect` (`AdEngine.swift:99`):

- takes `thresholdedModelIntervals` instead of `decodeModelIntervals`, so **neither decoder runs**;
- short-circuits every gate: `rejectionReason = nil` before the counterfactual veto, interrogative veto, `absoluteMinBlockSeconds`, single-line sanity, and `acceptLogOdds` checks are consulted.

Only two policy values can change the output: `decode.enterThreshold` and `mergeGapSeconds`. Everything else is inert. Concretely, the following all still execute on every episode and cannot affect a single persisted `AdSegment` boundary:

| Code | Lines | Runs under passthrough? | Can change output? |
|---|---:|---|---|
| `semiMarkovADIntervals` + `durationLogMass` + `durationBinIndex` | ~165 | **No** | No |
| `decodeModelIntervals` hysteresis branch | ~35 | **No** | No |
| `buildLineFeatures` (long-range: opener recency, entity persistence, CTA proximity) | ~100 | **Yes** | No |
| `AdRules.evaluate` (4 rules) + `contextualCounterfactual` | ~120 | **Yes** | No |
| `positionPrior`, `metadataLogOdds`, `score` accumulation | ~40 | **Yes** | No |
| `AdEngineResult.Trace` / `LineEvidence` construction | ~60 | **Yes** | No (nothing reads it — §3.2) |

That is ~520 lines of live, correct, carefully tested code whose only production effect is a handful of decorative strings appended to `AdSegment.evidence` (`"prior:pre-roll"`, `"score:1.234"`, `"decode:passthrough"`, `"rule:selfPromoDemote"`) — strings the UI never shows, because `DetectedRow` renders only `segment.evidence.first`.

This is not an argument to delete the engine. `docs/plans/AD-ENGINE-MATRIX-BENCHMARK.md` makes clear passthrough is a deliberate, temporary coverage-first stance while the matrix benchmark runs, and the gated path is the intended destination. It *is* an argument to:

1. **Make the cost conditional.** `buildLineFeatures`' long-range block, `AdRules.evaluate`, and the whole `Trace` array should be skipped when `policy.passthrough` is true and nothing is consuming traces. This is a pure win: same output, less work per episode.
2. **Write down that this is temporary**, in `AdEnginePolicy`'s doc comment, with the condition for flipping it back. Right now a reader has to cross-reference a benchmark plan to learn that most of the file is dormant.
3. **Decide about `acceptLogOdds`.** `docs/plans/AD-ENGINE-MATRIX-BENCHMARK.md` §1.5 already records that sweeping it is a no-op under the shipped policy (finding M5). That is a live footgun for anyone tuning the engine.

### 2.2 The shipped model reports its own release gate as failed, and nothing reads it — **Medium**

`Dop/Resources/AdModel/admodel-config.json`:

```json
{"schemaVersion":3, "modelVersion":"v3", "experimental":true,
 "gatePassed":false, "failedCriteria":["coremlParity","finalEvaluation"], ...}
```

`AdModelConfig` decodes `gatePassed` and `failedCriteria` as **required** fields (`AdModelStore.swift:35-36`) and then **never reads either one**. Meanwhile:

- the release *is* calibrated (it carries isotonic knots), so `AdModelV2Adapter.isCalibrated == true`;
- `AdModelSettings.skipModelBlocks` defaults to `true` (`Models.swift:37`);
- therefore `emitModelOnly == true` in `Pipeline.detectAndPersist` (`Pipeline.swift:706`);
- therefore this model, which declares it failed `coremlParity` and `finalEvaluation`, produces **active, user-facing ad skips by default on a fresh install**.

Settings surfaces `experimental` in a status string, but nothing surfaces or acts on `gatePassed: false`.

This may well be the intended product decision — the whole point of `passthrough` is coverage-first — but it should be a decision the code states rather than one that falls out of an unread field. Minimum: consult `gatePassed` somewhere, or delete the two fields and record the decision in the policy doc comment. Leaving a required-to-decode release gate unread is the worst of both worlds.

### 2.3 File organisation does not match the module boundaries — **Medium**

The types are well-designed; the files they live in are not.

| File | Lines | What is actually in it |
|---|---:|---|
| `BackgroundWork.swift` | 1,055 | `BackgroundIdentifiers`, `BackgroundDownloader`, `BackgroundStageAssertion`, `withBackgroundStage`, `BackgroundRunHistory`, `BackgroundRefreshPass`, `FeedRefresh`, `ContinuedTaskSession`, `BackgroundWork`, `AppDelegate` — **10 top-level types, 4 distinct subsystems** |
| `Player.swift` | 785 | `PlayerService` + **`AnnotationExport`**, which is a data-export concern with no relationship to playback |
| `QueueSettings.swift` | 580 | `QueueView`, `QueueRow`, `SettingsView`, `BackgroundStatusSnapshot`, `PodcastSettingsListView`, `PodcastSettingsView`, `OPMLImportError` — two unrelated screens in one file, named for both |
| `AnnotationView.swift` | 542 | `AnnotationView` + **`EpisodeDetailView`**, a separate screen reachable from four places |
| `RootView.swift` | 270 | `AppModel`, `RootView`, DEBUG hooks, and the free function **`addPodcast`** — the app's central subscription-mutation entry point, in a view file |

Suggested split (mechanical, no behaviour change):

```
Sources/Background/{Downloader,Assertions,TaskScheduling,RunHistory}.swift
Sources/Feeds/{FeedRefresh,AddPodcast}.swift
Sources/Export/AnnotationExport.swift
Views/{QueueView,SettingsView,PodcastSettingsView,EpisodeDetailView}.swift
```

### 2.4 The `Dop` name is still load-bearing — **Low**

The product is ListenArc. The source directory is `Dop/`, the entry point is `Dop/Sources/DopApp.swift`, and the type inside it is `ListenArcApp`. `project.yml` maps `sources: - path: Dop`. Everything else (bundle ID, target, scheme, tests) has been renamed. This is a one-line `project.yml` change plus a `git mv` and it removes a permanent "which is it?" for every new reader.

### 2.5 Three near-identical hand-rolled settings caches — **Medium**

`CachedUserDefaultBool` (`Models.swift:63`) and `CachedPlayedRetention` (`Automation.swift:44`) are the same class with a different payload type: `NSLock` + a snapshot + a write-through to `UserDefaults`. `AppModel.autoPrepareQueuedEpisodes` (`RootView.swift:9`) is a third variant of the same idea without the lock.

Each one then needs a **manual mirror** in `SettingsView`, because SwiftUI cannot observe them:

```swift
// QueueSettings.swift:160 — write twice, by hand, or the picker goes stale
Toggle("Skip model-detected ads", isOn: Binding(
    get: { AdModelSettings.skipModelBlocks },
    set: { value in
        AdModelSettings.skipModelBlocks = value
        skipModelBlocks = value              // the @AppStorage mirror
    }))
```

Same pattern for `playedRetention` (`QueueSettings.swift:243`) and for `autoPrepareQueuedEpisodes`. The comment at `QueueSettings.swift:148` documents the workaround honestly, which is good, but it is a workaround being repeated three times.

**One generic `@propertyWrapper` or a single `Preferences` observable** would collapse all three and delete the double-write hazard. As it stands, adding a fourth cached preference means remembering the mirror or shipping a stale control.

There is also a **key-string duplication** hazard: `@AppStorage("skipModelBlocks")` (`QueueSettings.swift:151`) hard-codes a literal that `AdModelSettings.skipModelBlocksKey` already defines; `@AppStorage("playedRetention")` (`QueueSettings.swift:157`) and `"transcriptChapterIndexExpanded"` (`TranscriptView.swift:19` and again as a literal at `TranscriptView.swift:246`) do the same.

---

## 3. Code that can be removed

Roughly **900 lines** of live-but-unreachable code. Every item below was confirmed by grepping the whole of `Dop/` and `Tests/`.

### 3.1 Dead types and stored properties

| Symbol | Location | Evidence |
|---|---|---|
| `@Model final class Playlist` | `Models.swift:270` | Never instantiated, never fetched, never referenced except in the five `Schema([...])` literals. A whole persisted entity for a feature that does not exist. |
| `AdSegment.confidence` | `Models.swift:207` | Written in `Pipeline.swift:786`; **read nowhere** in `Dop/`. |
| `AdSegment.detectorVersion` | `Models.swift:208` | Written with the full provenance triple at `Pipeline.swift:792`; **read nowhere**. `AnnotationExport` emits `AdDetector.version` instead. |
| `Annotation.detectorVersion` | `Models.swift:254` | Set in `init`; **read nowhere**. |
| `ProcessingState.label` | `Models.swift:8` | Zero call sites. (The `.label` grep hits are `PlayedRetention.label` and `labelStyle`.) |
| `ProcessingState.isWorking` | `Models.swift:18` | Zero call sites. (All `isWorking` hits are `PipelineProgress.isWorking`.) |
| `typealias EnginePolicy` | `AdEnginePolicy.swift:582` | Zero uses. |
| `typealias AdInterval` | `AdFusion.swift:73` | Used only by `Tests/AdFusionTests.swift`. |
| `AdRuleEvaluation.vetoReason` | `AdRules.swift:11` | Zero uses. |
| `AdRuleEvaluation.reasons` | `AdRules.swift:19` | Zero uses in `Dop/`; `AdEngine` builds its reason strings inline instead. |

Removing `confidence` and the two `detectorVersion` fields is a SwiftData schema change and should be weighed against migration cost — but note that all three are *lightweight* removals (no relationships, no uniqueness) and none of them is recoverable information: they are derived from data already stored. `Playlist` is the cheapest to remove because nothing has ever written a row.

### 3.2 `AdEngineResult.rejected` and `.trace` are built for nobody

`AdEngine.swift:86-95`. Both are computed on every detection pass in production. Grepping `Dop/` for `.rejected` and `.trace` finds **only the two assignments in the initializer**. Every consumer is a test.

The doc comment says "the audit UI and the benchmark census can attribute every decision" — but there is no audit UI in this app, and the benchmark census lives in `benchmarks/`, not here. Per candidate this constructs a `Trace`, maps every overlapping line through `LineFeature.publicValue` into a fresh `LineEvidence`, and deduplicates a reason array.

**Recommendation:** gate trace construction behind a parameter (`collectTrace: Bool = false`) that the tests pass and production does not. Keeps every test green, deletes the work from the shipping path.

### 3.3 Unreferenced ad-model surface

| Symbol | Location | Status |
|---|---|---|
| `AdModelStore.installBundle(from:)` | `AdModelStore.swift:200` | 60 lines with staging, atomic replace, and rollback. **Zero callers, including tests** — despite a comment claiming "tests and the documented bad-release recovery path install replacement bundles here". The comment is stale. |
| `AdModelConfig.gatePassed`, `.failedCriteria` | `AdModelStore.swift:9-10` | Decoded as required; never read (§2.2). |
| `AdModelConfig.threshold`, `.mergeGapLines`, `.minBlockSec` | `AdModelStore.swift:14-16` | Read only by `AdModelDetector.decode`, which is reachable only from `AdModelDetector.detect`, which only `Tests/AdModelAdapterTests.swift` calls. |
| `AdModelCalibration.a`, `.b`, `.parameters`, `apply(to:)` | `AdModelAdapter.swift:65-70`, `:296` | Four aliases, zero uses anywhere. |
| `AdModelCalibration.init(method:parameters:)`, `init(method:a:b:)` | `AdModelAdapter.swift:180`, `:189` | Zero uses. |
| `AdModelWindow.startTokenIndex`, `.truncatedLineIndices` | `AdModelDetector.swift:44`, `:49` | Populated per window; never read. |
| `AdModelDetector.decode(lines:probabilities:[Int:Double])` | `AdModelDetector.swift:358` | The dictionary overload; only tests call it. |

### 3.4 Unused policy fields

`minBlockSeconds`, `minBlockSecondsAtEdge`, `evidence.minPhrasesPerMinute`, and `modelOnly.emitWhenUncalibrated` are decoded, cross-validated in `validate()`, shipped in the JSON — and **never read by `AdEngine`**. `absoluteMinBlockSeconds` *is* read, but only on the gated path that passthrough skips.

`emitWhenUncalibrated` is the most misleading: it looks like a switch, but `AdEngine.detect` hard-codes the behaviour (`AdEngine.swift:190`: `let shouldEmitModelOnly = modelIsCalibrated ? ... : false`). Setting it to `true` in a policy file would do nothing. Either wire it up or delete it.

### 3.5 `Pipeline.lastError` — a dead error channel plumbed through ~20 call sites

`Pipeline.swift:86`. Written in exactly two places (`reportPersistenceFailure`, and the pipeline `catch`). **Read by no view.**

The cost of keeping it:

- `Persistence.save(_:operation:pipeline:)` carries a `pipeline:` parameter through ~20 call sites purely to feed it.
- It is an `@Observable` stored property, so every write invalidates every view observing `Pipeline` — for a value nothing displays.

Two honest options: **surface it** (a banner in `RootView`, or a row in Settings' About section — persistence failures are exactly the thing a user should be told about), or **delete it** and let `Persistence` log. Surfacing is the better product answer; either is better than the current state, where the machinery exists and the user learns nothing.

### 3.6 `startTab` is read but never written

`RootView.swift:26`: `@State private var tab = UserDefaults.standard.integer(forKey: "startTab")`. Nothing anywhere writes `"startTab"`. The tab always starts at 0. Half of a "remember my tab" feature.

### 3.7 Test fixtures ship inside the release app bundle

`Dop/Resources/` contains four files used **only** by the test target:

| File | Size | Only consumer |
|---|---:|---|
| `tokenizer-parity.json` | 500 KB | `Tests/WordPieceParityTests.swift` |
| `sample-episode.jsonl` | 68 KB | `Tests/AdModelDecodeTests.swift`, `AdModelSampleTests.swift`, `WindowingParityTests.swift` |
| `windowing-parity.json` | 24 KB | `Tests/WindowingParityTests.swift` |
| `sample-expected.json` | 4 KB | `Tests/AdModelSampleTests.swift` |

`project.yml` gives the app target `sources: - path: Dop`, so all four are copied into the shipping `.app`. That is **~596 KB of test data downloaded by every user**. They belong in `Tests/Resources/` attached to `ListenArcTests`.

`SampleTranscript.json` (16 KB) and `SampleTranscriptLarge.json` (132 KB) are a separate case: `SampleData` reads them, and `SampleData` is called only from `RootView.autoProcessIfRequested()`, which is inside `#if DEBUG`. But `SampleData.swift` itself is **not** `#if DEBUG`, so the code and both fixtures ship in release. Wrapping `SampleData` in `#if DEBUG` and moving the two JSON files behind a debug-only resource rule reclaims another 148 KB and removes a code path users cannot reach.

---

## 4. Performance

### 4.1 Filesystem `stat()` per episode row per body pass — **High**

`Models.swift:161`:

```swift
var localURL: URL? {
    guard let localFileName else { return nil }
    let url = URL.documentsDirectory.appending(path: "audio/\(localFileName)")
    return FileManager.default.fileExists(atPath: url.path) ? url : nil   // syscall
}
var isDownloaded: Bool { localURL != nil }
```

`Pipeline.forecast(for:)` calls `episode.isDownloaded` (`Pipeline.swift:124`). `forecast` is called from list-row bodies:

- `ShowDetailView.EpisodeRow.statusArea` — every unprepared episode in a show
- `QueueRow` — every queued episode
- `EpisodeDetailView`, `PlayerView.statusBlock`

So scrolling a show with 300 unprepared episodes issues one `fileExists` **per visible row per SwiftUI body pass**, plus a `URL.documentsDirectory` construction each time. `SettingsView` is worse: `episodes.filter(\.isDownloaded).count` (`QueueSettings.swift:252`) runs `stat()` across the **entire library** on every render of that screen.

**Fix:** stop probing the filesystem from a model accessor. `localFileName` is the durable record; `BackgroundWork.reconcileDownloads` already exists to keep it honest against reality. Either trust `localFileName != nil` for display and keep the `fileExists` check only where a URL is about to be opened (`PlayerService.load`, `Pipeline.start`), or cache the directory listing the way `reconcileDownloads` already does.

### 4.2 Unbounded `@Query` over the whole episode table — **High**

- `FeedView.swift:8` — `@Query(sort: \Episode.pubDate, order: .reverse) private var episodes: [Episode]`, no predicate, no `fetchLimit`. Every episode ever seen, for a view that shows a 30-day window.
- `QueueSettings.swift:122` — `SettingsView`'s `@Query private var episodes: [Episode]`, no predicate, used for three counters and `prepareExport`.

`BackgroundWork.pendingEpisodes` (`BackgroundWork.swift:920`) already demonstrates the right pattern in this codebase — predicate + `fetchLimit` + a comment explaining why (*"`podcast.episodes` faults the show's entire back catalogue in order to keep two rows"*). The views never got the same treatment.

`FeedView` compounds it:

```swift
// Two Ints, not a string per episode: this is read on every body pass,
// so the change key has to be cheaper than the work it guards.
private var feedRevision: [Int] {
    [episodes.count, episodes.reduce(into: 0) { if $1.isCompleted { $0 += 1 } }]
}
```

The comment is right about the goal and the implementation still walks every episode in the library on every body pass — and `isCompleted` touches `playPosition` and `duration` on each, faulting rows. On a 6,000-episode library this is the most expensive thing in the app's steady state.

### 4.3 `applyPodcastRules` and `addPodcast` fault the entire back catalogue — **Medium**

`BackgroundWork.pendingEpisodes` was explicitly optimised away from `podcast.episodes`. Its siblings were not:

- `addPodcast` — `let known = Set(podcast.episodes.map(\.guid))` (`RootView.swift:245`)
- `EpisodeAutomation.applyPodcastRules` — `podcast.episodes.sorted { $0.pubDate > $1.pubDate }.prefix(n)` (`Automation.swift:150`)
- `EpisodeAutomation.applyPodcastRules` — `prepareQueuedEpisodes(podcast.episodes, ...)` (`Automation.swift:169`)
- `PodcastSettingsView` — `LabeledContent("Episodes", value: "\(podcast.episodes.count)")` (`QueueSettings.swift:521`)

These run on **every feed refresh of every podcast**, including the background refresh pass and the pull-to-refresh loops. For a long-running show that is thousands of rows faulted to decide two things.

### 4.4 Core ML inference uses the boxed `MLMultiArray` path — **Medium, measurable**

`AdModelDetector.swift:382` and `:399`:

```swift
let first  = logits[[NSNumber(value: 0), NSNumber(value: tokenIndex), NSNumber(value: 0)]].doubleValue
let second = logits[[NSNumber(value: 0), NSNumber(value: tokenIndex), NSNumber(value: 1)]].doubleValue
...
array[index] = NSNumber(value: value)
```

With `windowTokens: 512`, per window this allocates:

- **3,072 `NSNumber`s** for the output reads (2 subscripts × 3 indices × 512 tokens), plus 1,024 `NSNumber` unboxes;
- **1,024 `NSNumber`s** for the two input arrays.

That is ~5,000 heap allocations per window, and the code comments identify inference as "the long pole of the ad stage". `MLMultiArray.withUnsafeMutableBufferPointer(ofType:)` / `.dataPointer` removes essentially all of it. This is the single highest-leverage micro-optimisation in the codebase and it is contained to two functions.

### 4.5 `nearestCTADistance` is O(N × C) — **Low/Medium**

`AdEngine.swift:889` is called once per line from `buildLineFeatures`, and scans **all** `ctaIndices` each time. On an ad-dense episode where a large fraction of lines carry a CTA, this approaches O(N²). Since `ctaIndices` is sorted, a two-pointer sweep or a binary search makes it O(N log C).

This only matters if §2.1 is *not* addressed — under passthrough the whole result is discarded anyway.

### 4.6 The semi-CRF decoder is O(N · L · S²) with L = 250 — **Low today, high if re-enabled**

`semiMarkovADIntervals` (`AdEngine.swift:632`): for each of `N` end positions, up to `maxSegmentLines` (250) starts × 4 states × 4 previous states ≈ **4,000 iterations per line**. A 2,000-line transcript is ~8M inner iterations, each doing a handful of floating-point ops and array indexing, on `Task.detached(priority: .userInitiated)`.

It also allocates `dp` and `back` as `[[Double]]` and `[[BackPointer?]]` — nested arrays with per-row heap allocation and no contiguity. Flat arrays with manual striding would be materially faster.

Dormant under passthrough. Worth knowing before flipping the flag back.

### 4.7 Recomputed-per-body-pass view state — **Medium**

- `AnnotationView.transcriptRows` (`AnnotationView.swift:154`) is a computed property that walks all lines and, for each, calls `isVisible` against `visibilityWindows` — which itself rebuilds an array from `episode.adSegments` (a SwiftData relationship) every access. This runs on **every body pass**, and `jumpToNow` calls it a second time.
- `AnnotationView.sortedSegments` (`AnnotationView.swift:150`) sorts `episode.adSegments` on every body pass.
- `TranscriptView.chapterSections` (`TranscriptView.swift:190`) buckets every line into chapters on every body pass.
- `TranscriptView.currentChapterIndex` (`TranscriptView.swift:216`) does `document.lines.first(where:)` — a linear scan — even though `TranscriptDocument` already has a binary search (`searchIndex(at:)`) and `sortedChapters` is sorted.
- `PipelineProgress.stages` (`Progress.swift:60`) allocates a new array of tuples per read; `PipelineStepsView` reads it every body pass.

The codebase clearly knows this pattern is a problem — `TranscriptDocument` exists precisely to precompute this off the main actor, and `TranscriptPerformanceTests.testBodyPassCostAgainstTheLargeFixture` guards it. The remaining computed properties above are the parts that did not get moved.

### 4.8 Artwork has no disk cache — **Low**

`ArtworkCache` is an `NSCache<NSString, UIImage>` (`DopApp.swift:110`) — memory only, no cost limit set, purged on memory pressure and gone on every launch. Every cold start re-downloads every visible artwork over the network. `URLSession.shared`'s default disk cache will absorb some of it, but the downsampled result (the expensive part) is recomputed each time. A `URL.cachesDirectory` write of the downsampled JPEG would make cold launch visibly better.

### 4.9 `ShowDetailView.refreshAdSummary` scans twice

`ShowDetailView.swift:78`:

```swift
guard sortedEpisodes.contains(where: { $0.guid == guid }),
      let episode = sortedEpisodes.first(where: { $0.guid == guid }) else { return }
```

`first(where:)` alone is sufficient; the `contains` is a redundant full scan.

### 4.10 `WordPiece.init()` searches every loaded bundle

`WordPiece.swift:12`: `let bundles = [Bundle.main] + Bundle.allBundles + Bundle.allFrameworks`. `Bundle.allFrameworks` enumerates every loaded framework — dozens on iOS — and asks each for a `vocab.txt`. `Bundle.main` plus an explicit test-bundle fallback would do. Runs once per detector construction, i.e. once per episode.

---

## 5. Duplication

### 5.1 `TranscriptView` and `AnnotationView` share ~90 near-identical lines — **High**

Both screens independently implement the same ten pieces of state and behaviour:

| Concern | `TranscriptView` | `AnnotationView` |
|---|---|---|
| `documentKey` (guid : json length : revision) | ✓ | ✓ |
| `@State document` + `.task(id:)` rebuild | ✓ | ✓ |
| `capturedPlayhead` + `didRestoreScroll` | ✓ | ✓ |
| `updateCurrentLine(at:)` | ✓ | ✓ |
| `restoreScrollIfNeeded(using:)` | ✓ | ✓ |
| `shouldShowJumpToNow` + `jumpToNow` + `scrollToLine` | ✓ | ✓ |
| `visibleRowIDs` + `onScrollTargetVisibilityChange` | ✓ | ✓ |
| `adSegmentRevision` + segment-change notification | ✓ | ✓ |
| Row view (timestamp, waveform, ad tint, `listRowBackground`) | `TranscriptLineRow` | `TranscriptRow` |

The two row views are visually identical and structurally the same; they differ only in that one is a `Button` and one uses `onTapGesture`, and one adds a selection tint.

This is a `TranscriptReadingScreen` view modifier or a small `TranscriptScrollCoordinator` observable waiting to be extracted. It is also a live divergence risk: `AnnotationView` has no chapter support and `TranscriptView` has no selection, so a fix to scroll restoration has to be made twice.

### 5.2 Four copies of the "Prepare now" block

`QueueSettings.swift:88`, `PlayerView.swift:153`, `ShowDetailView.swift:169`, `AnnotationView.swift:347`. Each is the same shape:

```swift
if episode.processing != .queued && !(live?.value.isWorking ?? false) {
    Button("Prepare…") { BackgroundWork.prepareNow(episode, pipeline: pipeline) }
}
```

with four different labels, three different button styles, and — in `ShowDetailView` — a subtly different guard (it checks `episode.processing != .queued` only, having already branched on `live`). One `PrepareButton(episode:)` view removes the drift.

### 5.3 Three copies of the queue toggle

`ShowDetailView.swift:198`, `FeedView.swift:130`, `AnnotationView.swift:370`. Identical `if isQueued { removeFromQueue } else { queue }` bodies with different icons. One `QueueToggleButton(episode:)`.

### 5.4 Three copies of "refresh every feed"

`LibraryView.refreshAll` (`:53`), `FeedView.refresh` (`:67`), and `RootView.refreshStaleFeedsIfNeeded` (`:155`) all loop `FeedRefresh.refresh` over podcasts. The first two are byte-identical:

```swift
for podcast in podcasts {
    _ = await FeedRefresh.refresh(podcast, context: context, app: app, pipeline: pipeline)
}
```

Neither has a cancellation check (`RootView`'s version does), so a pull-to-refresh on a 200-show library runs 200 sequential 10-second-timeout fetches with no way to stop it. That is a genuine UX bug hiding inside the duplication: **up to ~33 minutes of un-cancellable refresh**. It should be one `FeedRefresh.refreshAll(_:)` with `Task.isCancelled` checks and a concurrency limit.

### 5.5 `RootView.catchUpForegroundWork` does the same work twice

`RootView.swift:136`:

```swift
let pending = BackgroundWork.pendingEpisodes(in: context)
EpisodeAutomation.prepareQueuedEpisodes(pending, app: app, pipeline: pipeline)
for episode in pending {
    pipeline.process(episode)          // prepareQueuedEpisodes already did this
}
```

`prepareQueuedEpisodes` → `prepareIfNeeded` → `pipeline.process` for every queued episode in `pending`. The second loop then calls `process` on all of them again (idempotent — returns `.duplicate`) plus the non-queued ones. It works, but the two lines express contradictory intents: one respects `app.autoPrepareQueuedEpisodes`, the other bypasses it.

### 5.6 `AdModelStore.makeAdapter` has two identical cases

`AdModelStore.swift:152`:

```swift
case 2:
    let detector = try makeDetector(model: loaded.model, config: loaded.config)
    return AdModelV2Adapter(detector: detector, config: loaded.config)
case 3:
    let detector = try makeDetector(model: loaded.model, config: loaded.config)
    return AdModelV2Adapter(detector: detector, config: loaded.config)
```

`case 2, 3:`. (The comment above it explains the switch exists so "adding a future release only adds an adapter and a switch case" — fair, but the duplication should still collapse until that release exists.)

### 5.7 `AdModelStore.loadBundled` checks its cache twice

`AdModelStore.swift:305` and `:315` — the same three-condition cache check, once inside the `else if let bundledPackageURL` branch and once after the `if/else`. The first is unreachable on the normal path and redundant on the fallback path.

### 5.8 Three magic completion thresholds

`0.9` in `Models.swift:197` (`isCompleted`), `0.9` in `Automation.swift:99` (backfill), `0.9` in `Player.swift:532` (`persistPosition`), and `0.95` in `Player.swift:237` (resume-from-start). Four sites, two constants, no shared definition. A single `Episode.completionFraction` would make the `0.95` deliberate rather than accidental.

---

## 6. Consistency and API design

### 6.1 `AdEnginePolicy.Decode` has three initialisers with different error behaviour

`AdEnginePolicy.swift:107` (memberwise), `:126` (`Decodable`), `:164` (`init(mode: String, ...)`).

The `Decodable` one **throws** on an unknown mode:

```swift
guard let decodedMode = Mode(rawValue: modeValue) else {
    throw DecodingError.dataCorruptedError(... "Unknown ad-engine decode mode: \(modeValue)")
}
```

The String convenience **silently falls back**:

```swift
self.init(mode: Mode(rawValue: mode) ?? .hysteresis, ...)
```

Same input, opposite policy, in the same type. The silent one should be removed (it exists only for tests, which can use the `Mode` enum directly) or made throwing.

### 6.2 `AdEngine.detect` has two overloads whose defaults disagree

`AdEngine.swift:99` and `:126`. The 6-parameter overload forwards `modelIsCalibrated: true` and `showTitle: nil` unconditionally. The 9-parameter one takes them. Production uses the long one; every test uses the short one. So the tests exercise a path production never takes (always-calibrated, never a show title) — meaning `showTitle`-driven self-promotion demotion is untested end-to-end. Collapsing to one function with defaults would remove the divergence.

### 6.3 `AdDetector.detect` has two overloads with a silent recursion fallback

`AdDetector.swift:471`:

```swift
guard signals.count == segments.count else {
    return detect(segments, lookahead: lookahead, mergeGap: mergeGap, minSec: minSec)
}
```

A caller who passes mismatched signals silently gets a full recomputation instead of an error. That is a reasonable safety net, but it should log — a mismatch means a caller bug, and today it is invisible.

### 6.4 `ImportKind` is a one-case enum with full dispatch machinery

`QueueSettings.swift:104-136`. An `Identifiable, Hashable` enum with one case, a `contentTypes` switch, two pieces of `@State` (`importing` + `showingImporter`), and a `switch kind { case .opml: ...; case nil: break }`. The comment explaining *why* two state variables are needed is excellent and should be kept — but for a single importer, `@State private var showingOPMLImporter = false` plus a direct call is the whole feature. Reintroduce the enum when the second importer arrives.

### 6.5 Per-line regex compilation in `AdDetector.evidence`

`AdDetector.swift:293`:

```swift
for term in metadataTerms {
    ...
    let termRegex = try! NSRegularExpression(pattern: "\\b\(escaped)\\b", options: [.caseInsensitive])
```

`metadataTerms` is `[]` at every production call site, so this is currently free. But the shape is wrong — a regex compiled inside a per-line loop, behind a `try!` — and it is the one `try!` in the file that is not a compile-time-constant pattern. If metadata terms are ever wired up, this becomes O(lines × terms) compilations. Precompile once per `signals(for:)` call.

### 6.6 One force-unwrapped URL

`Services.swift:27`: `URL(string: "https://itunes.apple.com/us/rss/toppodcasts/limit=\(limit)/json")!` — the only `!` of its kind in the codebase, and the only one where `limit` is interpolated. Safe for `Int`, but inconsistent with the `guard var comps = URLComponents(...)` style used by the two neighbouring functions.

Related: that endpoint hard-codes the `us` storefront, and it is Apple's legacy RSS charts API rather than the Marketing Tools / current API. Worth a note in the code if it is a deliberate choice.

### 6.7 `Persistence.save` results are discarded everywhere

`@discardableResult` and ~30 call sites, none of which check. Combined with §3.5 (nothing displays `lastError`), a save failure is a log line and nothing more — including in `markSelection`, where the user has just created an annotation that silently did not persist.

---

## 7. Product / UX mismatches

### 7.1 "Prepare episodes only while charging" does not do what it says — **Medium**

`prepareOnlyWhileCharging` is read in exactly one place: `BackgroundWork.submitProcessing` sets `request.requiresExternalPower` (`BackgroundWork.swift:648`).

It is **not** consulted by:

- `RootView.catchUpForegroundWork` — which starts the full pipeline for every pending episode on every foreground;
- `BackgroundWork.prepareNow` — the "Prepare now" button;
- `EpisodeAutomation.applyPodcastRules` / `prepareQueuedEpisodes` — which start downloads and transcription on feed refresh.

So with the toggle ON and the device on battery, opening the app still transcribes and runs Core ML over every queued episode. The setting's footer promises battery conservation; the implementation constrains only the discretionary background task, which iOS may never run anyway. Either rename the setting to match (*"Only run background processing while charging"*) or honour it in the foreground catch-up path.

### 7.2 Search and subscribe failures are silent

`SearchView.loadTop`, `.perform`, `.subscribe` (`SearchView.swift:78-119`) all use `(try? await ...) ?? []` or a bare `guard ... else { return }`. A network failure, a rate limit, and "genuinely no results" are indistinguishable to the user. `subscribe` is the worst case: tapping **Add** on a show whose feed 404s does nothing at all — no spinner change, no message, the button just returns to its idle state.

### 7.3 Accessibility is essentially absent

One `accessibilityLabel` in the entire view layer (`TranscriptView.swift:383`). There are **29** `Image(systemName:)` uses, many of them the sole content of a `Button`:

- `MiniPlayer`'s play/pause (`PlayerView.swift:23`)
- `PlayerView`'s dismiss chevron, scissors, and quote toolbar items (`PlayerView.swift:110-121`)
- `PlayerView`'s transport controls (`PlayerView.swift:196-206`)
- `FeedView`'s play and queue buttons (`FeedView.swift:110-140`)
- `ShowDetailView`'s ellipsis menu (`ShowDetailView.swift:63`)

VoiceOver announces these as "play circle fill, button" or worse. The scrubber (`PlaybackScrubber`) is a raw `DragGesture` on a `ZStack` with no `accessibilityValue` or `accessibilityAdjustableAction`, so the playhead is unreachable without sight. For a **podcast app** — a category with a disproportionately large blind and low-vision audience, and one where the app is used eyes-free by everyone while driving or walking — this is the most significant product gap in the audit.

Related: `UISupportedInterfaceOrientations` is portrait-only, and no view declares Dynamic Type limits or `@ScaledMetric`. Several fixed frames (`frame(width: 74)` for stage names, `frame(width: 60)` for ETAs, `frame(width: 44)` for timestamps) will clip at larger accessibility text sizes.

### 7.4 No localisation

No `.xcstrings` catalog, no `.lproj` directories; every user-facing string is a literal in a `Text(...)`. `project.yml` sets `STRING_CATALOG_GENERATE_SYMBOLS: YES`, which suggests the intent existed. Given the memory that the detection stack is English-only *by decision*, the UI being English-only may also be deliberate — but the two are separable, and the string catalog is close to free to adopt now and expensive to retrofit later.

### 7.5 `AVAudioSession` is deactivated on every pause

`PlayerService.pause()` (`Player.swift:378`) calls `deactivateSession()`, which does `setActive(false, options: .notifyOthersOnDeactivation)`.

This is unusual for a media app. Deactivating on pause:

- lets other audio (music, a navigation app) grab the session immediately, so resuming from the lock screen or CarPlay may fail or duck;
- causes route churn on Bluetooth, where reactivation costs a noticeable reconnect delay;
- is not what the Now Playing / remote-command contract expects — the system assumes a paused player still owns its session.

The usual pattern is to deactivate only in `stop()`. The comment on `deactivateSession` explains the *intent* (let interrupted music resume) which is a real consideration — but a pause is not an interruption ending, and this trades a rare nicety for a common annoyance. Worth measuring on a real Bluetooth device.

### 7.6 The `listenarc://` URL scheme is registered but unhandled

`Info.plist` declares `CFBundleURLSchemes: [listenarc]`, and `SampleData` uses `listenarc://sample/indicator` as a sentinel feed URL. There is no `onOpenURL` handler anywhere. Opening a `listenarc://` link launches the app and does nothing. Either implement a handler or drop the declaration — an advertised scheme that silently no-ops is worse than none.

---

## 8. Testing

The detection stack is genuinely well covered: 14 files, ~100 test methods, with real parity fixtures against the Python reference (`WordPieceParityTests`, `WindowingParityTests`), policy validation, passthrough semantics, and — impressively — tests that assert the app does not *terminate* (`BackgroundPrepareTests.testPreparingAnEpisodeDoesNotTerminateTheApp`). `AppAuditFixTests.testBundledResourcesContainNoDeveloperHomePaths` is a nice touch.

The gap is concentrated in one place.

### 8.1 `PlayerService` has zero tests — **High**

785 lines, and the code that decides *what audio a user actually hears*. Untested:

- `validPlaybackSegments` — the coalescing of adjacent segments within 1.0 s, the `override != .notAnAd` filter, the sort. **Pure, static, `[AdSegment] → [PlaybackSegment]`** — trivially testable.
- The skip decision in `tick` — the `>= start && < end - 0.3` window, the 5-second `minSkip` floor, `skipSuppressedUntil`.
- `undoLastSkip` — which, per §1.1, is broken. A test asserting "after undo, the playhead stays inside the segment for the segment's remaining duration" would have caught it.
- `finishAndAdvance` vs `skipToNextInQueue` — the distinction the comment at `Player.swift:481` calls out as important (one consumes the episode, one does not) is enforced by nothing.
- `adoptAssetDuration` — the feed-duration-is-a-lie logic that the comment at `Player.swift:70` describes as the reason post-rolls were never skipped.

The first two are the ones I would actually write: both are pure functions over value types, both encode a rule stated in a comment as load-bearing, and both are currently free to regress silently. That is a different situation from the lexical parser, which is frozen and already covered.

### 8.2 `FeedParser` and `OPMLParser` are untested

`FeedParser` is 120 lines whose doc comment is *"Deliberately forgiving. Real podcast RSS is malformed in endless ways and the rule is: never crash, skip what we can't read."* That is a specification, and nothing checks it. The four date formats, the `<image>`/`<itunes:image>` precedence, the enclosure-type default (`attrs["type"]?.hasPrefix("audio") ?? true` — note it accepts enclosures with *no* type), and the guid-falls-back-to-enclosure-URL rule are all uncovered.

### 8.3 `EpisodeAutomation.cleanupPlayed` is untested

It **deletes downloaded audio, transcripts, ad segments, and chapters**. The retention window arithmetic, the `keeping currentGUID` exclusion, and the pre-lifecycle backfill are the highest-consequence untested logic after the player. `retentionLapsed` is pure and takes injectable `now:` and `retention:` — it was clearly written to be testable.

### 8.4 `ChapterReducer.reduce` is untested

~60 lines with the trickiest control flow in the file: ad-span exclusion, boundary snapping to `ad.end`, two passes of the sub-120-second absorption rule, and the synthetic "Introduction" insertion whose interaction with the second pass the comment explicitly flags as subtle. Pure function, `[ChapterCandidate] → [ChapterCandidate]`.

---

## 9. Build, packaging, and configuration

### 9.1 Fourteen stale build directories in the working tree

`app/` contains `.build`, `.build-agents`, `.build-audit`, `.build-audit-device`, `.build-audit-mac`, `.build-audit-mac-adhoc`, `.build-audit-mac-nosign`, `.build-device`, `.build-fix`, `.build-release`, `.build-settings-background`, `.build-settings-device`, `.uv-cache`. They are gitignored (`app/.build*/`), but they make `find`, `grep`, and Spotlight slower and confuse tooling. Worth a `scripts/clean.sh` and a convention of one derived-data path.

### 9.2 `NSAllowsArbitraryLoads: true`

The `project.yml` comment justifying this is thorough and correct about *why* media-only is insufficient. Two notes: App Store review asks for a justification string, and the current setup will draw one; and `NSAllowsArbitraryLoadsForMedia: true` alongside `NSAllowsArbitraryLoads: true` is redundant — the blanket flag subsumes it.

### 9.3 `NSMicrophoneUsageDescription: "Not used. Required by the Speech framework."`

Accurate and honest, but this string is shown to users in a system permission dialog. "ListenArc does not record audio. This permission is required by Apple's on-device speech framework." reads better in the alert. Also worth verifying it is still required at all — `SpeechAnalyzer` with a file input may not need it, in which case both microphone and speech-recognition entries could be dropped.

### 9.4 `Pipeline.maxConcurrentJobs` is duplicated as a literal

`BackgroundIdentifiers.continuedSlots` (`BackgroundWork.swift:41`) hard-codes `(0..<2)` with a comment explaining that it must match `Pipeline.maxConcurrentJobs` and cannot read it because of actor isolation. `BackgroundPrepareTests` checks the Info.plist agrees. A `nonisolated static let` on `Pipeline` (the value is a compile-time constant) would let both read the same source.

---

## 10. Suggested order of work

Ranked by (user impact ÷ effort). Nothing here changes detection behaviour except where stated.

**Do first — small, high value**

1. **§1.1** Fix `undoLastSkip`. Two lines. A visible feature is currently broken.
2. **§3.7** Move the four test fixtures to `Tests/Resources/`, wrap `SampleData` in `#if DEBUG`. ~750 KB off every download; no code risk.
3. **§4.1** Stop `Episode.localURL` from calling `fileExists`. One accessor; removes a syscall per row per frame.
4. **§5.4** One cancellable `FeedRefresh.refreshAll`. Fixes the un-cancellable 200-feed pull-to-refresh.
5. **§8.1** Two tests: `validPlaybackSegments` coalescing, and skip/undo behaviour. Locks in fix #1.

**Then — the consolidation pass**

6. **§2.1** Gate `Trace`, `AdRules.evaluate`, and the long-range half of `buildLineFeatures` on `!policy.passthrough || collectTrace`. Same output, materially less work per episode.
7. **§3** Delete the confirmed-dead symbols (§3.1–§3.6). Start with the non-schema ones; treat `Playlist`, `AdSegment.confidence`, and the two `detectorVersion`s as one deliberate migration.
8. **§3.5** Decide `Pipeline.lastError`: surface it or delete it and unthread `pipeline:` from `Persistence.save`.
9. **§5.1** Extract the shared transcript-screen behaviour. **§5.2/§5.3** extract `PrepareButton` and `QueueToggleButton`.
10. **§4.2/§4.3** Bound the two unbounded `@Query`s and give `addPodcast`/`applyPodcastRules` the same predicate treatment `pendingEpisodes` already has.

**Then — product**

11. **§7.3** Accessibility labels on the 29 icon-only controls, and an adjustable action on the scrubber. Largest product gap in the audit.
12. **§7.1** Make "only while charging" true, or rename it.
13. **§7.2** Surface search/subscribe failures.
14. **§2.2** Decide what `gatePassed: false` should mean, and write it down.

**Background / opportunistic**

15. **§4.4** Unsafe-buffer the Core ML multi-array paths.
16. **§2.3/§2.4** Split the four oversized files; rename `Dop/` → `ListenArc/`.
17. **§2.5** One preferences mechanism instead of three.
18. **§8.2–§8.4** Tests for `FeedParser`, `cleanupPlayed`, `ChapterReducer`.

---

## 11. What I did not verify

- **Runtime behaviour.** I read the code and built it; I did not run the app or the test suite. The §1.1 undo bug is derived from reading `seek`/`undoLastSkip`/`tick` together and I am confident in the trace, but it has not been observed on device.
- **§7.5 (audio session on pause)** is a judgement call about a documented-but-unusual choice, not a proven defect. It needs a Bluetooth device to settle.
- **§4.7** assumes SwiftUI re-evaluates the named computed properties on each body pass. `AdTimeline` specifically may be skipped by SwiftUI's structural comparison since its inputs are a class reference and a `Double`; I did not instrument it.
- **Migration cost** of removing the SwiftData fields in §3.1 against real user stores.
- **`docs/plans/AD-ENGINE-MATRIX-BENCHMARK.md` status.** It is marked "Plan; not started". If it has since run, some of §2.1's framing (passthrough as temporary) may already be resolved.
