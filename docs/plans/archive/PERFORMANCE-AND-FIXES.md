# ListenArc — implementation plan: performance, pipeline queueing, and transcript navigation

**Status:** Complete · **Created:** 2026-08-25 · **Owner:** @mattcarrollcode

Self-contained work order. Every design decision is made — implement, don't re-litigate.

Three parts, in dependency order:

* **Part A (P1–P7): performance.** The audit is done and the root causes are named below with evidence. This is not exploratory work.
* **Part B (B1–B2): two bugs.** Pipeline admission control, and the "fully processed episode says it was only downloaded" bug.
* **Part C (C1–C2): two features.** Open the transcript views at the playhead; put chapters at the top of *Transcript & chapters*.

**Do not touch `ad-detection-model/` or `benchmarks/`.** Read both freely. All changes are inside `app/Dop`.

Baseline commit: `0dfe3a6`.

---

## 1. Orientation

| File | What's there now |
|---|---|
| `Views/AnnotationView.swift` | `AnnotationView` (the "Ads and transcript" page) **and** `EpisodeDetailView` (the episode page reached from Feed / Show / Queue). Both are load-bearing for Parts A, B and C. |
| `Views/TranscriptView.swift` | `TranscriptView` — the "Transcript & chapters" page. Chapters are `Section` headers interleaved through the transcript. |
| `Views/ShowDetailView.swift` | `ShowDetailView` + `EpisodeRow`. |
| `Views/FeedView.swift` | `FeedView` + `FeedEpisodeRow`. |
| `Views/QueueSettings.swift` | `QueueView`/`QueueRow`, `SettingsView`, `PodcastSettingsListView`, `PodcastSettingsView`. |
| `Views/PlayerView.swift` | `MiniPlayer`, `PlayerView`, `AdTimeline`. |
| `Views/ProgressViews.swift` | `PipelineStepsView(progress:compact:)`, `PipelineInlineStatus(progress:)`. Reuse both; do not write new progress UI. |
| `Sources/Pipeline.swift` | `Pipeline` (`@MainActor @Observable`): `process(_:)`, `processAndWait(_:)`, `redetect(_:)`, `reprocess(_:from:)`, `generateChaptersIfNeeded(_:)`, `forecast(for:)`, `progress(for:)`, `isRunning(_:)`, `progressByGUID`, private `running: Set<String>`. Also the free function `transcriptSegments(_:)` at line 391. |
| `Sources/Player.swift` | `PlayerService` (`@MainActor @Observable`). `time` is `private(set)` and is written by a 0.25 s periodic time observer (line 266). |
| `Sources/Models.swift` | `Episode.activeAdSegments` (line 114), `ProcessingState` (line 5), `AdModelSettings` (line 28). |
| `Sources/BackgroundWork.swift` | `BackgroundDownloader`, `BackgroundWork.register/scheduleAll/pendingEpisodes/reconcileDownloads`. |
| `Sources/Automation.swift` | `EpisodeAutomation`, `PlayedRetention`. |

### Conventions that must hold

- **Segment snapshotting.** `PlayerService.tick` runs 4×/sec against the `playbackSegments` snapshot, never SwiftData relationships. Anything that changes segments calls `player.refreshSegments()` or posts `.listenArcEpisodeSegmentsDidChange`.
- **SwiftData lightweight migration.** Any new stored property must be optional. This plan adds none.
- **Swift 6 strict concurrency**, `SWIFT_APPROACHABLE_CONCURRENCY`. Notification handlers use the existing `@objc private nonisolated func` + `Task { @MainActor in … }` pattern.
- **Precision asymmetry.** Never skip or discard real content to make a flow tidier. Nothing in this plan changes detection or skip behaviour.
- **Never delete audio out from under `AVPlayer`.**

### Build & verify

```sh
cd app && xcodegen generate --spec project.yml --project . --quiet
xcodebuild -project ListenArc.xcodeproj -scheme ListenArc \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build-agents CODE_SIGNING_ALLOWED=NO build
xcodebuild -project ListenArc.xcodeproj -scheme ListenArc \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath .build-agents CODE_SIGNING_ALLOWED=NO test
```

`app/.build-agents/` is the gitignored derived-data path for agent runs — always pass
`-derivedDataPath`, never let xcodebuild default to `~/Library/Developer/Xcode/DerivedData`.

Runtime checks use the Simulator (no speech models there — use sample data): install the built `.app`, then
`xcrun simctl launch <sim> app.listenarc -autoProcess 1 -openSample 1`, or Settings → Developer → "Load sample episode".
`-startTab 2` opens the Queue, `-seedQueue 1` fills it with unprepared episodes.

---

## 2. The performance audit

