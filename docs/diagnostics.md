# Diagnostic logging

Diagnostic capture is **off by default**. Enable it in Settings → Diagnostic logging (beside Developer). It records locally; there is no upload client, analytics service, automatic sharing, or remote enablement. App-owned console diagnostics use the same gate. iOS/framework logs are outside this feature's control.

## Capture a problem

1. Enable diagnostic logging and accept the disclosure.
2. Use ListenArc normally. For the preparation problem, request an episode, background/lock the phone as usual, and wait until the symptom occurs.
3. Optionally use **Mark a problem** to record a short description. Do not enter passwords or private URLs.
4. Turn logging off when finished. Existing files remain; up to the last second of queued events may be discarded when stopping, and loss counters report this.
5. Choose **Export diagnostic logs…**, select the range and whether to include annotation/training context, then prepare the local archive. Nothing is sent by this step.
6. Explicitly choose Save/Share and provide the file to the developer yourself. A cloud Files destination or share extension is controlled by the chosen provider, not ListenArc.

No debugger or agent device control is needed. **Delete diagnostic data** disables capture and removes app-owned logs and staging files, not your normal annotations or episodes. It cannot recall copies already saved or shared.

## What is collected

Versioned JSONL events cover lifecycle, background requests and actual grants, download/continuation/reconciliation, preparation admission, Speech prerequisites/results/checkpoints/finalization, model loading/inference/fusion, persistence, playback state and user commands, feed fetching/parsing/merge, OPML, automation/retention, chapters/transcript construction, settings, annotations, and exports. The event catalog below maps exact names to production call sites.

Events have wall-clock UTC timestamps, monotonic process-relative seconds, per-launch sequence numbers, capture/launch/event IDs, severity, subsystem, app/build/source identity, optional operation/parent and opaque episode references, outcome, bounded fields, and sanitized error domain/code/underlying chain. `ended` is an observed return, **not success**. `started` without an end is an observation gap, **not proof of a crash**. Fields have units in their names where needed; audio offsets and durations are seconds, byte counts are bytes. Numeric diagnostic fields are encoded as strings to retain nonfinite/unknown values without producing invalid JSON; training numeric spans are separately validated.

`context.snapshot` is an inline event, rather than a separate file, so it shares sequence/order with the transition it describes. It includes available app state, hardware class (not a device ID), OS/build, protected-data state, thermal/low-power state, locale, charging preference, and tracked runtime grants. Charging `0` means unknown: diagnostics never enable battery monitoring just to populate it. Enabling midway through work does not recreate its earlier events. Grants without an observed start are labeled `start_not_observed`.

Speech and network operation IDs use task-local propagation; download episode references remain stable across process relaunches within retained capture identity. Scheduler request-to-launch matching uses the system identifier plus observed order and is explicitly labeled an inference by the reader: iOS does not expose an app-generated request UUID at launch. Actual runtime grants have independent IDs. Do not use wall-clock differences as precise durations across clock changes or assume a submitted request launched.

## Storage and disabled behavior

The recorder uses a cached, lock-protected flag before evaluating payload closures. Off means no diagnostic encoding, queued events, sampling work, timers, file creation, or service queries from an event call. Control operations (toggle, export, delete, inspecting retained status) can access stored metadata by explicit request. Normal preparation state, playback positions, and annotation records continue to persist independently.

One utility writer drains a bounded queue. Limits are 1,024 events **and** approximately 1 MiB of queued event payload accounting, with reserved capacity for important outcomes; at most eight training writes may wait. Individual events are limited to 16 KiB. Repetitive progress is sampled at most once per five seconds per operation; semantic transitions are not sampled. Writes batch at 64 queued events or one second. Disable closes the gate, invalidates producers, cancels the timer, discards pending events with a loss count, and waits only for the current bounded writer operation.

