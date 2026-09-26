# Chapters repair and codebase fix plan

Date: 2026-09-13. Scope: whole repository at `bc3fbc3`. Chapters are the
priority; everything else is ordered by user impact.

## Baseline

- `scripts/verify.sh fast`: passes (diagnostic reader 16, collector/training 63,
  benchmark/matrix 42, website, AdDetectionCore 3).
- `scripts/verify.sh simulator` (iOS 26.5 runtime): 210 tests, 1 skipped
  (V3-only parity), 0 failures, no Swift warnings.
- None of the failures below are reachable by those suites: they involve
  Foundation Models on a device, view lifecycle, and deletion.

## 1. Chapters (P0)

### What the device shows

`diagnostics/` (build c4ebe67 + local diagnostics, iPhone16,2, iOS 26.6.1,
2026-09-05) recorded five chapter runs and **zero successes**:

| Episode | Segments | Result |
|---|---:|---|
| 6d6d9ecc | 483 | `guardrailViolation` ("Detected content likely to be unsafe") after 4 s |
| aaa330ed | 677 | `guardrailViolation` after 13 s |
| 7c344f20 | 1,962 | `guardrailViolation` after 18 s |
| adc6ae66 | 595 | `GenerationError -1`, coinciding with the app entering background |
| b4f7d833 | 146 | no result before the capture ended |

Generation logic is unchanged since that build, except `ChapterService.failureKind`
now files guardrail errors as the terminal outcome `guardrail_refused`, so those
episodes are never retried.

### Root causes

1. **One flagged chunk kills the episode.** `ChapterService.generate`
   (`Chapters.swift:62-91`) runs 3,500-character chunks in sequence and lets any
   error escape the loop. Episodes produce ~10–50 chunks; the macOS benchmark
   already saw a guardrail hit in 1 of 35 chunks (`benchmarks/ASSESSMENT2.md` §5).
   News, crime, health and politics shows trip the default guardrails routinely.
2. **Guided generation cannot relax guardrails.** Output is a `@Generable` type on
   the default model. Apple's `permissiveContentTransformations` suppresses
   `guardrailViolation` only for `String` responses; for `Generable` responses it
   behaves like `default`.
3. **Refusal is terminal.** `Pipeline.generateChaptersIfNeeded`
   (`Pipeline.swift:647-649`) never retries `guardrail_refused`, and the Retry
   button repeats the same deterministic (greedy) request.
4. **Silent failure looks like success.** A chunk whose output does not decode is
   skipped with no log (`Chapters.swift:76-79`). `ChapterReducer.reduce` always
   adds a t=0 "Introduction", so a run where nothing decodes saves one chapter as
   `complete`, and `episode.chapters.isEmpty` then blocks regeneration forever.
5. **Nothing owns the work.** The transcript screen awaits generation inside
   `.task` (`TranscriptView.swift:60-66`), so leaving the screen cancels a
   multi-minute run, which later restarts from chunk 0. The post-detection call is
   an untracked, unserialized detached `Task` (`Pipeline.swift:441-443`).
   Background drains, launch catch-up, and `needsPreparation` never consider
   chapters. A background transition is counted as a failure (3 failures stops
   retries for that revision).
6. **Failure is invisible where people look.** With no chapters, `TranscriptView`
   hides the chapter section entirely, and "Generating chapters…" disappears
   immediately when the pipeline already owns the run (the view's call returns at
   the `generatingChapters` guard). Status and Retry exist only on Episode details.
7. **Publisher chapters are ignored.** `RSSFeedParser` drops `podcast:chapters`
   and Podlove `psc:chapter`; embedded ID3/MP4 chapters are never read. Those are
   exact and free where they exist.

### Fix

**1.1 Generation that survives bad chunks (`Chapters.swift`).**
- Introduce one seam, `ChapterGenerating.respond(instructions:prompt:) async throws -> String`.
  Production uses `SystemLanguageModel(guardrails: .permissiveContentTransformations)`
  with a **String** response; tests inject per-chunk outcomes.
