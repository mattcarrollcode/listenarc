# Codebase simplification and reliability plan

Date: 2026-09-04
Reviewed revision: `cb86302` (working tree clean at the start of the review).
Status: archived; implemented in `c4ebe67`. See the adjacent implementation record for verification limits. Background device failures need evidence from the follow-up plan `../APP-DIAGNOSTIC-LOGGING.md` before choosing fixes.

## 1. Assessment and scope

ListenArc has useful foundations: pure admission and detection logic, resumable transcription checkpoints, a shared main SwiftData context, explicit model adapters, transcript snapshots built outside the UI thread, and substantial regression coverage. Preserve these. The highest-value work is to make failures truthful and consolidate ownership of state before adding more features.

The review covered the iOS app, model training/export/release code, benchmark runners and fixtures, shell build/release tooling, static website, tests, and existing plans. Findings below come from source and call-path inspection plus the checks in section 2. This is not a claim that every platform-dependent path was executed or every model artifact was independently validated.

The principal maintenance concentrations are:

| Area | Current shape | Recommended direction |
| --- | --- | --- |
| Processing/background work | `Pipeline.swift` is 1,031 lines; `BackgroundWork.swift` is 1,476. Job admission, continuations, OS task lifetimes, downloads, recovery, persistence, and presentation state overlap. | Keep one processing coordinator; extract transport, scheduling adapters, durable transitions, and progress presentation. |
| Detection | `AdEngine.swift` is 1,096 lines, alongside lexical rules, policy, model inference, calibration, and Python/Swift benchmark variants. | Package the current pure production engine and preserve explicit historical baselines. |
| Playback | `Player.swift` is 724 lines and owns transport, session configuration, queue navigation, persistence, remote commands, artwork, and skipping. | Separate platform transport from queue/completion policy and metadata publishing. |
| Python/model tooling | V1–V4 orchestration and release implementations coexist; `v3_corpus.py` is 2,147 lines and `v3_evaluate.py` 1,269. | Extract common infrastructure incrementally while retaining version-specific scientific contracts. |
| Benchmark tooling | `matrix/run_matrix.py` is 1,308 lines; several scripts compile overlapping Swift source lists. | Shared engine executable and reusable manifest, execution, scoring, and report modules. |
| Repository entry points | No root README or checked-in CI workflow; useful documentation is scattered and some active paths point into moved plans. | One contributor entry point and one repeatable verification command. |

Do not begin with a rewrite, a new application framework, or a generic workflow engine. Add boundaries only where they clarify ownership or enable meaningful tests.

## 2. Verification baseline

Executed using the existing `ad-detection-model/.venv`, without installing dependencies or retraining models:

| Check | Result |
| --- | --- |
| From `ad-detection-model`: `.venv/bin/python -m pytest -q` | **110 passed, 1 failed**. V4 clean-room test cannot find its curated source list. |
| `ad-detection-model/.venv/bin/python -m pytest benchmarks/matrix/test_matrix.py -q` | **8 passed**. |
| `ad-detection-model/.venv/bin/python -m pytest benchmarks/scripts/test_benchmarks.py -q` | **20 passed**. |
| `ad-detection-model/.venv/bin/python -m pytest benchmarks/scripts/test_replay_ad_engine.py benchmarks/scripts/test_ad_engine_w7.py -q` | **13 passed**. |
| `bash -n scripts/release.sh scripts/build-number.sh` and `zsh -n scripts/install_listenarc.sh` | Passed syntax checks; these do not validate behavior. |
| Xcode discovery | Xcode 26.6 is installed. Initial sandboxed simulator discovery failed; a permitted discovery found the iOS 26.5 runtime and no booted simulator. |

Total executed Python tests: **151 passed, 1 failed**. The audit did not run the hosted iOS suite, actual audio playback/transcription, Core ML parity, the full inference matrix, archive/export/upload, or browser interaction tests. Establish those baselines during implementation before changing their respective subsystems. Existing benchmark results are historical evidence, not newly reproduced measurements.