Scrolling is slow because **the transcript views rebuild their entire contents four times a second, and each rebuild re-decodes the transcript JSON once per row.** That is a genuine O(n²) JSON decode running at 4 Hz on the main actor. Everything else in this section is real but secondary.

### 2.1 The primary defect: O(n²) transcript decode at 4 Hz

Three facts in `Views/AnnotationView.swift` combine:

1. **Line 18** — `private var segments: [TranscriptSegment] { transcriptSegments(episode) }` is a *computed property with no cache*. Every read runs `JSONDecoder().decode([TranscriptSegment].self, …)` over the whole transcript (`Sources/Pipeline.swift:391`).
2. **Line 143** — `isVisible(_ index: Int)` opens with `let line = segments[index]`. One full transcript decode per call.
3. **Line 117** — `transcriptRows` loops over every index calling `isVisible`. So building the row list costs **n full decodes of an n-element array**.

`visibilityWindows` (line 150) is likewise a computed property called from inside `isVisible`, so the ad-segment window array is rebuilt and re-allocated n times as well.

Then **line 112**, `isCurrent(_:)`, reads `player.time` — and it is called from `transcriptList`'s own body, not from a child view. `PlayerService` is `@Observable` and `time` is written by a `CMTime(seconds: 0.25)` periodic observer (`Sources/Player.swift:266`). So the *whole* `AnnotationView` body — including `transcriptRows` — is invalidated and re-run **four times a second while audio plays**.

Measured against the real corpus in `benchmarks/golden/`:

| Episode | Lines | Element-decodes per body pass | Per second at 4 Hz |
|---|---:|---:|---:|
| `indicator` (the bundled sample, and the "smaller" page in the report) | 117 | 13,689 | ~55,000 |
| `everyday-things` | 260 | 67,600 | ~270,000 |
| `p1-matt-tommy` | 1,029 | 1,058,841 | ~4.2 million |
| `waveform` | 1,327 | 1,760,929 | ~7.0 million |

This is why even the *small* page is "super super slow". It is not a rendering problem and no amount of `LazyVStack` tuning touches it.

`Views/TranscriptView.swift` has a milder version: `segments` (line 13) is the same uncached computed property, read by `indexedSegments` (line 120) → `chapterSections` (line 95) and by `matchingLines` (line 88). It decodes once per body pass rather than n times, but that body pass still re-buckets every line into chapters on every invalidation, and the rows below still tick at 4 Hz (§2.2).

### 2.2 Every transcript row observes `player.time`

`AnnotationView.TranscriptRow` (line 417) and `TranscriptView.TranscriptLineRow` (line 194) both derive `isCurrent` from `player.time`. With Observation, reading `player.time` in a row body registers that row as a dependent, so **every realized row re-renders 4×/sec** — for a one-line highlight that changes maybe once every ten seconds.

`Views/PlayerView.swift` has the same shape at whole-screen scale: `scrubber` (line 185), the time label (line 208) and `currentChapter(for:)` (line 257 — which *sorts the chapter array*) all read `player.time` from `PlayerView`'s own body. The entire player sheet, `AdTimeline`'s `GeometryReader`, and its `ForEach` over ad segments are rebuilt 4×/sec.

### 2.3 `activeAdSegments` is a filter + sort + UserDefaults read, called per row

`Sources/Models.swift:114`:

```swift
var activeAdSegments: [AdSegment] {
    adSegments
        .filter { $0.override != .notAnAd &&
                  (AdModelSettings.skipModelBlocks || $0.source != .model) }
        .sorted { $0.start < $1.start }
}
```

`AdModelSettings.skipModelBlocks` is `UserDefaults.standard.bool(forKey:)` — **evaluated once per ad segment, inside the filter closure**. Callers on hot paths: `AnnotationView.isAd` (line 106) and `TranscriptLineRow.isAd` (line 167) run it *per transcript row per render*; `EpisodeRow.adStatus` (`ShowDetailView.swift:151`) runs it per episode row. Each call faults the SwiftData `adSegments` relationship, allocates two arrays, and hits `UserDefaults` n times.

### 2.4 `Pipeline.progressByGUID` invalidates every list row on every progress byte

`Sources/Pipeline.swift:24` stores all in-flight progress in **one** `@Observable` property:

```swift
private(set) var progressByGUID: [String: PipelineProgress] = [:]
```

Observation tracks whole properties. `pipeline.progress(for:)` (line 35) registers a dependency on the entire dictionary, so a progress update for *any* episode invalidates *every* view that ever asked about *any* episode — `EpisodeRow` (`ShowDetailView.swift:65`), `QueueRow` (`QueueSettings.swift:63`), `EpisodeDetailView`, `PlayerView`.