- Ask for one line per chapter, `L<line> | <title>`, and parse locally: accept only
  line IDs inside the chunk body, drop malformed lines. Timestamps still come from
  the transcript, never the model.
- Per-chunk error handling: guardrail/refusal/malformed output skips that chunk
  (counted); context overflow splits the chunk once and retries; `rateLimited`,
  `concurrentRequests`, `assetsUnavailable` and cancellation stop the run as
  *resumable*, not failed.
- Success requires at least one real candidate. `empty` only when every chunk ran
  and produced nothing. The synthetic t=0 chapter is added only alongside real
  candidates.
- Emit `chunks_total/ok/guardrail/malformed`; rename the duplicated
  `Chapters.resolve` span (used for both the availability cache and line resolution).

**1.2 One owner for chapter work (`Pipeline.swift`, new `ChapterWorker`).**
- A main-actor worker that serializes all chapter generation (one Foundation
  Models run at a time), tracks one job per episode, and exposes observable status
  (`queued`, `running n/m`, `failed(reason)`, `done`).
- Views call `pipeline.requestChapters(episode)` and never await it.
- Checkpoint candidates and the next chunk index per chunk (optional field,
  lightweight migration) so cancellation resumes instead of restarting.
- On `.background`, pause (not fail) and resume on activation. Do not start chapter
  runs from BG tasks until a device test shows Foundation Models works there
  without `rateLimited`.
- Backfill in `catchUpForegroundWork`: ready episodes without current chapters,
  queued and recently played first, in bounded batches.
- Replace the outcome strings with a `ChapterState` enum; keep
  `chapterFailureCount` for transient errors only.

**1.3 Migrate existing libraries.**
- Add `ChapterService.generatorVersion` to `chapterAttemptRevision`. Anything
  attempted by the old generator (including `guardrail_refused` and lone-Introduction
  `complete`) becomes eligible again; generate when chapters are missing *or* were
  generated by an older version (needs `Chapter.source`, 1.5).
- Use the existing, currently unused `EpisodeArtifactState.chaptersAreCurrent`
  (`Models.swift:335`): after re-detection, re-run only the local reduce against the
  new ad spans from persisted candidates. No model call.

**1.4 Make chapters visible and useful.**
- Transcript screen: chapter section always present for ready episodes, showing
  live progress ("Finding chapters · 7 of 22"), a failure reason with Retry, or
  "No chapters found". Show partial chapters as chunks complete.
- Player: chapter ticks on the scrubber (`AdTimeline`), previous/next-chapter
  buttons next to the existing current-chapter title; optionally chapter
  number/count in Now Playing.

**1.5 Publisher chapters first.**
- `Chapter.source`: `publisher` / `embedded` / `generated` (optional, defaults to
  `generated`).
- Parse `<podcast:chapters url type>` and `<psc:chapters>` in `RSSFeedParser`;
  fetch JSON chapters with a size cap and timeout once the episode is ready.
- After download, read embedded chapters via
  `AVURLAsset.loadChapterMetadataGroups(bestMatchingPreferredLanguages:)`.
- Publisher/embedded chapters (≥2 entries) win and skip generation; still drop any
  that fall inside ad spans; never overwrite them with generated ones.

**Tests (only for code being changed).** Line-output parser (valid, out-of-body,
malformed, duplicates); per-chunk isolation through the seam (guardrail on chunk k
still yields chapters; all chunks failing is not `complete`); generator-version
migration re-admits old `guardrail_refused` and Introduction-only episodes; the
worker survives dismissing the transcript view; `podcast:chapters` JSON and PSC
parsing.

**Device acceptance.** On an iPhone, rerun the five captured episodes plus two with
publisher chapters. Every episode ends with more than one chapter or a visible,
retryable reason; leaving the transcript mid-run does not restart it; backgrounding
pauses and resumes; diagnostics show per-chunk counts. Re-score with
`benchmarks/scripts/score_chapters.py` on the two publisher-chapter shows to confirm
the String/permissive change did not lower F1 (baseline 0.39 @30 s, 0.54 @60 s).