## 3. Confirmed bugs and gaps to fix first

Priority meanings: **P1** = reliability, data integrity, or broken supported workflow; **P2** = correctness or resilience under narrower conditions; **P3** = maintainability and presentation. “Confirmed” below means directly demonstrated by a test or source path, not necessarily reproduced on an iPhone.

### B1 — V4's curated input moved, breaking validation and training (P1)

Evidence: `ad-detection-model/configs/minilm-v4.yaml:9` points to `../plans/manual-youtube-video-training-set`; the file is now `docs/plans/archive/manual-youtube-video-training-set`. `v4_train.verify_clean_room` reads the missing path. `tests/test_v4_train.py::test_clean_room_manifest_matches_every_unique_curated_video` fails with `FileNotFoundError`. `v4_corpus.py` also defaults to the old path.

Plan:

- Repair both the configuration and CLI default, with clear missing-input diagnostics.
- Move active dataset inputs out of the planning hierarchy into an authoritative data location in a separate, explicit provenance-preserving change. Update references consistently; retain the original bytes and hashes.
- Fix README/Makefile references to archived plans and document the active workflow.

Acceptance: the existing failing test passes; the frozen 66-video membership and recorded source hash remain unchanged; corpus validation works from its documented working directory. Do not regenerate labels or relax clean-room checks to obtain a green test.

### B2 — Download success does not validate the HTTP response (P1)

Evidence: `app/ListenArc/Sources/BackgroundWork.swift:267`, `BackgroundDownloader.urlSession(_:downloadTask:didFinishDownloadingTo:)`, moves any downloaded body into the audio directory and completes successfully. It never checks `HTTPURLResponse.statusCode`; a downloaded 404/500 body can be persisted as audio. The existing-file shortcut in `download` then reuses that file on subsequent attempts.

Plan:

- Validate successful response status and nonempty payload before committing the file. Define handling for partial responses and interrupted downloads explicitly.
- Use media validation where necessary; do not require an `audio/*` MIME type exclusively because podcast hosts can return generic binary content types.
- Stage and atomically replace validated audio; preserve an existing valid file if replacement fails.
- Classify transport, HTTP, invalid-media, and disk failures so retries can actually recover. Quarantine/remove a known-invalid cached payload and clear its durable reference consistently.

Acceptance: fixtures for valid audio, 404 HTML, 500, empty body, generic content type, interrupted delivery, disk failure, and retry after invalid cache. No invalid response becomes `localFileName` or prevents a later valid download.

### B3 — Release tooling masks archive/export failures (P1)

Evidence: `scripts/release.sh:98` and `:154` pipe `xcodebuild` into filtered output with `|| true`. This defeats `pipefail`. Export/upload failure still reaches the unconditional “Uploaded” or “Exported” message. Archive validation checks directory existence rather than the command result.

Plan:

- Preserve the actual `xcodebuild` exit code while retaining complete logs and readable console output.
- Fail before export if archive fails; fail before success messaging if export/upload fails. Verify expected local output for `--no-upload`.
- Use per-run output directories so a failed invocation cannot be mistaken for a previous successful result.
- Add shell behavior tests using stub commands; no real signing credentials or uploads are needed.

Acceptance: simulated archive and export failures return nonzero and never print success; successful output with no lines matching the console filter is still successful.

### B4 — Upload cleanliness check excludes untracked app inputs (P1)

Evidence: `scripts/build-number.sh` includes untracked files under `app/ListenArc` in its source digest. `scripts/release.sh:73` uses `git diff --quiet HEAD`, which does not detect untracked files. XcodeGen includes the app source directory. An untracked Swift/resource file can therefore be uploaded while the release claims a clean committed source.