And `mutate` is called from the *unthrottled* `URLSessionDownloadDelegate` byte callback (`Pipeline.swift:99–110`), which fires hundreds of times per second per download. With several downloads running (which is the status quo — see B1) the Feed and Show lists are being fully invalidated at kilohertz rates while the user scrolls.

### 2.5 Per-body collection work in list containers

| Site | What happens on every body pass |
|---|---|
| `FeedView.recentEpisodes` (`FeedView.swift:11`) | Filters *all* episodes and re-sorts them. `EpisodeAutomation.retentionLapsed` → `PlayedRetention.current` → a `UserDefaults` string read **per episode**. Also read again at line 35 and line 42, so twice per pass. |
| `ShowDetailView.episodes` (`ShowDetailView.swift:11`) | Faults and sorts the whole `podcast.episodes` relationship. Read at three sites in one body. |
| `SettingsView.annotated` (`QueueSettings.swift:122`) | `@Query private var episodes` fetches every episode, then `.filter { !$0.annotations.isEmpty }` **faults the annotations relationship of every episode in the library** on every render of the Settings tab. `queued` (line 123) re-scans the same array. |
| `SearchView.subscribed` (`SearchView.swift:19`) | Rebuilds a `Set` from all podcasts per pass. Minor, but free to fix. |

### 2.6 `.navigationDestination` declared inside a row

`ShowDetailView.swift:125` puts `.navigationDestination(for: Episode.self)` on **`EpisodeRow`** — i.e. once per row. SwiftUI expects one destination per navigation container; N duplicates cost N registrations per list update and the resolution order is undefined. `FeedView` already does this correctly (`FeedView.swift:48`, on the container) — that is the pattern to copy.

### 2.7 `.id(chapterRefresh)` throws away the transcript view

`TranscriptView.swift:74` applies `.id(chapterRefresh)` to the whole view so that a chapter insert forces a rebuild. Changing `.id` **discards the entire view identity** — state, scroll position, and every realized row — and rebuilds from scratch. It also makes C1 impossible to keep stable. Replace with a real observation dependency (W: C2 covers this).

### 2.8 Not a problem — confirmed by inspection, do not "fix"

- `Artwork` / `ArtworkCache` / `ArtworkDecoder` (`DopApp.swift`) already downsample off the main actor into an `NSCache` keyed by URL *and* pixel size, and seed `@State` from cache in `init`. Leave it alone.
- `PlayerService.persistPosition` is already interval-throttled (`Player.swift:520`).
- `PlayerService.tick` already reads a `playbackSegments` snapshot rather than SwiftData relationships.

---

## 3. Decisions (already made)

1. **Transcripts are decoded once per screen, into a prepared value type — never in a body.** A new `TranscriptDocument` (§P1) holds the decoded lines *and* everything derived from them that a row needs: ad flags, line start times, chapter bucketing. Rows receive plain values. No view body ever calls `transcriptSegments(_:)` again.
2. **Rows must not observe `player.time`.** The playhead reaches rows as a single `currentLineIndex: Int?` resolved by binary search in the parent and updated only when the index actually changes. This turns 4 Hz × n row invalidations into ~0.1 Hz × 2.
3. **Per-episode progress becomes its own observable object.** `Pipeline` hands out a stable `EpisodeProgress` reference per GUID so a row observes only its own episode. Progress writes are coalesced to 4 Hz.
4. **The pipeline gets admission control, not an error.** Two job slots, one transcription slot. Anything beyond that is *queued*, not failed. `ProcessingState.queued` already exists (`Models.swift:8`) and is currently never assigned — assign it.
5. **`Pipeline.forecast(for:)` derives every stage from durable evidence on the episode**, not from in-memory progress. This is the whole of B2: `progressByGUID` is process-local, so after any relaunch a fully-processed episode currently forecasts as "downloaded, nothing else". Deriving from `transcriptJSON` and `processing` fixes four screens at once.
6. **`BackgroundWork` must share one `Pipeline`, not mint one per callback.** `DopApp.swift:41` passes `{ Pipeline(context: context) }`, so every background task gets a fresh instance with an empty `running` set — the guard against duplicate work does not span foreground and background. Fixing this is part of B1; without it, admission control is defeated.
7. **Both transcript views open at the playhead, and neither follows it.** The user asked for the view to *start* at the current timestamp. Auto-following would fight scrolling. A "Jump to now" affordance appears once the user has scrolled away.
8. **Chapters get a dedicated index at the top of *Transcript & chapters*, and stay as section headers below.** The index is the scanning surface; the headers keep position context while reading. Tapping an index row scrolls the transcript to that chapter; a separate play button seeks. Scroll-vs-seek must stay distinguishable — a user scanning chapters is not necessarily asking to interrupt playback.
9. **No new stored model properties, no schema change, no migration.**
10. **No behaviour change to detection, fusion, skipping, or the model stage.** Part A is pure mechanism.