## 2. Other issues

| # | Pri | Issue | Evidence | Fix |
|---|---|---|---|---|
| 2.1 | P1 | Unsubscribe leaks audio and risks a crash | `ShowDetailView.swift:59-67` deletes the podcast (cascade) without cancelling pipeline, chapter, or download work, stopping the player on an affected episode, or deleting files. No code sweeps orphans in `Documents/audio`. The player, `Pipeline.episodesByGUID`, and chapter tasks can keep using deleted models. No confirmation. | `unsubscribe(_:)` in a repository: cancel work, stop player if current, delete audio, then delete and save. Confirmation dialog. Launch-time orphan sweep of `Documents/audio` against `localFileName`. Test: unsubscribe mid-preparation neither crashes nor leaves files. |
| 2.2 | P1 | New ad model unmeasured on iPhone | Bundle adds a 209 MiB FP16 BERT-base encoder (218,579,328-byte `weight.bin`) run CPU-only. `PRODUCTION-MODEL.md` has Mac timings only; no iPhone latency, memory, or background/jetsam data. | Device benchmark (`benchmarks/devicebench` or a hosted test): 30/60/120-min episodes, foreground and BGProcessing, peak memory. Evaluate `.cpuAndNeuralEngine`, including in background; keep CPU-only as fallback. |
| 2.3 | P1 | Ad-stage ETA is stale | `Estimates.analysisSecondsPerAudioHour = 1.5` derives from the v3 model's 0.862 s/h; v6 takes 7.34 s for 5,240 rows on Mac CPU. | Re-derive from 2.2. |
| 2.4 | P2 | Played-episode cleanup deletes user ad corrections | `Automation.swift:111` deletes every `AdSegment`, including `.user` segments and `.notAnAd` overrides, while Settings says "Your ad corrections are kept"; it also leaves stale analysis/chapter provenance. | Keep user segments/overrides (or rebuild from `Annotation`s on re-prepare); clear provenance through `EpisodeRepository`. |
| 2.5 | P2 | Queue swipe-delete bypasses automation | `QueueView.swift:26-35` edits fields directly and does not cancel a queue-initiated preparation. | Route through `EpisodeAutomation.removeFromQueue`; decide explicitly whether removal cancels. |
| 2.6 | P3 | Stale copy/docs | `PodcastSettingsView.swift:65` says "end of your queue" (default is top). `README.md:79` says "No new training or deployment is included yet" (a model shipped 2026-09-13). | Fix text. |
| 2.7 | P3 | Dead code | `AdFusion.swift` (only `AdFusionTests` uses it; fusion lives in `AdDetectionCore`), `Services.swift` (empty stub), `PipelineAdmission` typealias. | Delete, with `AdFusionTests`. |
| 2.8 | P3 | `.env` is tracked | Placeholder App Store Connect values. | Rename to `.env.example`, gitignore `.env`. |
| 2.9 | P3 | Feed date parsing allocates per item | `RSSFeedParser.date` builds new formatters for every item and format. | Static formatters. |

## 3. Out of scope

- `FEEDBACK.md` large projects (UI overhaul to the mock, Watch app, Smart
  Speed/Voice Boost) are unstarted features; each needs its own plan.
- The frozen lexical parser and English-only detection get no new tests or scope.

## Order

1. Chapters 1.1 and 1.3 (restores function; smallest shippable fix).
2. Chapters 1.2 and 1.4 (reliability, visibility).
3. 2.1 (crash/data leak).
4. 1.5 (publisher chapters).
5. 2.2, then 2.3.
6. P2/P3 cleanups.

Run `scripts/verify.sh fast` and `simulator` after each step; steps 1, 2 and 5 also
need the device runs above.

## Implementation status (2026-09-13)