Files rotate at 2 MiB and are retained for at most seven days, 25 MiB, or 1,800 capture files, whichever limit comes first. Limits include annotation context. Retention can leave incomplete history/context; the UI and manifest warn rather than implying completeness. Files live in app-private, backup-excluded Application Support/Diagnostics, with normal platform data protection unchanged. No logging-only background assertion/wakeup or remote storage exists. Unavailable protected data, disk full, encoding failure, or pressure cause capture loss/warnings rather than failing the app operation.

Export snapshots retained files under the writer, then builds the archive outside the writer. It is cancellable and does not hold the capture writer while calculating ZIP CRCs. Only one export is in flight; a completed archive is pinned until its share UI ends. Staging is unique, atomically published, and cleaned on explicit export/delete/share completion. Original private identity keys are never exported.

## Privacy and annotation semantics

Automatic diagnostics exclude raw feed/enclosure URLs, URL query strings, headers/cookies/tokens, search text, audio, full paths, database dumps, and routine transcript text. Episode/feed references use a private capture key; the key is never exported. Error strings are bounded and filtered before disk, not just before sharing. Unknown error userInfo is not serialized. This is sanitation, not a guarantee that arbitrary user notes or deliberately included podcast excerpts contain no sensitive information; review before sharing.

While logging is enabled, successfully saved missed-ad and not-an-ad actions and reversals get immutable training records. Stable annotation/prediction subjects, action IDs, sequence/previous revision, input/output revisions, model/policy/release/build/asset provenance, language, bounds, and nearby transcript/prediction context make the actions interpretable. Context is content-addressed and deduplicated, with up to 64 nearby segments and 512 characters per segment. Larger/missing context is explicitly marked; untouched predictions are never confirmations. Logging failure does not fail an otherwise successful annotation save.

Reverting a prediction override emits a reversal, so an older not-an-ad row is not automatically treated as a current negative label. Changes made while logging was off are unknown. The offline projection describes **captured history**, not guaranteed current library state; review before training. Existing saved annotations are included only through an extra explicit export option (default off) and are marked `legacy_snapshot` / `needs_review`. The existing schema-2 annotation-only export remains available.

Deleting a show removes retained training metadata and excerpts for its episodes, but not unrelated diagnostic data. Removing played audio/transcripts through retention keeps normal saved annotations and bounded diagnostic context until its own retention expires. Previously shared files cannot be recalled. Excluding training in the export omits labels/excerpts/prediction payloads; safe action counts/results remain.

## Archive and reader

Archives use a small ZIP32 **stored-entry** writer: no compression dependency, extraction, networking, or ZIP64. This is intentionally limited to bounded generated archives and tested against Python's standard `zipfile` reader and a known CRC vector.

```text
manifest.json                  versions, range, counts, SHA-256 inventory, gaps
events/*.jsonl                 events, including ordered context snapshots
training/context/*.json        optional action metadata and provenance
training/payload/*.json        optional deduplicated excerpts and predictions
recovery/*.raw                 incomplete original event bytes, when applicable
README.txt                     local reading and privacy instructions
```

The action metadata/payload split replaces the plan's single annotations JSONL file; it preserves immutable per-action retention and deduplicates repeated excerpts. The reader resolves these joins. Missing context is quarantined, not silently treated as a usable example.

```sh
python3 scripts/diagnostics/read_logs.py capture.zip validate
python3 scripts/diagnostics/read_logs.py capture.zip summary
python3 scripts/diagnostics/read_logs.py capture.zip timeline --episode OPAQUE_REFERENCE
python3 scripts/diagnostics/read_logs.py capture.zip timeline --operation OPERATION_ID
python3 scripts/diagnostics/read_logs.py capture.zip labels
```

The reader is read-only/offline and never starts training. It validates hashes and sizes, rejects unsafe paths/symlinks/duplicate archive members, limits nesting and record sizes, and never extracts archive paths. `labels` quarantines legacy, invalid, ambiguous, missing-context, and unreviewed records. Unknown event fields are retained; unknown schemas produce warnings.