Plan: derive release eligibility and source identity from the same explicit input set. Reject relevant untracked, staged, and unstaged inputs on the upload path; keep local dirty builds available. Always regenerate the project before installation: `scripts/install_listenarc.sh` currently regenerates only when the project directory is absent, so added files or project-spec changes can be omitted by an existing generated project.

Acceptance: temporary-repository tests cover a new Swift file, new resource, modified source, deleted source, and unrelated plan edit; the generated project includes new build inputs. Keep full source identity separate from upload ordering, and document/enforce the assumed release branch/history policy instead of relying on commit count across arbitrary branches.

### B5 — Episode identity is global raw GUID, causing cross-feed collisions (P1)

Evidence: `Models.swift:150` makes `Episode.guid` globally unique. `Feeds/AddPodcast.swift:37` looks up every item by raw GUID across the whole library and skips any match. Two subscribed feeds using the same identifier cause the second feed's episode to disappear. The same raw GUID keys jobs, downloads, queue exclusions, notifications, and background recovery.

Plan:

- Introduce a durable internal episode ID, with feed-scoped publisher identity used for deduplication. Preserve raw GUID for interoperability.
- Migrate existing rows without recreating their relationships. Choose a feed identity stable across feed-URL changes.
- Update job/task identifiers and filenames through an explicit compatibility bridge for existing audio and in-flight background tasks. Do not simply change the filename hash input.
- Batch existing episode lookup during refresh; eliminate the per-item database fetch.

Acceptance: two feeds with GUID `episode-1` retain distinct rows, files, jobs, queue entries, and annotations; repeated import of either feed remains idempotent. A pre-migration store, existing audio, and a legacy background callback recover correctly. Retain old-ID mappings until outstanding legacy transfers are reconciled.

### B6 — Refresh inserts new items but never updates existing episode metadata (P2)

Evidence: `Feeds/AddPodcast.swift` immediately skips existing GUIDs and does not update the podcast's title, author, or summary. Publisher title/description corrections and replacement enclosure URLs are ignored indefinitely.

Plan: make feed merge an explicit upsert with field ownership. Refresh publisher metadata while preserving play position, queue state, annotations, overrides, and user settings. If an enclosure changes, define whether the downloaded asset remains authoritative or needs replacement; never silently pair an old transcript with different audio. Preserve asset-derived duration once available.

Acceptance: feed fixtures exercise corrected metadata, changed enclosure, duplicate entries, repeated refresh, and measured duration preservation.

### B7 — Failed persistence can still produce successful workflow results (P1)

Evidence: `Persistence.save` returns `Bool`, but `addPodcast` ignores it and returns a podcast; `FeedRefresh.refresh` returns `true` after unchecked saves. `Pipeline.finishDetection` marks ready, clears intent/failure history, ignores save failure, and publishes analysis completion.

Plan:

- Make critical writes throwing or return an explicit result that callers must handle. Keep best-effort logging for genuinely optional writes.
- Treat durable checkpoint/result commits as workflow boundaries: no fulfilled intent, success report, or follow-on automation until the required save succeeds.
- Design recovery for failed saves without rolling back unrelated UI edits in the shared context. Group each operation's mutations deliberately; introduce a repository boundary before broad context changes.
- Surface actionable failure states and preserve enough intent to retry after storage recovers.

Acceptance: injected save failures in subscription import, transcript checkpoint, detection completion, and download reconciliation produce failure/retry states; reopen the store and verify no falsely completed work or lost prior user changes.

### B8 — Missing engine policy is reported as successful analysis (P1)

Evidence: in `Pipeline.detectAndPersist`, if `loadDetectionPolicy` returns nil after both imported and bundled policies fail, execution calls `finishDetection` and returns before lexical detection. The episode becomes ready without that pass having run.

Plan: retain the existing fallback from malformed imported policy to bundled policy. When neither policy is usable, either surface an explicit analysis failure or run a separately defined lexical-only fallback with truthful provenance. Do not mark the full analysis successful. Add a build resource check for policy presence and decoding.

