# App performance audit

September 20, 2026. Follow-up to the scrolling and watchdog fixes.

## Changes

| Area | Finding and correction |
| --- | --- |
| Playback persistence | Every checkpoint rebuilt the episode's prepared wire payload, including its transcript, chapter ledger, and child records. Playback-only transactions now reuse the durable projection and update progress/queue state. Unrelated pending edits are saved first; unseeded episodes use the full path. |
| Sync journal | Membership, queue, and field updates repeatedly decoded the same large baseline during one save. A save-scoped cache decodes it once and is discarded after the save/rollback. Full episode projection also avoids encoding child arrays that it immediately discarded or encoded a second time. |
| Database queries | Added indexes for episode identity, dates, queue timestamps, preparation state/date, podcast identity, journal entity/field, alias lookups, and canonical links. This uses SwiftData's [index macro](https://developer.apple.com/documentation/swiftdata/index(_:)-74ia2). A frozen unindexed journal fixture verifies an on-disk upgrade, record preservation, and SQLite index use. |
| Chapter scheduling and progress | Scheduler planning decoded all chapter candidates for every readiness check. It now reads a small provenance/cursor summary, cached by episode and exact ledger bytes. The cache is limited to 200 entries/16 MiB of input cost. Paused progress shares it; changed, malformed, and removed ledgers invalidate it. |
| Preparation workers | Chapter transcript decoding, chunk planning, and ledger decoding move to a detached worker with stale-result/cancellation checks. Stored-transcript reuse and ad redetection decode off the main actor as well. |
| Transcript screen | Search previously filtered the full document again during body updates, including playhead changes. Search is now debounced and computed off the main actor; cancelled results cannot replace newer results. Document tasks also reject cancelled results and include the transcript revision in their identity. |
| Show pages | Replaced relationship-array sorting and count-only refresh detection with a database-sorted query. Same-count replacements and changed publication dates now update the list too. |
| Widgets | Readiness is calculated once per queued episode. Ad counts use the counting accessor instead of allocating and sorting ad arrays. |
| Apple Watch | Reconciliation only checks readiness/files for selected episodes eligible to send. Empty reconciliation no longer performs a library save. |
| CarPlay | Its five-second refresh fetched the entire library for both queue and downloads. Queries now select candidates in the database; show lists fetch only the system's display limit in date order. |
| Sync maintenance | Audio preparation queries only downloaded episodes. Repeated notifications for unchanged shared preferences avoid database fingerprint lookups after the first successful check. |

These changes retain library contents and wire formats. Indexes are additive;
there is no reset or destructive data conversion. The native test harness now
requires macOS 15 or later to compile SwiftData's index declarations.

## Audit coverage

Reviewed startup/store opening and identity migration; feed refresh; Latest,
Library, show, Up Next, player and transcript screens; artwork loading and
cache bounds; playback and persistence; preparation admission, transcription,
ad detection and chapters; Watch, widgets and CarPlay; journal and transport
maintenance; archive transfer and diagnostic capture.

Existing protections retained: artwork decoding/network work runs away from
the main actor, ad detection uses detached immutable inputs, progress writes
are throttled, current-line lookup uses binary search, diagnostics has an
opt-in gate, and large sync bootstrap yields between entities. Archive
snapshot/import remains an explicit transaction boundary; archive encryption,
compression, hashing and transport file work already have worker boundaries.
The audit did not change merge causality or disable sync/preparation to make
measurements look better.

## Evidence

- All 45 native SwiftData/transfer/sync tests passed. The separate SQLite
  query-plan test also passed after adding its physical-index assertion.
- With a 512 KB prepared transcript, ten full-path playback saves took
  127 ms and ten scoped checkpoints took 68 ms on the host. The test verifies
  unchanged prepared registers, identical full/scoped progress encoding,
  preservation of pending artifact edits, and completion/queue removal.
- The large-feed regression retained bounded bootstrap responsiveness:
  approximately 69 ms longest main-actor pause in the host run, 1.10 seconds
  for initial import and 0.32 seconds for unchanged feed refresh.
- Initial simulator run: 322 tests, two expected skips, no failures. A
  10,000-candidate fixture completed 1,000 chapter planning reads in 16 ms;
  the prepared playback fixture took 133 ms through the full path and 83 ms
  through scoped checkpoints. Final premerge results are recorded below.