For a background failure, inspect `user.prepare` → `download.*` → `scheduler.submit`/`scheduler.launch` → `runtime.*`/`context.snapshot` → `stage.transcribe`/`speech.*` → `transcript.complete` → `detection.*`. Correlate cancellation, slot release, checkpoints, and later attempts. The evidence can establish what the app observed, not private OS/Speech internals or guaranteed launch timing.

## Verification

`scripts/verify.sh fast` includes the offline reader/privacy-contract tests; `scripts/verify.sh simulator` includes recorder, export, fault, concurrency, annotation-context, and performance tests plus the existing app regressions. The Swift fixture-export test writes a synthetic archive in the simulator app's Documents directory for cross-language validation. No user data is used.

Source-level tests reject app-owned console logging bypasses and network/sharing transports in the recorder. Code review also checks explicit UI sharing, backup exclusion, lazy payloads, control races, and independent business-state persistence. These are regression safeguards, not a claim of mathematical proof of all privacy behavior.

Physical-device energy, natural scheduler launches, and rendered share-sheet interaction are not inferred from simulator tests. Logging is instrumentation only; the background processing bug still needs a user-supplied trace.

## Event catalog

The following table is generated from production `Diagnostics.emit`/`sampled`, `DiagnosticSpan.begin`, and operation-wrapper call sites. `legacy.*` events retain sanitized former console messages; prefer the structured event families alongside them for analysis.