Acceptance: absent and malformed imported/bundled combinations are tested; model absence still permits the existing lexical path; a failed policy load never silently turns into “no ads found.”

### B9 — OPML cleanup deletes beyond the claimed Inbox scope (P1)

Evidence: `OPML.swift:104` deletes any successfully read URL whose string path starts with the Documents path, although its comment describes cleanup of `Documents/Inbox` copies. This also covers unrelated documents and is not a path-component containment check.

Plan: separate reading an external document from disposing of an app-owned import copy. Delete only a verified file within the actual Inbox directory using normalized path-component containment and an explicit symlink policy.

Acceptance: an Inbox copy is cleaned up; a document elsewhere in Documents, an external security-scoped file, and a similarly prefixed sibling path remain intact. File read failure must not delete the input.

### B10 — Annotation export can return an old file after a failed write (P2)

Evidence: `Export/AnnotationExport.swift:65` suppresses write failure and returns the fixed export URL whenever a file already exists. A stale export can be shared as the new one. The transcript overlap predicate at `:52` also excludes a segment that completely contains an excerpt window.

Plan: use typed Codable export records and a throwing atomic write to a unique export URL; surface serialization failures rather than silently skipping episodes. Use interval intersection for excerpts. Add persisted detection-run provenance (model/config/policy/build/asset identity); exporting the current detector version alone does not identify the run that produced stored predictions. Distinguish untouched predictions from explicit user confirmation in a versioned schema.

Acceptance: write failure never returns stale contents; enclosing transcript segments are included; malformed/nonfinite values yield explicit errors; old-schema consumers have a documented migration path.

### B11 — Chapter availability failure persists for the process lifetime (P2)

Evidence: `Chapters.swift:19` caches the result of a generation probe, including any thrown failure, with no invalidation or expiry. A transient failure prevents future chapter attempts until restart.

Plan: distinguish permanent unsupported status from temporary unavailability, expire/retry negative results, and coalesce concurrent probes. Add a generation token to `Pipeline.generateChaptersIfNeeded`: after its asynchronous generation returns, verify the episode still exists and its transcript/ad revision matches the inputs before saving. The missing post-await check is a stale-write risk requiring an interleaving test.

Acceptance: a temporary failure followed by recovery works without relaunch; cancellation, deletion, redetection, or retranscription during generation cannot persist chapters for obsolete inputs.

### B12 — Website reveal animation hides content when JavaScript fails (P2)

Evidence: `brand/website/styles.css:206` defaults `.reveal` to `opacity: 0`; only `script.js` adds visibility. The IntersectionObserver fallback runs only if JavaScript itself runs. Most page content remains invisible when the script fails or is disabled, except under reduced-motion styling.

Plan: make content visible by default and enable initial hiding only after animation enhancement initializes. Keep reduced-motion behavior. Validate mobile navigation keyboard focus, Escape/close behavior, focus visibility, and narrow layouts. Keep the static site static; no framework migration is justified by this issue.

Acceptance: essential content and links work with JavaScript disabled or blocked; navigation works by keyboard; reduced-motion users receive no reveal transitions. Browser behavior was not exercised during this audit.

## 4. Structural changes after the initial fixes

### R1 — Make processing state and ownership explicit

Extract incrementally from `Pipeline.swift`, `BackgroundWork.swift`, `Progress.swift`, and `Automation.swift`:

- **Preparation coordinator:** owns admission, per-episode job identity, cancellation, and transcription capacity. Build on `PipelineAdmission` rather than replacing working queue logic.
- **Stage runner:** downloads, transcribes, and detects using small service interfaces; accepts immutable inputs and emits typed results/checkpoints.
- **Episode repository:** commits durable results and handles save errors. SwiftData models stay isolated to their owning actor/context.
- **Background adapters:** own BGTask registration, OS task completion, expiration, and continued-processing slots. They request work from the coordinator rather than reimplementing readiness/retry rules.
- **Progress presenter:** derives idle/ready/paused state from durable artifacts and overlays live stage progress. Keep the existing throttling and terminal cleanup.
- **Download store:** owns validated files, staging, replacement, reconciliation, and task-to-episode mapping.