These are CPU, persistence and behavior measurements, not physical-phone
frame-rate or energy measurements. Final device qualification should record
Animation Hitches/Time Profiler while scrolling each screen during playback,
preparation and sync, including a cold launch with a large real library and a
warm/thermally constrained device. This is the remaining validation gap, not
an assertion that every possible device stall has been eliminated.

## Final verification

The final premerge receipt is
`/private/tmp/listenarc-performance-audit-premerge/receipt.json`.
Diff validation, fast tests (including native storage/sync), SDK build, corpus
audit and simulator all passed on stable app inputs. The final simulator run
completed 322 tests with two expected skips and no failures. It measured
14 ms for 1,000 cached chapter-planning reads and 138 ms versus 87 ms for ten
full/scoped prepared-episode checkpoints.

Verified app source hash: `0e80aaa67110`.

## Release

Implementation commit `e674f77` was pushed to `main`. The release script
successfully archived and uploaded version 1.0 build `103.243313318`, source
`0e80aaa67110`, and assigned it to the existing external TestFlight group
`<external beta group>`. External availability remains subject
to Apple's beta review. Release log: `/private/tmp/listenarc-release-e674f77.log`.

## Follow-up: bundled ModernBERT model (September 26, 2026)

Scope: everything changed in the app since the audit above, which is the ad
model path (bundled timed ModernBERT release, store, Core ML adapter,
detection pipeline). Other areas are unchanged since that audit.

| Area | Finding and correction |
| --- | --- |
| Model hashing memory | Content hashing streamed 1 MB chunks but never drained their autorelease pool, so each validation kept the whole 598 MB model resident. One install reached a 5.27 GB footprint (the TestFlight crash). Each chunk now drains its own pool: install, load and a 1-hour detection peak at 54 MB. Fixed in `56c65cf`. |
| Repeated validation | Every detection and every Settings availability check re-hashed the installed model (release recovery ran before the adapter cache) and the bundled-install check hashed both copies again: 0.94 s per call on the simulator, more on device. The cached, unchanged release is now reused first, and the bundled check compares the small manifest/approval files. Integrity is still fully verified on each process's first selection. Now 0.001 s per call. |
| Core ML compilation | Each adapter compiled the 600 MB package into a new temporary directory, three times during the first install and again every launch. One compiled model per package hash and OS build is kept in Caches. First install 13.0 s → 6.3 s; first detection after relaunch 4.7 s → 1.2 s. |

| Transfer/sync mapping (correctness, found by the full suite) | `Episode.transcriptAssetDuration`, added for timed ad detection, was not in the portable transfer record, so the existing "every stored attribute is mapped" test failed and library transfers dropped it. It now travels in `PortableEpisode` and with the transcript's prepared sync keys; older archives decode it as absent. |

Reviewed and kept:

- **Inference compute units** (revised after a TestFlight report that
  detection appeared to stop): the background model stays CPU-only (iOS
  forbids background GPU work; FP32 cannot use the Neural Engine). In the
  foreground each window now runs on the GPU, loaded on demand and released
  after the episode, falling back to the CPU if the GPU refuses. Native macOS
  Core ML: 0.95 s (CPU) vs 0.25 s (GPU) per window, max logit difference
  6e-5. The first detection after install also shows "Preparing ad model"
  instead of a frozen bar, and diagnostics record model setup and inference
  seconds.
- **Per-window input/output boxing** in the adapter (a few milliseconds per
  multi-second window): not worth the risk of change.
- **Dormant NextGen audio-model code**: never selected at runtime, so no cost.
- **Pipeline changes**: inference stays off the main actor; the main-actor
  interval conversion is linear in words and small.

Verification: full simulator suite 393 tests (383 passed, 10 expected skips,
no failures); native transfer/sync/storage 45 + 3 tests and shared 26 tests
passed; LibraryTransferCore and AdDetectionCore package tests passed.

Evidence: the opt-in simulator test `ModernBERTBundledReleaseMemoryTests`
(`LISTENARC_BUNDLED_MODEL_MEMORY=1`) installs the real bundled release,
records footprint, and times repeated and post-relaunch selection. These are
simulator measurements; on-device latency, memory and energy for the model
remain unmeasured.
