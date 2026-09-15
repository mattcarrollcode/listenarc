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
| `AdModel.AdModelStore.activateRelease` | `Sources/AdModel/AdModelStore.swift:280` |
| `AdModel.AdModelStore.detectionReleaseSnapshot` | `Sources/AdModel/AdModelStore.swift:243` |
| `AdModel.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:124` |
| `AdModel.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:255` |
| `AdModel.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:306` |
| `AdModel.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:368` |
| `AdModel.AdModelStore.loadBundled` | `Sources/AdModel/AdModelStore.swift:390` |
| `AdModel.AdModelStore.loadCachedOrCompile` | `Sources/AdModel/AdModelStore.swift:315` |
| `AdModel.AdModelStore.loadInstalled` | `Sources/AdModel/AdModelStore.swift:331` |
| `AdModel.AdModelStore.validateUsableRelease` | `Sources/AdModel/AdModelStore.swift:456` |
| `annotation.commit` | `Sources/Diagnostics/DiagnosticTraining.swift:52` |
| `annotation.context` | `Sources/Diagnostics/DiagnosticTraining.swift:47` |
| `annotation.episode_deleted` | `Sources/Diagnostics/DiagnosticRecorder.swift:328` |
| `artwork.cache` | `Sources/ListenArcApp.swift:184` |
| `artwork.decode` | `Sources/ListenArcApp.swift:210` |
| `artwork.load` | `Sources/ListenArcApp.swift:178` |
| `artwork.load` | `Sources/ListenArcApp.swift:200` |
| `artwork.network` | `Sources/ListenArcApp.swift:195` |
| `artwork.response` | `Sources/ListenArcApp.swift:192` |
| `Automation.applyPodcastRules` | `Sources/Automation.swift:235` |
| `Automation.cleanupPlayed` | `Sources/Automation.swift:80` |
| `automation.no_episodes` | `Views/RootView.swift:390` |
| `Automation.placeInQueue` | `Sources/Automation.swift:143` |
| `automation.process` | `Views/RootView.swift:393` |
| `Automation.queue` | `Sources/Automation.swift:186` |
| `Automation.removeFromQueue` | `Sources/Automation.swift:211` |
| `automation.sample_loaded` | `Views/RootView.swift:382` |
| `automation.speech_unavailable` | `Views/RootView.swift:378` |
| `chapters.availability` | `Sources/Chapters.swift:284` |
| `Chapters.availabilityCache` | `Sources/Chapters.swift:303` |
| `chapters.chunk` | `Sources/ChapterWorker.swift:429` |
| `chapters.chunk` | `Sources/ChapterWorker.swift:447` |
| `chapters.commit` | `Sources/ChapterWorker.swift:486` |
| `chapters.embedded` | `Sources/ChapterWorker.swift:372` |
| `chapters.publisher` | `Sources/ChapterWorker.swift:317` |
| `chapters.publisher` | `Sources/ChapterWorker.swift:329` |
| `chapters.publisher` | `Sources/ChapterWorker.swift:338` |
| `chapters.run` | `Sources/ChapterWorker.swift:271` |
| `chapters.run` | `Sources/ChapterWorker.swift:287` |
| `chapters.run` | `Sources/ChapterWorker.swift:395` |
| `chapters.run` | `Sources/ChapterWorker.swift:453` |
| `chapters.run` | `Sources/ChapterWorker.swift:515` |
| `chapters.window` | `Sources/ChapterWorker.swift:157` |
| `context.snapshot` | `Sources/Diagnostics/DiagnosticContext.swift:32` |
| `detection.fusion` | `Sources/Pipeline.swift:907` |
| `detection.inference` | `Sources/Pipeline.swift:875` |
| `detection.persist` | `Sources/Pipeline.swift:940` |
| `detection.release` | `Sources/Pipeline.swift:829` |
| `detection.release` | `Sources/Pipeline.swift:834` |
| `discovery.operation` | `Sources/Feeds/PodcastDiscovery.swift:92` |
| `discovery.request` | `Sources/Feeds/PodcastDiscovery.swift:113` |
| `discovery.request` | `Sources/Feeds/PodcastDiscovery.swift:93` |
| `discovery.response` | `Sources/Feeds/PodcastDiscovery.swift:97` |
| `download.adoption` | `Sources/BackgroundDownloader.swift:217` |
| `download.attach` | `Sources/EpisodeRepository.swift:55` |
| `download.await` | `Sources/BackgroundDownloader.swift:190` |
| `download.batch_finish` | `Sources/BackgroundDownloader.swift:359` |
| `download.batch_finish` | `Sources/BackgroundDownloader.swift:382` |
| `download.cache` | `Sources/BackgroundDownloader.swift:196` |
| `download.commit` | `Sources/DownloadStore.swift:197` |
| `download.commit` | `Sources/DownloadStore.swift:200` |
| `download.continuation` | `Sources/BackgroundDownloader.swift:286` |
| `download.continuation` | `Sources/BackgroundDownloader.swift:295` |
| `download.delivery` | `Sources/BackgroundDownloader.swift:273` |
| `download.delivery` | `Sources/BackgroundDownloader.swift:274` |
| `download.handoff` | `Sources/BackgroundScheduling.swift:216` |
| `download.inflight_clear` | `Sources/BackgroundDownloader.swift:119` |
| `download.orphan_sweep` | `Sources/DownloadStore.swift:146` |
| `download.progress` | `Sources/BackgroundDownloader.swift:317` |
| `download.reconciliation` | `Sources/BackgroundScheduling.swift:223` |
| `download.response` | `Sources/BackgroundDownloader.swift:327` |
| `download.start` | `Sources/BackgroundDownloader.swift:245` |
| `download.system_delivery` | `Sources/BackgroundAppDelegate.swift:29` |
| `download.transfer_start` | `Sources/BackgroundDownloader.swift:235` |
| `download.validate` | `Sources/DownloadStore.swift:165` |
| `EpisodeRepository.commitDetectionCompletion` | `Sources/EpisodeRepository.swift:98` |
| `EpisodeRepository.error` | `Sources/EpisodeRepository.swift:199` |
| `EpisodeRepository.error` | `Sources/EpisodeRepository.swift:368` |
| `EpisodeRepository.migrateIdentities` | `Sources/EpisodeRepository.swift:485` |
| `EpisodeRepository.replaceDetectionResults` | `Sources/EpisodeRepository.swift:166` |
| `EpisodeRepository.resetForReprocess` | `Sources/EpisodeRepository.swift:287` |
| `Export.AnnotationExport.buildChecked` | `Sources/Export/AnnotationExport.swift:68` |
| `Export.AnnotationExport.write` | `Sources/Export/AnnotationExport.swift:147` |
| `export.share_ui` | `Views/DiagnosticSettingsSection.swift:173` |
| `feed.fetch` | `Sources/Feeds/FeedService.swift:108` |
| `feed.fetch` | `Sources/Feeds/FeedService.swift:38` |
| `feed.fetch_operation` | `Sources/Feeds/FeedService.swift:37` |
| `feed.merge` | `Sources/Feeds/AddPodcast.swift:14` |
| `feed.merge` | `Sources/Feeds/AddPodcast.swift:80` |
| `feed.merge` | `Sources/Feeds/AddPodcast.swift:95` |
| `feed.parse` | `Sources/Feeds/FeedService.swift:105` |
| `feed.response` | `Sources/Feeds/FeedService.swift:82` |
| `feed.transport` | `Sources/Feeds/FeedService.swift:73` |
| `Feeds.FeedRefresh.apply` | `Sources/Feeds/FeedRefresh.swift:138` |
| `Feeds.FeedRefresh.error` | `Sources/Feeds/FeedRefresh.swift:126` |
| `Feeds.FeedRefresh.error` | `Sources/Feeds/FeedRefresh.swift:166` |
| `Feeds.FeedRefresh.error` | `Sources/Feeds/FeedRefresh.swift:73` |
| `Feeds.FeedRefresh.refresh` | `Sources/Feeds/FeedRefresh.swift:116` |
| `Feeds.FeedRefresh.refreshAll` | `Sources/Feeds/FeedRefresh.swift:20` |
| `Feeds.FeedRefresh.refreshAll` | `Sources/Feeds/FeedRefresh.swift:43` |
| `Feeds.RSSFeedParser.parse` | `Sources/Feeds/RSSFeedParser.swift:37` |
| `legacy.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:125` |
| `legacy.AdModelStore.error` | `Sources/AdModel/AdModelStore.swift:256` |
| `library.delete_show` | `Sources/EpisodeRepository.swift:460` |
| `model.activation` | `Sources/AdModel/AdModelStore.swift:282` |
| `model.episode_inference` | `Sources/AdModel/AdEpisodeAdapter.swift:108` |
| `model.inference` | `Sources/AdModel/AdModelDetector.swift:171` |
| `model.load` | `Sources/AdModel/AdModelStore.swift:197` |
| `model.load` | `Sources/AdModel/AdModelStore.swift:490` |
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
| `Pipeline.error` | `Sources/Pipeline.swift:120` |
| `Pipeline.error` | `Sources/Pipeline.swift:215` |
| `Pipeline.error` | `Sources/Pipeline.swift:264` |
| `Pipeline.error` | `Sources/Pipeline.swift:453` |
| `Pipeline.error` | `Sources/Pipeline.swift:521` |
| `Pipeline.error` | `Sources/Pipeline.swift:644` |
| `Pipeline.error` | `Sources/Pipeline.swift:699` |
| `Pipeline.error` | `Sources/Pipeline.swift:828` |
| `Pipeline.redetect` | `Sources/Pipeline.swift:584` |
| `playback.ad_skip` | `Sources/Player.swift:392` |
| `playback.audio_session` | `Sources/PlaybackTransport.swift:122` |
| `playback.checkpoint` | `Sources/PlaybackPersistence.swift:39` |
| `playback.finish_advance` | `Sources/Player.swift:406` |
| `playback.load` | `Sources/Player.swift:175` |
| `playback.observation` | `Sources/Player.swift:313` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:58` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:65` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:73` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:81` |
| `playback.remote_command` | `Sources/PlaybackNowPlaying.swift:88` |
| `playback.seek` | `Sources/Player.swift:250` |
| `playback.undo_skip` | `Sources/Player.swift:278` |
| `PlaybackPersistence.finish` | `Sources/PlaybackPersistence.swift:45` |
| `preparation.admission` | `Sources/Pipeline.swift:200` |
| `preparation.admission` | `Sources/Pipeline.swift:205` |
| `preparation.cancel` | `Sources/Pipeline.swift:547` |
| `preparation.request` | `Sources/Pipeline.swift:189` |
| `preparation.run` | `Sources/Pipeline.swift:245` |
| `preparation.run` | `Sources/Pipeline.swift:512` |
| `preparation.run` | `Sources/Pipeline.swift:515` |
| `preparation.run` | `Sources/Pipeline.swift:522` |
| `preparation.run_end` | `Sources/Pipeline.swift:540` |
| `preparation.waiter` | `Sources/Pipeline.swift:178` |
| `PreparationCoordinator.acquire` | `Sources/PreparationCoordinator.swift:126` |
| `PreparationCoordinator.cancel` | `Sources/PreparationCoordinator.swift:161` |
| `PreparationCoordinator.release` | `Sources/PreparationCoordinator.swift:154` |
| `queue.add_request` | `Sources/Automation.swift:188` |
| `queue.remove_request` | `Sources/Automation.swift:213` |
| `readiness.at_open` | `Sources/PreparationScheduler.swift:283` |
| `retention.cleanup` | `Sources/Automation.swift:106` |
| `retention.scan` | `Sources/Automation.swift:88` |
| `runtime.assertion.arm` | `Sources/BackgroundRuntime.swift:20` |
| `runtime.assertion.end` | `Sources/BackgroundRuntime.swift:32` |
| `runtime.assertion.expired` | `Sources/BackgroundRuntime.swift:268` |
| `runtime.assertion.expired` | `Sources/BackgroundRuntime.swift:272` |
| `runtime.grant.begin` | `Sources/BackgroundRuntime.swift:222` |
| `runtime.grant.end` | `Sources/BackgroundRuntime.swift:232` |
| `scheduler.drain_result` | `Sources/BackgroundScheduling.swift:328` |
| `scheduler.expired` | `Sources/BackgroundScheduling.swift:311` |
| `scheduler.expired` | `Sources/BackgroundScheduling.swift:381` |
| `scheduler.launch` | `Sources/BackgroundScheduling.swift:277` |
| `scheduler.launch` | `Sources/BackgroundScheduling.swift:339` |
| `scheduler.launch` | `Sources/BackgroundScheduling.swift:85` |
| `scheduler.pending` | `Sources/BackgroundScheduling.swift:416` |
| `scheduler.reconcile` | `Sources/PreparationScheduler.swift:233` |
| `scheduler.refresh_result` | `Sources/BackgroundScheduling.swift:395` |
| `scheduler.register` | `Sources/BackgroundScheduling.swift:100` |
| `scheduler.register` | `Sources/BackgroundScheduling.swift:104` |
| `scheduler.submit` | `Sources/BackgroundScheduling.swift:125` |
| `scheduler.submit` | `Sources/BackgroundScheduling.swift:131` |
| `scheduler.submit` | `Sources/BackgroundScheduling.swift:134` |
| `settings.changed` | `Sources/AppPreferences.swift:114` |
| `settings.changed` | `Sources/AppPreferences.swift:123` |
| `settings.changed` | `Sources/AppPreferences.swift:130` |
| `settings.changed` | `Sources/AppPreferences.swift:137` |
| `settings.changed` | `Sources/AppPreferences.swift:144` |
| `settings.changed` | `Sources/AppPreferences.swift:153` |
| `settings.playback_rate` | `Sources/Player.swift:35` |
| `settings.podcast` | `Views/PodcastSettingsView.swift:126` |
| `speech.analyze_sequence` | `Sources/Transcription.swift:193` |
| `speech.analyzer` | `Sources/Transcription.swift:132` |
| `speech.analyzer` | `Sources/Transcription.swift:207` |
| `speech.audio_open` | `Sources/Transcription.swift:137` |
| `speech.capacity` | `Sources/PreparationCoordinator.swift:128` |
| `speech.checkpoint` | `Sources/Transcription.swift:180` |
| `speech.collector` | `Sources/Transcription.swift:185` |
| `speech.collector` | `Sources/Transcription.swift:220` |
| `speech.finalize` | `Sources/Transcription.swift:195` |
| `speech.first_result` | `Sources/Transcription.swift:157` |
| `speech.input` | `Sources/SpeechFileInput.swift:28` |
| `speech.input_end` | `Sources/SpeechFileInput.swift:59` |
| `speech.input_progress` | `Sources/SpeechFileInput.swift:74` |
| `speech.install_assets` | `Sources/Transcription.swift:121` |
| `speech.install_assets` | `Sources/Transcription.swift:125` |
| `speech.install_assets` | `Sources/Transcription.swift:128` |
| `speech.locale` | `Sources/Transcription.swift:103` |
| `speech.preflight` | `Sources/Transcription.swift:90` |
| `speech.progress` | `Sources/Transcription.swift:171` |
| `speech.reservations` | `Sources/Transcription.swift:109` |
| `speech.reserve` | `Sources/Transcription.swift:116` |
| `speech.session` | `Sources/Transcription.swift:89` |
| `stage.\(name)` | `Sources/BackgroundRuntime.swift:337` |
| `stage.admission` | `Sources/BackgroundRuntime.swift:330` |
| `store.open` | `Sources/ListenArcApp.swift:42` |
| `store.open` | `Sources/ListenArcApp.swift:69` |
| `transcript.checkpoint_commit` | `Sources/EpisodeRepository.swift:78` |
| `transcript.complete` | `Sources/Pipeline.swift:451` |
| `transcript.recovery` | `Sources/Pipeline.swift:345` |
| `TranscriptDocument.make` | `Sources/TranscriptDocument.swift:29` |
| `TranscriptDocument.make` | `Sources/TranscriptDocument.swift:43` |
| `TranscriptDocument.make` | `Sources/TranscriptDocument.swift:58` |
| `user.pause` | `Sources/Player.swift:238` |
| `user.play` | `Sources/Player.swift:227` |
| `user.prepare` | `Sources/BackgroundScheduling.swift:263` |
| `user.problem_marker` | `Views/DiagnosticSettingsSection.swift:70` |
| `user.reprocess` | `Sources/Pipeline.swift:676` |
| `watch.ads_corrected` | `Sources/WatchSync.swift:206` |
| `watch.availability` | `Sources/WatchSync.swift:308` |
| `watch.deleted_on_watch` | `Sources/WatchSync.swift:265` |
| `watch.playback` | `Sources/WatchSync.swift:302` |
| `watch.request` | `Sources/WatchSync.swift:116` |
| `watch.send` | `Sources/WatchSync.swift:245` |
| `watch.send` | `Sources/WatchSync.swift:272` |
| `watch.send` | `Sources/WatchSync.swift:276` |
| `window.end` | `Sources/BackgroundRunHistory.swift:66` |
# Background reliability additions (September 6, 2026)