| Event | Production source |
|---|---|
| `AdModel.AdModelStore.activateRelease` | `Sources/AdModel/AdModelStore.swift:252` |
| `AdModel.AdModelStore.detectionReleaseSnapshot` | `Sources/AdModel/AdModelStore.swift:215` |
| `AdModel.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:149` |
| `AdModel.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:227` |
| `AdModel.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:277` |
| `AdModel.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:338` |
| `AdModel.AdModelStore.loadBundled` | `Sources/AdModel/AdModelStore.swift:360` |
| `AdModel.AdModelStore.loadCachedOrCompile` | `Sources/AdModel/AdModelStore.swift:286` |
| `AdModel.AdModelStore.loadInstalled` | `Sources/AdModel/AdModelStore.swift:302` |
| `AdModel.AdModelStore.validateUsableRelease` | `Sources/AdModel/AdModelStore.swift:418` |
| `annotation.commit` | `Sources/Diagnostics/DiagnosticTraining.swift:50` |
| `annotation.context` | `Sources/Diagnostics/DiagnosticTraining.swift:45` |
| `annotation.episode_deleted` | `Sources/Diagnostics/DiagnosticRecorder.swift:312` |
| `artwork.cache` | `Sources/ListenArcApp.swift:157` |
| `artwork.decode` | `Sources/ListenArcApp.swift:183` |
| `artwork.load` | `Sources/ListenArcApp.swift:151` |
| `artwork.load` | `Sources/ListenArcApp.swift:173` |
| `artwork.network` | `Sources/ListenArcApp.swift:168` |
| `artwork.response` | `Sources/ListenArcApp.swift:165` |
| `Automation.applyPodcastRules` | `Sources/Automation.swift:230` |
| `Automation.cleanupPlayed` | `Sources/Automation.swift:79` |
| `automation.eligibility` | `Sources/Automation.swift:309` |
| `automation.no_episodes` | `Views/RootView.swift:279` |
| `Automation.placeInQueue` | `Sources/Automation.swift:145` |
| `Automation.prepareIfNeeded` | `Sources/Automation.swift:307` |
| `Automation.preparePendingEpisodes` | `Sources/Automation.swift:293` |
| `Automation.prepareQueuedEpisodes` | `Sources/Automation.swift:268` |
| `automation.process` | `Views/RootView.swift:282` |
| `Automation.queue` | `Sources/Automation.swift:188` |
| `Automation.removeFromQueue` | `Sources/Automation.swift:210` |
| `automation.sample_loaded` | `Views/RootView.swift:271` |
| `automation.speech_unavailable` | `Views/RootView.swift:267` |
| `chapters.admission` | `Sources/Pipeline.swift:600` |
| `chapters.availability` | `Sources/Chapters.swift:43` |
| `Chapters.error` | `Sources/Chapters.swift:27` |
| `chapters.generate` | `Sources/Chapters.swift:40` |
| `chapters.generate` | `Sources/Pipeline.swift:610` |
| `Chapters.resolve` | `Sources/Chapters.swift:103` |
| `Chapters.resolve` | `Sources/Chapters.swift:189` |
| `chapters.result` | `Sources/Pipeline.swift:620` |
| `context.snapshot` | `Sources/Diagnostics/DiagnosticContext.swift:32` |
| `detection.fusion` | `Sources/Pipeline.swift:834` |
| `detection.inference` | `Sources/Pipeline.swift:805` |
| `detection.persist` | `Sources/Pipeline.swift:864` |
| `detection.release` | `Sources/Pipeline.swift:763` |
| `detection.release` | `Sources/Pipeline.swift:767` |
| `discovery.operation` | `Sources/Feeds/PodcastDiscovery.swift:92` |
| `discovery.request` | `Sources/Feeds/PodcastDiscovery.swift:93` |
| `discovery.request` | `Sources/Feeds/PodcastDiscovery.swift:113` |
| `discovery.response` | `Sources/Feeds/PodcastDiscovery.swift:97` |
| `download.adoption` | `Sources/BackgroundDownloader.swift:196` |
| `download.attach` | `Sources/EpisodeRepository.swift:38` |
| `download.await` | `Sources/BackgroundDownloader.swift:169` |
| `download.batch_finish` | `Sources/BackgroundDownloader.swift:338` |
| `download.batch_finish` | `Sources/BackgroundDownloader.swift:361` |
| `download.cache` | `Sources/BackgroundDownloader.swift:175` |
| `download.commit` | `Sources/DownloadStore.swift:141` |
| `download.commit` | `Sources/DownloadStore.swift:144` |
| `download.continuation` | `Sources/BackgroundDownloader.swift:265` |
| `download.continuation` | `Sources/BackgroundDownloader.swift:274` |
| `download.delivery` | `Sources/BackgroundDownloader.swift:252` |
| `download.delivery` | `Sources/BackgroundDownloader.swift:253` |
| `download.handoff` | `Sources/BackgroundScheduling.swift:199` |
| `download.inflight_clear` | `Sources/BackgroundDownloader.swift:119` |
| `download.progress` | `Sources/BackgroundDownloader.swift:296` |
| `download.reconciliation` | `Sources/BackgroundScheduling.swift:204` |
| `download.response` | `Sources/BackgroundDownloader.swift:306` |
| `download.start` | `Sources/BackgroundDownloader.swift:224` |
| `download.system_delivery` | `Sources/BackgroundAppDelegate.swift:29` |
| `download.transfer_start` | `Sources/BackgroundDownloader.swift:214` |
| `download.validate` | `Sources/DownloadStore.swift:109` |
| `EpisodeRepository.commitDetectionCompletion` | `Sources/EpisodeRepository.swift:73` |
| `EpisodeRepository.error` | `Sources/EpisodeRepository.swift:161` |
| `EpisodeRepository.error` | `Sources/EpisodeRepository.swift:249` |
| `EpisodeRepository.migrateIdentities` | `Sources/EpisodeRepository.swift:288` |
| `EpisodeRepository.replaceDetectionResults` | `Sources/EpisodeRepository.swift:128` |
| `EpisodeRepository.resetForReprocess` | `Sources/EpisodeRepository.swift:182` |
| `Export.AnnotationExport.buildChecked` | `Sources/Export/AnnotationExport.swift:68` |
| `Export.AnnotationExport.write` | `Sources/Export/AnnotationExport.swift:147` |
| `export.share_ui` | `Views/DiagnosticSettingsSection.swift:169` |
| `feed.fetch` | `Sources/Feeds/FeedService.swift:38` |
| `feed.fetch` | `Sources/Feeds/FeedService.swift:108` |
| `feed.fetch_operation` | `Sources/Feeds/FeedService.swift:37` |
| `feed.merge` | `Sources/Feeds/AddPodcast.swift:14` |
| `feed.merge` | `Sources/Feeds/AddPodcast.swift:79` |
| `feed.merge` | `Sources/Feeds/AddPodcast.swift:94` |
| `feed.parse` | `Sources/Feeds/FeedService.swift:105` |
| `feed.response` | `Sources/Feeds/FeedService.swift:82` |
| `feed.transport` | `Sources/Feeds/FeedService.swift:73` |
| `Feeds.FeedRefresh.apply` | `Sources/Feeds/FeedRefresh.swift:138` |
| `Feeds.FeedRefresh.error` | `Sources/Feeds/FeedRefresh.swift:73` |
| `Feeds.FeedRefresh.error` | `Sources/Feeds/FeedRefresh.swift:126` |
| `Feeds.FeedRefresh.error` | `Sources/Feeds/FeedRefresh.swift:166` |
| `Feeds.FeedRefresh.refresh` | `Sources/Feeds/FeedRefresh.swift:116` |
| `Feeds.FeedRefresh.refreshAll` | `Sources/Feeds/FeedRefresh.swift:20` |
| `Feeds.FeedRefresh.refreshAll` | `Sources/Feeds/FeedRefresh.swift:43` |
| `Feeds.RSSFeedParser.parse` | `Sources/Feeds/RSSFeedParser.swift:33` |
| `legacy.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:150` |
| `legacy.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:228` |
| `legacy.BackgroundScheduling.debug` | `Sources/BackgroundScheduling.swift:328` |
| `legacy.BackgroundScheduling.debug` | `Sources/BackgroundScheduling.swift:733` |
| `legacy.BackgroundScheduling.error` | `Sources/BackgroundScheduling.swift:105` |
| `legacy.BackgroundScheduling.error` | `Sources/BackgroundScheduling.swift:140` |
| `legacy.BackgroundScheduling.info` | `Sources/BackgroundScheduling.swift:112` |
| `legacy.BackgroundScheduling.info` | `Sources/BackgroundScheduling.swift:208` |
| `legacy.BackgroundScheduling.info` | `Sources/BackgroundScheduling.swift:402` |
| `legacy.BackgroundScheduling.info` | `Sources/BackgroundScheduling.swift:471` |
| `legacy.BackgroundScheduling.info` | `Sources/BackgroundScheduling.swift:577` |
| `legacy.BackgroundScheduling.info` | `Sources/BackgroundScheduling.swift:608` |
| `legacy.BackgroundScheduling.info` | `Sources/BackgroundScheduling.swift:666` |
| `library.delete_show` | `Views/ShowDetailView.swift:64` |
| `model.activation` | `Sources/AdModel/AdModelStore.swift:254` |
| `model.inference` | `Sources/AdModel/AdModelDetector.swift:168` |
| `model.load` | `Sources/AdModel/AdModelStore.swift:452` |
| `opml.import` | `Sources/OPML.swift:147` |
| `opml.import` | `Sources/OPML.swift:182` |
| `opml.read` | `Sources/OPML.swift:95` |
| `opml.read` | `Sources/OPML.swift:98` |
| `persistence.save` | `Sources/Persistence.swift:17` |
| `persistence.save` | `Sources/Persistence.swift:24` |
| `persistence.save` | `Sources/Persistence.swift:26` |
| `persistence.save` | `Sources/Persistence.swift:38` |
| `persistence.save` | `Sources/Persistence.swift:41` |
| `persistence.save` | `Sources/Persistence.swift:45` |
| `Pipeline.error` | `Sources/Pipeline.swift:59` |
| `Pipeline.error` | `Sources/Pipeline.swift:127` |
| `Pipeline.error` | `Sources/Pipeline.swift:176` |
| `Pipeline.error` | `Sources/Pipeline.swift:352` |
| `Pipeline.error` | `Sources/Pipeline.swift:410` |
| `Pipeline.error` | `Sources/Pipeline.swift:527` |
| `Pipeline.error` | `Sources/Pipeline.swift:572` |
| `Pipeline.error` | `Sources/Pipeline.swift:636` |
| `Pipeline.error` | `Sources/Pipeline.swift:762` |
| `Pipeline.error` | `Sources/Pipeline.swift:802` |
| `Pipeline.generateChaptersIfNeeded` | `Sources/Pipeline.swift:589` |
| `Pipeline.redetect` | `Sources/Pipeline.swift:471` |
| `playback.ad_skip` | `Sources/Player.swift:288` |
| `playback.audio_session` | `Sources/PlaybackTransport.swift:122` |
| `playback.checkpoint` | `Sources/PlaybackPersistence.swift:39` |
| `playback.finish_advance` | `Sources/Player.swift:302` |
| `playback.load` | `Sources/Player.swift:118` |
| `playback.observation` | `Sources/Player.swift:220` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:44` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:51` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:59` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:67` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:74` |
| `playback.seek` | `Sources/Player.swift:190` |
| `playback.undo_skip` | `Sources/Player.swift:204` |
| `PlaybackPersistence.finish` | `Sources/PlaybackPersistence.swift:45` |
| `preparation.admission` | `Sources/Pipeline.swift:114` |
| `preparation.admission` | `Sources/Pipeline.swift:117` |
| `preparation.cancel` | `Sources/Pipeline.swift:434` |
| `preparation.request` | `Sources/Pipeline.swift:103` |
| `preparation.run` | `Sources/Pipeline.swift:157` |
| `preparation.run` | `Sources/Pipeline.swift:405` |
| `preparation.run` | `Sources/Pipeline.swift:411` |
| `preparation.run_end` | `Sources/Pipeline.swift:427` |
| `PreparationCoordinator.acquire` | `Sources/PreparationCoordinator.swift:108` |
| `PreparationCoordinator.cancel` | `Sources/PreparationCoordinator.swift:143` |
| `PreparationCoordinator.release` | `Sources/PreparationCoordinator.swift:136` |
| `queue.add_request` | `Sources/Automation.swift:190` |
| `queue.remove_request` | `Sources/Automation.swift:212` |
| `retention.cleanup` | `Sources/Automation.swift:102` |
| `retention.scan` | `Sources/Automation.swift:87` |
| `runtime.assertion.arm` | `Sources/BackgroundRuntime.swift:20` |
| `runtime.assertion.end` | `Sources/BackgroundRuntime.swift:32` |
| `runtime.assertion.expired` | `Sources/BackgroundRuntime.swift:110` |
| `runtime.assertion.expired` | `Sources/BackgroundRuntime.swift:112` |
| `runtime.continued.complete` | `Sources/BackgroundRuntime.swift:168` |
| `runtime.grant.begin` | `Sources/BackgroundRuntime.swift:92` |
| `runtime.grant.end` | `Sources/BackgroundRuntime.swift:99` |
| `scheduler.drain_result` | `Sources/BackgroundScheduling.swift:398` |
| `scheduler.expired` | `Sources/BackgroundScheduling.swift:391` |
| `scheduler.launch` | `Sources/BackgroundScheduling.swift:363` |
| `scheduler.launch` | `Sources/BackgroundScheduling.swift:414` |
| `scheduler.launch` | `Sources/BackgroundScheduling.swift:481` |
| `scheduler.submit` | `Sources/BackgroundScheduling.swift:131` |
| `scheduler.submit` | `Sources/BackgroundScheduling.swift:137` |
| `scheduler.submit` | `Sources/BackgroundScheduling.swift:139` |
| `settings.changed` | `Sources/AppPreferences.swift:96` |
| `settings.changed` | `Sources/AppPreferences.swift:105` |
| `settings.changed` | `Sources/AppPreferences.swift:112` |
| `settings.changed` | `Sources/AppPreferences.swift:119` |
| `settings.changed` | `Sources/AppPreferences.swift:128` |
| `settings.playback_rate` | `Sources/Player.swift:34` |
| `settings.podcast` | `Views/PodcastSettingsView.swift:124` |
| `speech.analyze_sequence` | `Sources/Transcription.swift:180` |
| `speech.analyzer` | `Sources/Transcription.swift:127` |
| `speech.analyzer` | `Sources/Transcription.swift:194` |
| `speech.audio_open` | `Sources/Transcription.swift:132` |
| `speech.capacity` | `Sources/PreparationCoordinator.swift:110` |
| `speech.checkpoint` | `Sources/Transcription.swift:173` |
| `speech.collector` | `Sources/Transcription.swift:203` |
| `speech.finalize` | `Sources/Transcription.swift:182` |
| `speech.first_result` | `Sources/Transcription.swift:152` |
| `speech.install_assets` | `Sources/Transcription.swift:121` |
| `speech.install_assets` | `Sources/Transcription.swift:123` |
| `speech.locale` | `Sources/Transcription.swift:103` |
| `speech.preflight` | `Sources/Transcription.swift:90` |
| `speech.progress` | `Sources/Transcription.swift:164` |
| `speech.reservations` | `Sources/Transcription.swift:109` |
| `speech.reserve` | `Sources/Transcription.swift:116` |
| `speech.session` | `Sources/Transcription.swift:89` |
| `stage.\(name)` | `Sources/BackgroundRuntime.swift:189` |
| `store.open` | `Sources/ListenArcApp.swift:34` |
| `store.open` | `Sources/ListenArcApp.swift:53` |
| `transcript.checkpoint_commit` | `Sources/EpisodeRepository.swift:56` |
| `transcript.complete` | `Sources/Pipeline.swift:350` |
| `TranscriptDocument.make` | `Sources/TranscriptDocument.swift:29` |
| `TranscriptDocument.make` | `Sources/TranscriptDocument.swift:43` |
| `TranscriptDocument.make` | `Sources/TranscriptDocument.swift:58` |
| `user.pause` | `Sources/Player.swift:178` |
| `user.play` | `Sources/Player.swift:167` |
| `user.prepare` | `Sources/BackgroundScheduling.swift:257` |
| `user.problem_marker` | `Views/DiagnosticSettingsSection.swift:69` |
| `user.reprocess` | `Sources/Pipeline.swift:557` |
# Background reliability additions (September 6, 2026)

The reader also accepts an extracted export directory: `python3 scripts/diagnostics/read_logs.py diagnostics validate`. Directory reads use the same bounded inventory/hash checks and reject symlinks. `summary` additionally reports unique error incidents, GPU denials, and resumed-time regressions; inherited milestone starts are not automatically treated as hung owning operations.

New events include `scheduler.progress` (actual completed/total units and active workers), `scheduler.origin`, `scheduler.expired` (reason may be `not_provided`), `transcript.recovery`, `speech.input`, `speech.input_progress`, `speech.input_end`, and `speech.collector` failures. Grant identifiers now exist independently of capture; `context.snapshot.prior_launch` describes an observation gap, not a crash. Protected-data impending loss is named `protected_data_will_become_unavailable`.

Training context carries optional `timebaseVersion` and `contextMissingReason`; `timebase_unverified` is quarantined. Export manifests include `capturedActionCount`, `legacySnapshotCount`, and `missingContextCount`. These do not make legacy annotations training-ready. All additions retain default-off local capture and explicit export only.