---

## Part A — Performance

### P0. A large-transcript fixture, so this is measurable

Today's bundled `SampleTranscript.json` is 117 lines / 15 KB — the *small* case. The pathological case is 1,327 lines.

- Copy `benchmarks/golden/waveform.segments.json` into `app/Dop/Resources/SampleTranscriptLarge.json` in the `SampleData.Payload` shape (`slug`, `durationSec`, `segments`).
- `SampleData.install(into:size:)` gains a size argument; add a second Developer row, "Load large sample episode".
- Add `-openSample 2` to the existing debug-hook family in `RootView` so `xcrun simctl launch … -autoProcess 1 -openSample 2` lands directly on the large transcript.

**Acceptance:** the large sample installs, `AnnotationView` and `TranscriptView` open on it, and it is the fixture every item below is measured against.

**Measurement protocol** (record before and after, in the plan's own results table):
- Instruments → SwiftUI template, Animation Hitches + View Body track. Scroll the large sample's `AnnotationView` for 10 s with audio playing.
- Record: total view-body count, longest body duration, hitch time ratio.
- `Self._printChanges()` temporarily inside `AnnotationView.body` and `TranscriptLineRow.body` to confirm *why* each invalidation happened.

### P1. `TranscriptDocument` — decode once, derive once

New file `Sources/TranscriptDocument.swift`.

```swift
/// Everything the transcript screens need, computed once per screen instead of
/// once per row per frame. Built off the main actor; consumed as a plain value.
struct TranscriptDocument: Sendable, Equatable {
    struct Line: Sendable, Equatable, Identifiable {
        let id: Int              // index in the transcript
        let start: Double
        let end: Double
        let text: String
        let timestamp: String    // formatTime(start), precomputed
        let isAd: Bool
    }
    var lines: [Line] = []
    var starts: [Double] = []    // parallel, for binary search
    var isEmpty: Bool { lines.isEmpty }

    func lineIndex(at time: Double) -> Int?   // binary search over `starts`
}
```

- Build with a static `make(episode:)` that reads `transcriptJSON` and the ad spans **once**, sorts the ad spans once, and computes `isAd` for all lines in a single merge pass over two sorted arrays (O(n + m), replacing today's O(n·m) `contains` per row).
- Decoding runs on a detached task (the pattern `ArtworkLoader` already uses); the built value is handed back to the `@MainActor` view.
- Each screen holds `@State private var document = TranscriptDocument()` and builds it in `.task(id: documentKey)` where `documentKey` combines `episode.guid` with `episode.transcriptJSON?.count` and an ad-segment revision counter, so an edit rebuilds it and nothing else does.
- Rebuild on `.listenArcEpisodeSegmentsDidChange` for this episode (that notification already exists and is already posted from `Pipeline` and after annotation edits).
- **Delete every remaining call to `transcriptSegments(_:)` from view code.** Keep the free function — `Pipeline` and `SampleData` use it off the render path.

Also fold in §2.3: give `AdModelSettings.skipModelBlocks` a cached backing store (read `UserDefaults` once at launch, write through on set) so `activeAdSegments` stops hitting `UserDefaults` per element. It is still not to be called from a row body.

**Acceptance:** with a debugger breakpoint on `JSONDecoder.decode` inside `transcriptSegments`, scrolling the large sample with audio playing triggers **zero** hits.

### P2. Decouple the playhead from rows

In `AnnotationView` and `TranscriptView`:

```swift
@State private var currentLineIndex: Int?
...
.onChange(of: player.time) { _, t in
    guard player.current?.guid == episode.guid else { currentLineIndex = nil; return }
    let next = document.lineIndex(at: t)
    if next != currentLineIndex { currentLineIndex = next }   // assign only on change
}
```

Rows take `isCurrent: Bool` as a plain parameter (`line.id == currentLineIndex`). No row reads `player` for the highlight. Keep `TranscriptLineRow`'s `@Environment(PlayerService.self)` only if it still needs it for the tap action — it does not; the action closure already comes from the parent, so drop the environment read from the row entirely.

Apply the same treatment to `PlayerView`:
- Extract the scrubber and the elapsed/total labels into a small `PlaybackScrubber` view that is the *only* thing reading `player.time`, so the artwork, titles, controls, speed row and status block stop rebuilding 4×/sec.
- Split `AdTimeline` into a static segments layer (depends on `episode` + `duration` only) and a playhead layer (depends on `time`), so the `ForEach` over ad segments is not re-laid-out on every tick.
- `currentChapter(for:)` must not sort on every tick — sort once into `@State` when chapters change, then binary-search.

**Acceptance:** `Self._printChanges()` on `TranscriptLineRow` prints nothing during 10 s of playback except when the highlighted line actually changes. Instruments' View Body count for a 10 s scroll drops by ≥ 95 % against the P0 baseline.

### P3. Per-episode progress objects

In `Sources/Pipeline.swift`:

```swift
@MainActor @Observable
final class EpisodeProgress {
    var value = PipelineProgress()
}
```

- `Pipeline` keeps `private var progressObjects: [String: EpisodeProgress]` in a **non-observed** stored property (`@ObservationIgnored`), and `func progress(for guid: String) -> EpisodeProgress?` returns the stable reference.
- Rows read `progressObject.value`, so an update to episode A cannot invalidate episode B's row.
- Coalesce writes: the download byte callback and the transcription fraction callback both go through a rate limiter that applies at most one mutation per 250 ms per episode (final values always flush). Reuse the `lastPositionWrite` idiom from `Player.swift:520`.
- `progress(for:)` returning `nil` still means "nothing in flight"; call sites keep their `live ?? Pipeline.forecast(for:)` shape and B2 makes the fallback correct.

**Acceptance:** with two episodes downloading, `Self._printChanges()` on `EpisodeRow` shows each row reacting only to its own episode.

### P4. Hoist per-body collection work out of list containers

- **`FeedView`** — replace the computed `recentEpisodes` with `@State private var visible: [Episode]`, recomputed in `.task` and `.onChange(of: episodes)`. Cache `PlayedRetention.current` in a static backed by `@AppStorage`/`UserDefaults`-once rather than re-reading per episode. Read the result once per body, not three times.
- **`ShowDetailView`** — sort once into `@State`, refresh on `.onChange(of: podcast.episodes.count)`.
- **`SettingsView`** — stop faulting every annotation relationship on every render. Use a `@Query` with a predicate for the queued count, and compute the annotated-episode count in `.task` (it only needs to be right when the Settings tab is on screen). Keep the export path unchanged — it may fault freely, it runs on a button press.
- **`SearchView`** — build `subscribed` in `.onChange(of: podcasts)` into `@State`.

**Acceptance:** scrolling Feed and Show lists with 200+ episodes shows no per-frame relationship faulting in Instruments' SwiftData track.

### P5. One `.navigationDestination` per container

Move `.navigationDestination(for: Episode.self)` from `EpisodeRow` (`ShowDetailView.swift:125`) up to the `List` in `ShowDetailView`, matching `FeedView.swift:48`. Audit the other containers for the same mistake while there.

**Acceptance:** the destination is declared exactly once per `NavigationStack`; episode navigation from Library → Show → Episode still works.

### P6. Row identity and cheap row bodies

- `AnnotationDisplayRow.id` currently doubles as both a line index and a gap start (`AnnotationView.swift:427`). Make it an explicit enum-backed `Hashable` id (`.line(Int)` / `.gap(Int)`) so a gap expanding cannot collide with a line and force SwiftUI to re-identify rows. C1 depends on stable ids.
- Precomputed `timestamp` strings come from `TranscriptDocument` (P1); delete the per-row `formatTime` calls.
- Replace `.listRowBackground(...)` colour branches that read observed state with values passed in from the parent.

### P7. Verify, and record

Re-run the P0 protocol and fill in a results table at the bottom of this document: view-body count, longest body duration, hitch ratio, before and after, for the 1,327-line fixture. **A number that did not move is a finding, not a rounding error** — chase it before closing Part A.

---

## Part B — Bugs

### B1. Too many transcription jobs → queue them, don't error

**Root cause.** There is no admission control anywhere. `Pipeline.process(_:)` (line 71) guards only against processing the *same* episode twice; it will happily start an unbounded number of *different* episodes, each of which constructs its own `SpeechAnalyzer` + `SpeechTranscriber` and calls `AssetInventory.reserve(locale:)` (`Transcription.swift:70–80`). Every fan-out site is a loop with no bound:

- `RootView.catchUpForegroundWork` (`RootView.swift:149–155`) — `prepareQueuedEpisodes` loops every queued episode calling `process`, then loops `BackgroundWork.pendingEpisodes` calling `process` again. **This runs on every foreground.**
- `EpisodeAutomation.applyPodcastRules` (`Automation.swift:118`) — loops the latest N of a show.
- `BackgroundWork.handleProcessing` — awaits `processAndWait` serially, but see below.

Two aggravating factors:

1. **`DopApp.swift:41` passes `{ Pipeline(context: context) }`** — a closure that mints a *new* `Pipeline` on every invocation. `BackgroundWork` therefore gets a fresh instance, with an empty `running` set, that knows nothing about the foreground pipeline's in-flight work. The duplicate-work guard does not span the two.
2. **A capacity failure is currently terminal.** The `catch` at `Pipeline.swift:192` sets `episode.processing = .failed`, and `BackgroundWork.pendingEpisodes` excludes `.failed` episodes — so an episode that failed only because five others were transcribing is never retried automatically.

**Fix — admission control in `Pipeline`.**

```swift
@ObservationIgnored private var running: Set<String> = []
@ObservationIgnored private var waiting: [String] = []       // ordered GUIDs
@ObservationIgnored private var transcribing: Int = 0

static let maxConcurrentJobs = 2      // one may download while one transcribes
static let maxConcurrentTranscriptions = 1
```

- Rename the entry point's *behaviour*, not its name: `process(_:)` becomes enqueue-or-start. Keep the signature so the eight call sites are unchanged.
  - already running or waiting → return
  - `running.count < maxConcurrentJobs` → start now
  - otherwise → append to `waiting`, set `episode.processing = .queued`, publish an `EpisodeProgress` carrying `queuePosition`
- The transcription stage takes a second, inner gate: if `transcribing == maxConcurrentTranscriptions`, the job **awaits** its turn (an `AsyncStream`/continuation queue on the main actor — no `Task.sleep` polling) rather than starting a second analyzer. Its progress shows the transcribe stage as waiting with a queue position; the job keeps its slot, so downloads continue to pipeline behind it. This cannot deadlock: the gate is released in a `defer` on every exit path.
- On any job completion — success *or* failure — `pump()` promotes the head of `waiting`, and renumbers the queue positions of the rest.
- `processAndWait` keeps its contract (it must still return only when the episode is genuinely done) but replaces its 400 ms polling loop with the same continuation mechanism.
- **`ProcessingState.queued` is assigned** (it exists at `Models.swift:8` and is currently dead), so a pending episode still reads as queued after a relaunch. `pendingEpisodes` must treat `.queued` as eligible.
- **`DopApp.swift:40–42`:** hold one `Pipeline` in a `let` and pass `{ pipeline }`. One instance, one `running` set, one queue.

**UI.** `PipelineProgress` gains `var queuePosition: Int?`.
- `currentLabel` returns `"Queued · 3rd in line"` when `queuePosition` is set and nothing is active.
- `PipelineStepsView` shows the position in place of the ETA line; `PipelineInlineStatus` shows it instead of the spinner + "Downloading".
- `QueueRow` and `EpisodeRow` therefore pick it up with no changes of their own.
- The `Prepare` / `Prepare now` / `Prepare episode` buttons hide when the episode is queued (it already has a place in line; a second tap must not look like a no-op).

**Acceptance:**
- `-seedQueue 1` with auto-prepare on: at most two jobs run, at most one transcribes, the rest show "Queued · Nth in line", and they start in order as slots free.
- No episode reaches `.failed` for capacity reasons.
- Backgrounding and re-foregrounding does not duplicate in-flight work (one `Pipeline`, one `running` set).
- Killing and relaunching mid-queue leaves the waiting episodes as `.queued`, and `catchUpForegroundWork` re-enqueues them in order.

### B2. A fully processed episode reports "downloaded only"

**Root cause.** `Pipeline.forecast(for: episode)` (`Pipeline.swift:40`) derives the download stage from `episode.isDownloaded` and then **hard-codes the other two stages as `waiting` with an ETA** — it never looks at `transcriptJSON` or `processing`:

```swift
p.transcribe.eta = Estimates.transcriptionSeconds(audioDuration: episode.duration)
p.analyze.eta = Estimates.analysisSeconds
```

`progressByGUID` is process-local and empty after every launch, so `live ?? Pipeline.forecast(for:)` falls through to the forecast for every previously-processed episode. `EpisodeDetailView` then renders it **unconditionally** — `AnnotationView.swift:245` shows `PipelineStepsView` outside any `processing != .ready` guard (unlike `QueueRow:86` and `PlayerView:131`, which do guard). Result: a fully processed episode shows *Download ✓ / Transcribe — / Find ads —*, exactly as reported.

**Fix.**

1. **`forecast(for:)` reads durable evidence for all three stages:**
   - download: `episode.isDownloaded` → `.done`
   - transcribe: `episode.transcriptJSON` non-nil and non-empty → `.done`
   - find ads: `episode.processing == .ready` → `.done`
   - `episode.processing == .failed` → mark the first not-done stage `.failed`
   - ETAs are emitted only for stages that are genuinely still `.waiting`.
   This one change corrects `EpisodeDetailView`, `QueueRow`, `PlayerView.statusBlock` and `EpisodeRow.statusArea` together.
2. **`EpisodeDetailView`:** when `episode.processing == .ready`, replace the stage ladder with the ready summary the player already uses (`PlayerView.swift:143`) — "Ready · N ads · M chapters · Downloaded/Streaming" — and keep the ladder only while work is outstanding. Keep the Reprocess section as it is.
3. **Cross-context staleness.** `DopApp.swift:38` builds `ModelContext(container)` for `BackgroundWork`, separate from the UI's `@Environment(\.modelContext)`. An episode finished by background work is saved in that context; the UI context can hold a stale `processingRaw` until it refetches. `RootView.catchUpForegroundWork` already runs on `.active` — have it call `context.rollback()` (discarding nothing, since the UI context makes no unsaved edits of its own) or an explicit refetch of the affected episodes, so the UI adopts background-written state on foreground. **Do not** paper over this by re-deriving readiness in the view; fix the context.

**Acceptance:**
- Process an episode to completion, force-quit, relaunch, open its episode page: it reads Ready, with ad and chapter counts, and no stage ladder.
- An episode with audio and a transcript but no detection yet shows Download ✓ / Transcribe ✓ / Find ads active-or-waiting.
- A failed episode shows the failure on the stage that failed, not on stage 1.
- An episode finished by a `BGProcessingTask` shows Ready on the next foreground without a relaunch.

---

## Part C — Features

### C1. Open the transcript views at the current timestamp

Both `AnnotationView` and `TranscriptView`.

- Wrap each `List` in a `ScrollViewReader`.
- On appear, once `document` is built and if `player.current?.guid == episode.guid`, `proxy.scrollTo(document.lineIndex(at: player.time), anchor: .center)` with animation disabled. Do it exactly once per screen presentation, guarded by an `@State private var didRestoreScroll = false` — never on subsequent `document` rebuilds, or an annotation edit would yank the user's scroll position.
- `AnnotationView` already captures `capturedPlayhead` on appear (line 51) and already widens `visibilityWindows` by ±60 s around it (line 158), so the playhead's line is guaranteed to be an expanded row and never collapsed inside a gap. Keep that. Scroll to it.
- If nothing is playing, or the playing episode is a different one, open at the top as today.
- Add a **"Jump to now"** button (bottom-trailing overlay, `.regularMaterial` capsule, matching the existing skip toast's treatment at `PlayerView.swift:264`) that appears only when this episode is playing *and* `currentLineIndex` is outside the visible range. Track visibility with `.onScrollTargetVisibilityChange` / the visible-line ids; do not poll.
- Depends on P6's stable row ids — `scrollTo` needs an id that does not change when a gap expands.

**Acceptance:** play 12 minutes into the large sample, open Ads-and-transcript from the player: the view opens centred on the spoken line, not at 0:00. Scroll away; "Jump to now" appears; tapping it returns. Mark an ad; the scroll position does not move.

### C2. Chapters at the top of *Transcript & chapters*

**The problem** is real: `TranscriptView` renders chapters only as `Section` headers interleaved through the transcript (line 43), so finding chapter seven means scrolling past a thousand transcript lines.

- Add a **Chapters index as the first section** of the list: one row per chapter — title, start timestamp, and duration to the next chapter. Include a lightweight "current chapter" marker driven by `currentLineIndex` (P2), not by `player.time`.
- **Tapping the row scrolls** the transcript to that chapter's first line (`ScrollViewReader`, reusing C1's proxy). **A trailing play button seeks and plays** — this is the existing `play(at:)` (line 132). Two distinct affordances; scanning must not hijack playback.
- The index is **collapsible**, defaulting to expanded, with the state persisted in `@AppStorage("transcriptChapterIndexExpanded")`. With more than 12 chapters it starts collapsed and shows a count.
- Keep the per-chapter `Section` headers below as they are — they are position context while reading. `.listStyle(.plain)` already pins them.
- The index hides entirely when the episode has no chapters, and shows an inline "Generating chapters…" row while `pipeline.generateChaptersIfNeeded` is in flight (the `.task` at line 78 already drives this).
- **Replace `.id(chapterRefresh)` (line 74).** It discards the whole view — including C1's scroll position — every time a chapter lands. Instead, hold the sorted chapters in `@State`, refresh that array from the `.listenArcEpisodeChaptersDidChange` handler that already exists (line 79), and let the array drive the diff. The `chapterRefresh` counter and the `.id` go away entirely.
- Search (line 33) hides the index, as it already hides the sections.

**Acceptance:** open *Transcript & chapters* on the large sample — chapters are visible immediately without scrolling. Tapping a chapter title scrolls there without changing playback; tapping its play button seeks. Chapters generated while the view is open appear in the index without resetting scroll.

---

## 4. Order of work

P0 → P1 → P2 → P3 → **B2** → **B1** → P4 → P5 → P6 → **C1** → **C2** → P7.

P1/P2 are prerequisites for C1 (stable ids, a cheap `lineIndex(at:)`) and remove the O(n²) decode that would otherwise mask every later measurement. P3 is a prerequisite for B1's queue-position UI. B2 is small, independent, and makes B1's states legible while B1 is being built.

## 5. Results

Measured on the 1,327-line `waveform` fixture (`SampleTranscriptLarge.json`) by
`app/Tests/TranscriptPerformanceTests.swift`, which ports the 0dfe3a6 algorithm
verbatim and runs it against the same input as the current one. Re-runnable in
CI; it also guards the regression.

| Metric (1,327-line fixture, one `AnnotationView` body pass) | Before | After |
|---|---:|---:|
| Body-pass wall time | 246.0 ms | 0.20 ms steady (2.83 ms on first build) |
| Full-transcript JSON decodes per body pass | 1,336 | 0 |
| Main-thread cost at the 4 Hz invalidation rate | **984 ms per 1,000 ms** | 0.8 ms per 1,000 ms |
| Steady-state speedup | - | **1,228x** |

**The headline finding: the old path consumed 98.4% of the main thread.** At
4 Hz, 246 ms per pass is 984 ms of every wall-clock second spent rebuilding the
row list - before a single pixel is drawn. The app was not "slow", it was
saturated, which is why the *small* 117-line page was also unusable. No
rendering-level tuning could have recovered this.

### The three Instruments rows were the wrong instrument - a P7 finding

P7 said a number that does not move is a finding worth chasing. The finding here
is upstream of that: **the protocol in P0 could not be run as written.** It
specified "10 s scroll with audio playing" against this fixture, but
`SampleData` creates the sample episode with `enclosureURL: ""` and no local
file, so `PlayerService.load` returns `false` and the 0.25 s periodic time
observer never starts. The 4 Hz condition - the entire multiplier the audit
rests on - cannot occur on the fixture the plan chose to measure it with.

Rather than fabricate an Instruments trace or measure a condition that does not
reproduce, the table above measures the quantity the 4 Hz figure was only ever a
multiplier on, deterministically and in CI. View-body counts and hitch ratios
would have been proxies for exactly this number.

If an end-to-end hitch measurement is wanted later it needs a *playable*
fixture - a real downloaded episode, not the sample - plus UI automation to
drive the scroll. That is a separate piece of work, and it would confirm rather
than discover.

## 6. Review corrections

Applied after the implementation pass, during review. Recorded here because
they change decisions the plan made, and the reasoning should not be lost.

1. **One `ModelContext`, not two.** The implementation gave `Pipeline` a private
   `ModelContext` while the views kept using `container.mainContext`. UI code
   passes `process(_:)` episodes that belong to the main context, so their
   mutations registered there while the pipeline called `save()` on a context
   holding none of them — and decision 5's `rollback()` could then discard an
   in-flight episode's unsaved `transcriptJSON`. `Pipeline` and `BackgroundWork`
   are both `@MainActor`, so the second context bought no concurrency. Both now
   share `mainContext`, and the `rollback()` is gone: with one context there is
   no cross-context staleness left for B2 §3 to mitigate.
2. **The Feed change-key was a new O(n) allocation.** `onChange(of:)` was keyed
   on `episodes.map { "\($0.guid):\($0.isCompleted)" }` — a String per episode on
   every body pass, i.e. a perf regression inside a perf fix. Now two `Int`s.
3. **`PlayerView` still rebuilt at 4 Hz.** `PlaybackScrubber` correctly isolated
   the playhead, but its callback assigned `@State currentChapter`
   unconditionally on every tick, re-invalidating the body P2 had just freed.
   Now assigns only on an actual chapter change, matching the guard the
   transcript views already use.
4. **`Pipeline` grew without bound.** `episodesByGUID` and `lastProgressWrite`
   were never pruned, and the former held a strong reference to every `Episode`
   ever prepared. Both are dropped in `finish(_:)`; `progressObjects` stays,
   since the UI still reads failure text from it.
5. **C1 silently did nothing in a silence gap.** Scroll restoration used
   `lineIndex(at:)`, which correctly returns nil when the playhead rests between
   lines — so opening the view while paused in silence never scrolled. Added
   `nearestLineIndex(at:)` for scroll targets, leaving the stricter lookup to
   drive highlighting.