The reader also accepts an extracted export directory: `python3 scripts/diagnostics/read_logs.py diagnostics validate`. Directory reads use the same bounded inventory/hash checks and reject symlinks. `summary` additionally reports unique error incidents, GPU denials, and resumed-time regressions; inherited milestone starts are not automatically treated as hung owning operations.

New events include `scheduler.progress` (actual completed/total units and active workers), `scheduler.origin`, `scheduler.expired` (reason may be `not_provided`), `transcript.recovery`, `speech.input`, `speech.input_progress`, `speech.input_end`, and `speech.collector` failures. Grant identifiers now exist independently of capture; `context.snapshot.prior_launch` describes an observation gap, not a crash. Protected-data impending loss is named `protected_data_will_become_unavailable`.

Training context carries optional `timebaseVersion` and `contextMissingReason`; `timebase_unverified` is quarantined. Export manifests include `capturedActionCount`, `legacySnapshotCount`, and `missingContextCount`.

# Apple Watch additions (September 14, 2026)

The iPhone records its side of Apple Watch sync: `watch.availability` (whether the session is activated, a watch is paired, and the watch app is installed; all three show Send to Apple Watch), `watch.request` (Send to Apple Watch; `ready` says whether it sends now or prepares first), `watch.send` (`started` with the ad count and whether Up Next sync sent it, then `succeeded` or `failed` with the error), `watch.playback` (positions and finished episodes applied from the watch), `watch.ads_corrected` (ad corrections sent to watch copies), and `watch.deleted_on_watch` (Up Next episodes removed on the watch, which sync then leaves off). The watch app records nothing; what it reports back is what these events show. These do not make legacy annotations training-ready. All additions retain default-off local capture and explicit export only.