Everything above is implemented and uncommitted in the working tree. Device work is
not: see "Still open".

**Chapters.**
- 1.1: `Chapters.swift`. One deviation from the plan, driven by measurement: plain
  text alone was unreliable. On ranks 51 and 66 it often listed consecutive lines
  as topics (up to 36 in one chunk), and even the best of three prompt variants
  still did so in some chunks. Generation is therefore a hybrid:
  - structured output first, capped at six topics, as before;
  - one plain-text retry under permissive guardrails, only for a chunk the
    guardrails refuse;
  - the retry's answer is accepted only if it is restrained: at most four
    entries, none within four lines of another, at most three kept.
  Any other failure skips just that chunk.
- 1.2: `ChapterWorker.swift`, wired from `Pipeline`, `RootView` (pause on
  background, resume and backfill on activation), and the transcript, player, and
  episode screens.
- 1.3: generator version 2 in the attempt key. Re-detection re-applies ad
  exclusions from `chapterLedgerJSON` with no model call.
- 1.4: `ChapterStatusView.swift` (progress, reasons, retry), provisional chapters
  in the transcript, scrubber ticks, previous/next-chapter buttons, and Now
  Playing chapter number/count.
- 1.5: `PublisherChapters.swift`, `podcast:chapters`/PSC parsing in
  `RSSFeedParser`, and embedded chapters via AVFoundation.

**Other issues.**
- 2.1: `EpisodeRepository.unsubscribe`, `Pipeline.forget`, deletion guards in
  the pipeline and both continued-processing handlers, the confirmation dialog,
  and a launch-time `DownloadStore.sweepOrphanedAudio`.
- 2.2: a Developer toggle runs the ad model on the Neural Engine, falling back
  to CPU-only. `AdModelDeviceBenchmarkTests` measures both on a device.
- 2.3: the ad-stage ETA is now learned per device (`Estimates.recordAnalysis`),
  seeded at 5 s per audio hour.
- 2.4–2.9: done. 2.7 removed `AdFusion.swift`, `Services.swift`, and the
  `PipelineAdmission` alias. `AdFusionTests` became `AdSegmentBehaviorTests`
  without the fusion cases.

**Verification.**
- Build: no errors or warnings.
- Simulator: 222 tests, 2 skipped (device-only benchmark, V3-only parity),
  0 failures. The new chapter, publisher, and unsubscribe tests passed 10 of 10
  repeated runs.
- `scripts/verify.sh fast`: green.
- `docs/diagnostics.md` event catalog regenerated from source.

Mac-side chapter re-score on the two shows with publisher chapters (25 starts;
`benchmarks/analyze --mode chapters-text`, `score_chapters.py`). "+app" adds the
app's reducer (two-minute minimum, chapter at t=0), without ad exclusion because
the corpus has no ad labels.

| Pass | Predicted | F1@15 s | F1@30 s | F1@60 s |
|---|---:|---:|---:|---:|
| Old structured pass | 31 | 0.214 | 0.393 | 0.536 |
| Old structured pass + app reducer | 19 | 0.091 | 0.227 | 0.409 |
| Shipping hybrid | 36 | 0.164 | 0.393 | 0.557 |
| Shipping hybrid + app reducer | 24 | 0.122 | 0.286 | 0.531 |

The hybrid holds F1 at 30 s and raises it at 60 s. It answered all 27 chunks: two
refused chunks were recovered, where the old pass lost one to the guardrail. The
app's two-minute minimum costs F1 against publisher chapters, some of which are
shorter than that. That trade-off predates this work and is left for a product
decision. Two episodes is a small sample.

**Still open (needs the physical iPhone).**
- Device acceptance runs: the five captured episodes plus two with publisher
  chapters, including backgrounding mid-run.
- The 2.2 measurements (`AdModelDeviceBenchmarkTests` on device), then a
  decision on the Neural Engine default.
- The ETA seed is replaced automatically as the device completes passes.
