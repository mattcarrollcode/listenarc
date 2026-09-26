# Repository review — September 20, 2026

Follow-up: [implementation and updated validation](../plans/archive/REPOSITORY-REVIEW-IMPLEMENTATION.md)
records the subsequent recovery, persistence, Watch, and verification work.
The assessment and counts below describe the earlier review snapshot.

## Assessment

The most valuable next work is to qualify migration on real devices and finish the shared-state persistence design before adding automatic synchronization. ListenArc already has useful separation between playback policy, preparation scheduling, detection, and persistence. A wholesale database replacement is not justified by this review. The remaining risks are concentrated at transaction boundaries, device lifecycle transitions, and the difference between local files and portable library state.

This review covered the working tree based on `9544dc3`, including the pending full-library transfer implementation. Existing transfer work and the unrelated development-space cleanup script were preserved. This is a repository-wide code and verification review, with detailed inspection of the critical paths below; it is not a certification of every binary, historical dataset, or device behavior.

## Issues fixed

| Priority | Finding and resulting behavior | Main files / evidence |
|---|---|---|
| High | **An import could overwrite the wrong episode.** Internal IDs and feed/GUID aliases could resolve to different local objects. Both preview and commit now reject conflicting matches. Duplicate local IDs produce an error instead of a dictionary trap. Updating a publisher GUID removes its old index entry, so another incoming episode cannot overwrite the same object again. | [Importer](../app/ListenArc/Sources/Transfer/LibraryTransferStore.swift), [regressions](../app/Tests/LibraryTransferTests.swift). The initial conflict tests reproduced nine failed assertions before the fix. |
| High | **Failed unsubscribe left a deletion pending.** An unrelated later save could commit it after the UI reported failure; diagnostic content was also erased before success. Deletion now establishes a rollback boundary, rolls back on save failure, and cancels work/erases files only after commit. Cancellation avoids reading or promoting forgotten models. | [Deletion transaction](../app/ListenArc/Sources/LibraryDeletion.swift), [failure-injection test](../app/Tests/LibraryDeletionTests.swift), [pipeline](../app/ListenArc/Sources/Pipeline.swift). Native test verifies the show, episode, chapters, and annotation survive a later save. |
| High | **Watch replacement could pair new audio with old metadata.** The audio was overwritten before the index write, whose errors were ignored. A full disk or interrupted write could leave old ad times describing new bytes. Replacement now uses a new filename and commits metadata before publishing success or removing the old audio. Failed deletion/corrections retain the previous state, and storage errors are visible. | [Watch storage](../app/Watch/WatchLibrary.swift), [storage tests](../app/Tests/WatchLibraryStorageTests.swift), [error presentation](../app/Watch/WatchViews.swift). Failure tests obstruct the index write and verify the previous bytes and metadata remain intact, without an acknowledgment. |
| High | **Delayed Watch ad corrections lacked an audio identity.** A queued correction for an earlier recording could reach a replacement copy of the same episode. Corrections now carry the analyzed asset identity, and the receiver requires an exact match before changing skip times. | [Shared transfer contract](../app/Shared/WatchTransfer.swift), [phone sender](../app/ListenArc/Sources/WatchSync.swift), [Watch receiver](../app/Watch/WatchSession.swift), [contract tests](../app/Tests/WatchSyncTests.swift). |
| High | **Transfer source changes were missing from build identity and release cleanliness.** Editing the new package could leave the source hash unchanged and evade the upload preflight. Both checks now include its manifest and production sources. | [Build identity](../scripts/build-number.sh), [release preflight](../scripts/release.sh), [release tests](../scripts/tests/test_release_scripts.py). These tests use isolated stub repositories; they do not upload builds. |
| Medium | **Redirected feeds resolved relative links against the old address.** Audio, artwork, and chapter links now use the final HTTP response URL. | [Feed service](../app/ListenArc/Sources/Feeds/FeedService.swift), [URLProtocol regression](../app/Tests/FeedRetrievalTests.swift). Actual service/parser sources execute in the native harness. |
| Medium | **Review IDs could become filesystem paths; duplicate IDs could disappear during indexing.** Quality records now reject path components and duplicate episode IDs, and review ingestion checks the full list before building a dictionary. Boolean audio durations are rejected as invalid numeric data. | [Record validation](../ad-detection-model/quality/schema.py), [review ingestion](../ad-detection-model/quality/review.py), [tests](../ad-detection-model/test_quality.py). |
| Medium | **Basic matrix artifact helpers imported a removed package.** Reading/writing receipts, hashing files, and rendering relative paths now use the standard library. Atomic writes preserve the previous receipt if serialization fails. | [Matrix I/O](../benchmarks/matrix/matrix_io.py), [tests](../benchmarks/matrix/test_matrix_helpers.py). This repairs the helpers; it does not restore the retired training pipeline or datasets. |
| Medium | **The normal fast check omitted important suites.** It now includes the transfer package, native storage tests, feed/Watch contracts, browser acquisition/review tests, and PCM cleanup tests. A new `sdk` tier builds the complete app and companions without needing a simulator runtime. | [Verification entry point](../scripts/verify.sh), [storage harness](../scripts/test-library-transfer-native.sh), [shared/Watch harness](../scripts/test-shared-native.sh). |
| Low | **Import completion scanned filenames repeatedly.** Adopted audio is now indexed in a set before reseeding playback handoff, avoiding an episode-by-download nested scan. README verification instructions and archived diagnostic links were also corrected. | [Transfer controller](../app/ListenArc/Sources/Transfer/LibraryTransferController.swift), [README](../README.md). No large-library speed claim is made. |

