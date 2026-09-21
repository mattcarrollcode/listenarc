# Plans

- [App performance audit](PERFORMANCE-AUDIT.md) — playback saves, database indexes, scheduler costs, worker isolation, transcript search, and companion surfaces.

- [Scrolling performance fixes](SCROLLING-PERFORMANCE-FIX.md) — row rendering costs, observation scope, transcript updates, and background work competing with scrolling.
- [Feed refresh watchdog fix](WATCHDOG-CRASH-FIX.md) — diagnosis of the TestFlight crashes, bounded journal creation, large-feed responsiveness, and regression evidence.
- [Live sync implementation](LIVE-SYNC-IMPLEMENTATION.md) — shared merge/application, resumable downloads, CloudKit, native paired-device sync, controls, verification, and remaining service/device qualification.
- [Repository review implementation](REPOSITORY-REVIEW-IMPLEMENTATION.md) — the preceding storage recovery, retained artifacts, transactional journal, Watch reconciliation, and verification work.

- [Repository review and next steps](../docs/2026-09-20-repository-review.md): verified
  fixes from the September 20 review, test coverage, and priorities for transfer,
  persistence, Watch reliability, and model qualification.
- [Data transfer and sync](DATA-TRANSFER-AND-SYNC.md): full-library backup and
  migration, iCloud and MeshSync evaluation, account-free alternatives, and the
  identity/artifact/merge redesign needed for multiple devices.
  The [implementation record](DATA-TRANSFER-AND-SYNC-IMPLEMENTATION.md) tracks
  the delivered archive-transfer path and remaining automatic sync work.
- [Silent background preparation](SILENT-BACKGROUND-PREPARATION.md): one scheduler for
  download, transcription, ads, and chapters; ready at open with no Live Activities or
  notifications, preparing only what the user asked for.
- [Chapters and codebase fixes](CHAPTERS-AND-CODEBASE-FIXES.md): 2026-09-13 audit.
  Why chapter generation fails on device, the repair plan, and other ranked issues.
- [Ad-detection quality](AD-DETECTION-QUALITY.md): next quality program: complete
  ad breaks, precise boundaries, fewer dialogue false positives, audio-grounded
  evaluation, and a path to independently demonstrated leadership.
- [Ad-detection training](AD-DETECTION-TRAINING.md): prior model-training plan,
  based on the freshly prepared corpus. The first existing-data model is trained
  and integrated; see the [delivery report](../ad-detection-model/reports/PRODUCTION-MODEL.md)
  for results and remaining research.
- [Product feedback](FEEDBACK.md): broader feature/bug backlog, retained without
  asserting that its items are completed. Its companion `website-mock.png` remains here.
- [Previous plans](previous/): historical reference, not active execution instructions.
  The September 12 cleanup archived nine superseded model/acquisition and completed
  diagnostic documents under `previous/2026-09-12/`; their contents were preserved.

Dataset status and preparation instructions live in
[`ad-detection-model/TRAINING-DATA.md`](../ad-detection-model/TRAINING-DATA.md),
not in the historical acquisition prompts.
