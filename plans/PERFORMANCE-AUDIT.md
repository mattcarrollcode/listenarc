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
`<beta-group>`. External availability remains subject
to Apple's beta review. Release log: `/private/tmp/listenarc-release-e674f77.log`.