Model artifact readiness separately from the current operation: audio availability, transcript completeness/revision, analysis result/revision, optional chapter status, and durable preparation intent. A single `processingRaw` cannot fully express those facts. Preserve shipped enum raw values and use additive, tested migrations; do not add several independent booleans with no invariant owner.

Use a job generation ID to reject delayed callbacks from a superseded run. Define continuation ownership and exactly-once completion. Preserve downloads that intentionally outlive a foreground task. Test cancellation before admission, while waiting for transcription, during a checkpoint, and during background expiration, including a replacement job for the same episode.

Finish when foreground preparation, automatic queue preparation, background delivery, and recovery share the same eligibility/transition decisions; scheduler adapters contain no detector logic; readiness does not regress merely because in-memory progress disappeared.

### R2 — Extract a shared pure detection module

Start with `AdDetector`, `AdRules`, `AdEngine`, `AdEnginePolicy`, shared transcript/block types, and applicable pure fusion/tokenization helpers. Keep Core ML loading and SwiftData out of the module. Prefer a small local Swift package consumed by the app and a replay executable.

Within the engine, separate signal extraction, candidates, rule rejection, model-run decoding, fusion/boundary operations, and diagnostics only where inputs/outputs form useful testable units. Preserve one production entry point and typed rejection reasons.

Replace repeated source-path lists and compatibility shims in `v3_engine_bridge.py`, `benchmarks/scripts/run_ad_engine_w7.py`, and the matrix runner with the shared executable. Continue hashing all code and resources that determine output. Historical V1/V2/V3 parser snapshots remain frozen comparison inputs; do not redirect every historical baseline to today's implementation.

Acceptance: replay the same archived input probabilities and transcript fixtures before/after and compare blocks, provenance, and rejection reasons. Keep tokenizer/windowing/calibration parity tests and content-preservation gates. A package extraction must not change the operating point, activate a different model, or silently rebaseline expected results.

### R3 — Split playback responsibilities and test real transport failures

Separate AVPlayer/audio-session ownership, queue/completion policy, skip decisions, position persistence, and Now Playing/remote-command publishing. Reuse existing generation guards and pure skip helpers.

`PlayerService.play()` sets `isPlaying` immediately after requesting playback; the inspected file has no item-status/time-control or failed-to-play observer and no route-change handler. Validate stalled/failed playback and headphone removal on device, then make UI state follow actual transport state and provide recoverable errors. Avoid treating buffering as an intentional pause. This is a coverage/behavior gap, not a reproduced device failure in this review.

Acceptance: load failure, buffering/recovery, interruption, route change, seek while paused, end-of-item, queue advance, and stale callbacks after switching episodes have deterministic tests plus a compact device checklist. Preserve undoable skipping and measured asset duration as the timestamp authority.

### R4 — Consolidate feed/network boundaries and UI state

Split iTunes discovery, feed retrieval, RSS parsing, and feed merge out of `Services.swift`. Search/lookup currently discard HTTP response metadata and parse errors into empty lists; give unavailable service, malformed response, and valid empty result distinct outcomes.

Use a structured bounded task group for refresh work instead of manually managed unstructured task batches, with cancellation tests. Add fixtures for real parser edge cases before expanding compatibility: nested text, CDATA, dates/durations, relative/invalid URLs, and duplicate feed items. Preserve conditional requests and support for legitimate HTTP feeds; network-policy changes require publisher compatibility evidence.

Move shared preferences and formatting out of `RootView.swift` and `ListenArcApp.swift` into focused files. Consolidate common episode actions/status presentation where it prevents behavior divergence. Keep view-specific rendering local; do not introduce a generic view-model class for every screen. Preserve off-main transcript snapshots and binary-search lookup.