The Watch correction format is intentionally versioned. A new Watch build ignores legacy corrections without an audio identity; an older Watch build will not understand the new messages. Update both companions together to receive these corrections. Existing episode metadata remains readable.

## Review coverage

| Area | What was examined |
|---|---|
| iPhone app | Model identity/provenance, SwiftData writes and rollback, retention/deletion, downloads and orphan cleanup, playback handoff, preparation admission/cancellation, feed parsing/refresh, chapter sources, transfer capture/import, and their UI entry points. |
| Watch / shared / widgets | Audio adoption, durable index updates, deletion, ad corrections, playback wire bounds, selection/receipt handling, shared skip policy, and build inclusion. |
| Swift packages | Archive validation/encryption/chunk integrity, portable mappings, register semantics, detection/replay contracts, and native tests. |
| Model and collection tooling | Collector/browser contracts, review import and dataset identity, model packaging/evaluation gates, training-resume tests, and the current bundled model's qualification flags. |
| Benchmarks / scripts | Matrix artifacts and historical dependencies, cached-corpus audit, PCM cleanup checks, release identity/cleanliness, Watch bundle validation tests, diagnostics privacy/reader tests, and test discovery. |
| Website / design / documentation | Static navigation/fallback/accessibility tests, links and build/resource references, active plans and historical reports. No new visual approval or reannotation of historical fixtures is claimed. |

## Validation

Reproduce the main checks from the repository root:

```sh
scripts/verify.sh fast
scripts/verify.sh corpus
LISTENARC_DERIVED_DATA=/private/tmp/listenarc-review-derived scripts/verify.sh sdk
git diff --check
```

The fast suites cover:

| Suite | Passing checks |
|---|---:|
| Diagnostics reader/privacy Python tests | 16 |
| Collector, training, review, and quality Python tests | 104 |
| Release/Watch bundle, benchmark, replay, matrix, and cleanup pytest cases | 80 |
| Website Node tests | 4 |
| Browser acquisition/review Node tests | 13 |
| AdDetectionCore native tests | 10 |
| LibraryTransferCore native tests | 7 |
| SwiftData transfer/migration/deletion native tests | 16 |
| Feed, handoff, Watch contract/storage native tests | 15 |

Six historical pytest cases remain explicitly deselected because their old model/corpus dependencies were removed. The standalone corpus audit checked **101 cached exact-timed pairs with no errors**; this does not audit every weak browser capture or establish annotation quality.

