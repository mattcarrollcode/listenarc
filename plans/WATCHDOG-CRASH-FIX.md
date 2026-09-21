# Feed refresh watchdog fix

September 20, 2026.

## Evidence

All three retrieved iPhone crash reports for TestFlight build `97.984599564`
(16:47:34, 16:47:51 and 16:48:14 Pacific) report FrontBoard watchdog termination
(`0x8BADF00D`). Symbolication against that release's archived dSYM places the
main thread in `FeedRefresh.apply` → `addPodcast` → `Persistence.saveRequired`
→ `LibrarySyncJournal.stage`. Samples stopped in canonical identity lookup,
outbox lookup, and projection lookup. The phone could not handle scene changes
or termination while this synchronous save was running.

Repeated SwiftData fetches included pending changes, rescanning a growing graph
of field/outbox objects. A feed refresh expanded hundreds or thousands of
ordinary episodes into many thousands of journal rows, even with sync off.
The earlier small-library correctness tests did not cover this scale.

## Changes

- Index pending sync rows for the duration of a save and overlay them on
  persisted-only fetches. Newly inserted rows remain visible, failed saves
  retain rollback behavior, and cached objects do not escape the save.
- Defer first-time wire records for large batches. Save the actual library and
  a durable incomplete-baseline flag together, then seed wire records in small
  batches that yield to the main run loop. A concurrent feed insertion causes
  another pass; interrupted work resumes from the durable library.
- Finish pending journal seeding before sending a nearby inventory, receiving
  remote changes, or starting a coordinator sync pass.
- Avoid assigning unchanged episode metadata, chapter inputs, or publisher
  identities during feed refresh.

No user library, downloaded audio, or sync history is discarded. No database
reset or schema replacement is required.

## Validation

All 43 native library tests passed. New tests cover a 1,000-episode feed import,
an unchanged refresh, main-actor responsiveness during seeding, subsequent
playback persistence, and reopening a deferred library after deleting an
unseeded episode. On this development machine the import took 1.07 seconds,
unchanged refresh 0.32 seconds, and longest main-actor pause during seeding
0.14 seconds. These are measured host timings, not physical-phone benchmarks.

A normally Xcode-signed simulator build also successfully opened the app and
Device sync screen, resolving the earlier unsigned/ad-hoc simulator launch
uncertainty.

Full verification passed for source `df247a2e5830`: diff checks, fast checks,
all SDK targets, corpus audit, and 317 simulator tests (two expected skips,
zero failures). The iOS simulator measured a 0.75-second import, 0.27-second
unchanged refresh, and 0.11-second maximum main-actor pause during seeding.
The local receipt is `/private/tmp/listenarc-watchdog-premerge/receipt.json`.

CloudKit management credentials and two-device qualification remain separate
outstanding work from the sync implementation report.

## Release

Fix commit `cca99a0` is pushed to GitHub `main`. The release script successfully
archived and uploaded **1.0 (99.743709742)**, source `df247a2e5830`, to App Store
Connect. Install this build through TestFlight when Apple makes it available;
keep the existing installation and library intact.