Add explicit transcript-language input or podcast preference: transcription currently selects device locale with English fallback, not the episode language, while lexical/model behavior is largely English-oriented. Define supported-language behavior and test device/podcast language mismatch before promising multilingual ad detection.

### R5 — Reduce Python duplication without changing research semantics

Extract common path resolution, schema validation, atomic JSON/provenance writing, artifact inspection, inference I/O, and reporting first. `v3_release._tree_sha256` and `v4_runtime.tree_sha256` use different digest encodings: retain versioned algorithms for old receipts rather than changing existing hashes during cleanup.

Split `v3_corpus.py` into acquisition/cache, normalization, validation, and manifest assembly; split `v3_evaluate.py` into validation, metrics/gates, receipt handling, and CLI. Split matrix orchestration into input validation, execution/cache, scoring, and report generation. Keep CLIs as thin compatibility entry points.

Make version differences explicit configuration/contracts only after behavior is characterized. V4's all-training curated corpus is intentionally different from V3's frozen partitions and one-shot evaluation; do not merge those workflows by erasing their guardrails. Separate engineering readiness, measured parity, and held-out quality in every report.

Use `uv.lock` with a documented locked environment. Move pytest and other development-only dependencies to an appropriate group; consider optional training/export dependencies only if that measurably simplifies lightweight validation. Add small hermetic fixture tests alongside corpus-dependent integration checks so local caches are not an invisible prerequisite.

Acceptance: existing commands remain compatible, fixture outputs and historical receipts remain stable, and a fresh clone has documented data prerequisites. Do not rerun a one-shot final evaluation merely to verify a refactor; replay stored evidence or synthetic fixtures without consuming a new receipt.

### R6 — Make model installation and provenance atomic

`AdModelStore` selects model, configuration, tokenizer, and policy through multiple paths and uses modification times for cache identity. Review installed-package completeness, vocabulary changes, and in-place weight edits; directory mtime alone is not a reliable content identity. These are risks to validate, not measured parity failures.

Define a release descriptor that binds model/config/tokenizer/policy hashes and schema versions. Validate and stage an entire release before switching the active reference; retain the previous working release for rollback. Persist the descriptor with each detection result. Honor the existing explicit experimental-model behavior; do not reintroduce quality gating as an incidental refactor.

Acceptance: incomplete imports, stale compiled caches, wrong vocabulary/config, and failed activation cannot mix releases or erase the last working one; historical detected episodes retain truthful provenance after model upgrades.

## 5. Test, documentation, and delivery improvements

- Add a root README with app generation/build/test commands, Python setup, repository map, active model workflow, required optional datasets, and device-only limitations.
- Add a verification script/task with separate fast logic, corpus integration, simulator, and device tiers. CI should run fast Python tests, shell behavior tests, pure Swift package tests, resource validation, and hosted app tests on an explicitly available runtime. Keep signing/upload and expensive inference out of ordinary CI.
- Preserve strong behavior tests and migrate vague historical names such as `AppAuditFixTests` toward subsystem names over time. Replace source-string assertions with observable behavior where practical; do not delete useful coverage just because it is old.
- Extend the existing checkpoint migration test in `BackgroundPreparationTests.swift` with on-disk SwiftData fixtures for episode identity and artifact-state migration before B5/R1 schema changes; fresh in-memory stores alone are insufficient.
- Preserve existing transcript/detection performance tests. Record comparable large-library launch/refresh, transcript opening, detector latency, and peak-memory baselines before optimization. Set budgets from measurements rather than arbitrary file-size targets.
- Add explicit low-disk/save-failure, missing/corrupt-resource, background expiration, and lifecycle interleaving tests at injectable boundaries.
- Inventory tracked releases, large binary assets, generated reports, and temporary probes. Document active versus historical artifacts. Archive redundant experiments only after recording their callers/provenance; do not delete release evidence, raw datasets, or rewrite Git history as cleanup.
- Stop tracking Python bytecode and ignore `__pycache__/` and `*.pyc` repository-wide. Running benchmark tests currently modifies a tracked `lexical_detector.cpython-312.pyc` and creates untracked caches, adding machine-specific noise to otherwise read-only verification.