The unsigned SDK build compiles the iPhone app, Watch app, phone widgets, Watch complications, and hosted iOS test target. The native harnesses compile actual production sources with small substitutes for platform boundaries: diagnostics, audio/WatchConnectivity, and persistence failure injection. They validate storage and contract behavior, not device integration.

There are **no available iPhone simulator devices/runtimes** on this machine. Hosted iOS tests were compiled, not executed. Real playback, WatchConnectivity delivery, UI interaction, background expiration, low-storage behavior on devices, and large-library measurements remain unverified. No device installation, signing, production model training, service provisioning, or release upload was performed.

## Recommended next work

### 1. Qualify the current transfer release before widening its scope

Use two physical iPhones and a paired Watch, with a realistic library and a separate large-library case. Cover existing-library merge, an empty new phone, Files/iCloud Drive materialization, AirDrop, app termination at each import boundary, low disk, wrong keys, retries, and recovery-copy restoration. Confirm that restored audio, transcription checkpoints, chapters, ads, queue order, and intentional playback rewinds agree after relaunch. Test a Watch correction delayed until after a different recording is installed.

Add backup/staging storage accounting and explicit cleanup controls. Verified import chunks and crash-orphaned Watch files can otherwise accumulate. Measure peak disk/RAM and transfer time before setting user-facing capacity expectations. The acceptance criterion is recoverable, explainable state after interruption, with measured capacity costs.

### 2. Finish the shared-state model before automatic iCloud or peer sync

The archive-transfer release is functional, but the [full sync plan](../plans/archive/DATA-TRANSFER-AND-SYNC.md) is still incomplete. `EpisodeRepository.releaseLocalArtifacts` currently removes transcript/derived state during local retention. Separate durable logical artifacts from local file availability first, so eviction on one device does not become deletion everywhere.

Then add persisted aliases, per-field revisions, tombstones/membership generations, a transactional mutation/outbox boundary, and explicit merge rules for progress, queue membership, annotations, preferences, and statistics. Every writer—including feed refresh, player, retention, Watch messages, and import—must use that boundary. Freeze versioned schema definitions before the next structural migration. Keep SwiftData unless concrete transaction or migration constraints justify replacing it.

Only then implement CKSyncEngine/private-zone synchronization and a qualified nearby transport. `ReplicaRegister` is currently an isolated primitive, not an integrated sync engine. Exporting to iCloud Drive is file transfer, not automatic CloudKit synchronization. The existing MeshSync iOS build blocker and remaining work are recorded in the [implementation status](../plans/archive/DATA-TRANSFER-AND-SYNC-IMPLEMENTATION.md).

### 3. Make Watch reconciliation complete and recoverable

Playback application context sends only the latest 100 entries. Add full reconciliation with acknowledgments, durable deletion intent, and repair after reinstall/offline periods. Include audio identity and message revision in all state updates. Add crash recovery and bounded cleanup for files left between audio staging and index commit. The new local persistence tests should be paired with actual transfer/relaunch tests on hardware.

### 4. Broaden persistence-failure coverage around existing writers

Deletion and imports now have tested rollback. Retention, playback completion, queue changes, and feed refresh still span differing save/error patterns. Audit these operations for failed-save retry behavior and for mutations that a later unrelated save can accidentally publish. Build tests around user-visible outcomes and injected failures. Extend the existing repository boundary incrementally instead of moving unrelated UI code at the same time.

### 5. Qualify detection improvements with representative audio-reviewed evidence

The bundled model still declares `experimental: true` and `gatePassed: false`. Preserve that distinction. Prioritize independent complete-episode review, show/campaign-separated evaluation, ad-time recall, legitimate-content loss, boundary errors, and audible joins. Add oldest-supported-device/background performance evidence tied to the exact exported model identity. The production report's incomplete-label proxies do not establish those outcomes.

### 6. Keep verification and historical tooling unambiguous

Run `fast` and `sdk` for routine changes, and install an iOS simulator runtime for the hosted suite. Establish a repeatable pre-merge runner with those prerequisites; signing and publishing should remain separate commands. Migrate or explicitly archive the remaining legacy matrix inference/manifest stages that still import the removed `admodel` package. Keep historical results readable without presenting unavailable acquisition/training commands as current workflows.