## 6. Reconcile existing feedback and deferred product work

`docs/plans/FEEDBACK.md` is a backlog, not proof that each issue is still open:

- Excess preparation jobs already enter `PipelineAdmission`; transcription has a separate capacity queue. Validate queue ordering, displayed waiting state, cancellation, and promotion rather than implementing another queue.
- `Pipeline.forecast` already derives completed stages from durable data, and successful progress is discarded. Reproduce any remaining “downloaded only” report with a migrated/real store before changing presentation.
- `TranscriptView` already includes initial-position restoration and a chapter index. Validate both transcript modes, silence gaps, long episodes, reopen behavior, and accessibility before declaring the requests closed.
- UI redesign, an offline Watch app, silence trimming, and voice enhancement are separate product projects. Keep them out of the reliability refactor. The proposed episode identity, playback boundary, and explicit artifact state prepare for them without adding speculative sync or audio-processing frameworks now. Watch Wi-Fi-only transfer behavior needs its own platform feasibility work.

## 7. Implementation sequence and review boundaries

Each row should be one or several focused PRs with tests and a rollback path. Do not combine semantic detector changes with extraction work.

| Order | Deliverable | Dependencies | Exit criteria |
| --- | --- | --- | --- |
| 1 | Restore V4 paths and contributor verification entry point (B1) | None | 152 executed Python tests green with unchanged frozen data; documented baseline. |
| 2 | Release/install behavior fixes (B3, B4) | None | Stub-command failure tests pass; source inputs and generated project agree. |
| 3 | Download validation and OPML/export file safety (B2, B9, B10) | None | Bad responses and write failures cannot masquerade as successful durable files. |
| 4 | Required-save and detection-policy failure handling (B7, B8) | Characterized current transitions | Failure injection and store-reopen checks pass; successful existing flows preserved. |
| 5 | Feed identity migration and upsert (B5, B6) | Migration fixtures and durable write boundary | Old stores/audio/tasks migrate; cross-feed duplicates and metadata refresh pass. |
| 6 | Processing/background extraction (R1, B11) | Steps 3–5 | One state owner; cancellation, delayed callbacks, restart, and expiration suite green. |
| 7 | Pure engine package and common replay interface (R2) | Captured golden outputs | Output parity with unchanged policy/model and historical baselines. |
| 8 | Playback/network/UI consolidation (R3, R4) | Relevant injection seams and baselines | Transport/lifecycle tests and device validation; no transcript performance regression. |
| 9 | Python/tooling and release-bundle consolidation (R5, R6) | Step 7 for bridge replacement | Compatible CLIs, stable evidence, atomic activation, documented data dependencies. |
| 10 | Website enhancement fix and backlog/docs cleanup (B12) | None for website; final docs follow settled boundaries | No-JS/keyboard checks pass; active and deferred work clearly indexed. |

Small independent fixes may land earlier, but keep schema migration, processing ownership, and scientific reproducibility changes separately reviewable. A phase is complete only when its behavior checks pass and its documentation describes the resulting system.

## 8. Completion criteria

- All baseline tests pass and simulator/device validation results are recorded honestly.
- Downloads, persistence, import/export, analysis, and release tooling report success only after their required operation succeeds.
- Existing libraries migrate without losing subscriptions, playback position, annotations, user overrides, queued intent, or valid audio.
- Foreground and background preparation use the same durable rules and reject stale work.
- App and current benchmark replay share the production detection implementation while historical baselines remain reproducible.
- Contributors can identify active code, generate the app project, run appropriate checks, and understand model/data provenance from documented entry points.
- Product redesign and new platforms remain separately scoped; this work improves maintainability without changing detector quality policy by accident.
