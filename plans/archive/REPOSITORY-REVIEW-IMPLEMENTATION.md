# Repository review implementation

September 20, 2026. Follow-up to the [repository review](../../docs/reviews/2026-09-20-repository-review.md).

This pass implements storage recovery controls, durable artifact retention,
transactional write fixes, complete Watch reconciliation, and repeatable
verification. It also adds the persisted outbound foundation for phone sync.
The subsequent [live sync implementation](LIVE-SYNC-IMPLEMENTATION.md) adds remote
application, CloudKit, resumable files and native paired-device sync. The remaining
work listed at the end of this report describes this earlier checkpoint; consult
the newer report for current service and device qualification gates.

## Implemented

### Transfer storage and recovery

The transfer screen reports bytes in saved backups and unfinished workspaces,
shows each backup's size, and can remove unfinished transfers in bounded batches.
Cleanup invalidates an import preview before removing its chunks, shares the
exclusive transfer lease, preserves completed backups/recovery copies, and avoids
following symlinks. Interrupted archive files are counted as temporary data even
when they are inside a backup directory. No completed backup is automatically aged out.

The [device acceptance procedure](../../docs/TRANSFER-ACCEPTANCE.md) covers interruption,
low storage, file providers, AirDrop, recovery copies, large libraries and Watch
delivery. It specifies measurements and evidence to retain; it does not claim
those physical-device experiments have been completed.

### Shared-state persistence foundation

The archive-era schema is frozen in `LibrarySchemaV1`. The additive V2 schema adds
per-ad audio identity, persisted historical aliases, causal field registers,
membership tombstones, a replica counter and a coalescing outbox. A receipt for
an earlier revision cannot acknowledge away a later edit. Related progress,
transcript/provenance and boundary fields are grouped so those values move together.

The app disables SwiftData autosave and routes explicit saves through `Persistence`.
Library state and its journal changes share the same database transaction. Failed
saves undo staged journal changes. Existing stores are seeded in batches of 16,
using stable-ID cursors and yielding between batches; playback saves inspect dirty
models rather than scanning the entire library. Native tests cover both pre-transfer
and frozen V1 on-disk migrations, a baseline spanning several batches, and a new
installation sharing a store that already contains another replica's baseline.

Portable settings and statistics baselines are captured from durable defaults
during saves and at background entry. This is a recoverable outbound capture,
not a statistics CRDT or a complete remote preference-application design.
Archive restores still exclude local replica journals and device identities.

Retention now evicts local audio while keeping transcript checkpoints, complete
transcripts, detection results, corrections, annotations and chapters. Running
preparation is excluded from eviction. Local file paths and execution/retry state
do not become shared revisions. A newly attached recording always loses the old
digest until its bytes are hashed, even if its filename and enclosure URL repeat.
Both foreground and background attachment use that rule.

Completed transcripts require matching audio provenance before reuse. Individual
ad segments are bound to their recording, so new detection cannot reactivate an
old manual correction against different bytes. The player also checks the identity
of the audio it actually loaded before applying skip segments. Transcript-created
corrections retain the transcript's asset identity.

### Watch reconciliation and recovery

A durable, coalescing outbox sends bounded packets and retries until acknowledged.
Application context is a quick update path; the complete playback history drains
through acknowledged delivery, including records beyond the previous 100-item cap.
Complete membership snapshots use pages and are applied only when every page is
durable and the receiving library is available. Installation IDs, exact acknowledgments, sequence numbers and explicit
reconciliation requests handle reconnects and companion restarts.

Watch deletion intent shares the atomic library index commit and survives offline
periods and relaunch. Explicit selection timestamps distinguish a later re-add
from a retry of the deleted selection. Delayed removals cannot delete a newer
selection. Ads and artwork are bound to the recording and ordered by revision.
File metadata also has revisions, so delayed audio delivery preserves a newer
small-message correction. Use matching iPhone and Watch builds for this protocol.

Outgoing files are pinned with hard links until WCSession finishes reading them.
Incoming audio has a metadata sidecar and is retained on index-write failure, so
activation can replay it. Replacements commit a new filename/index before deleting
the previous copy. Cleanup is bounded and protects active transfers, recent files
and index-referenced audio. A corrupt Watch index disables orphan deletion.

### Save failures and verification

Retention, playback checkpoints/completion, queue membership/reordering, per-show
settings and transcript corrections now use explicit transaction boundaries.
Playback retries a failed checkpoint promptly and does not advance after a failed
completion save. Feed metadata and HTTP validators commit together; a later save
cannot publish failed refresh mutations. Work scheduling follows successful queue
commits.

`scripts/premerge.py` runs diff checks, fast tests, the complete unsigned SDK build,
optional corpus audit, and hosted simulator tests. It saves logs and a JSON receipt,
reports missing prerequisites, and rejects a source identity that changed during
the run. `--without-simulator` is explicitly recorded as incomplete. Signing and
publishing remain separate.

Historical matrix acquisition/inference commands now fail before writing outputs;
the default command renders the preserved report. Quality release gates fail on
missing/malformed evidence and require actual boolean assertions for device and
blind-review coverage. Existing model qualification flags are unchanged.

## Validation

The reproducible full check is:

```sh
LISTENARC_DERIVED_DATA=/private/tmp/listenarc-review-derived \
  python3 scripts/premerge.py --corpus --output /private/tmp/listenarc-plan-premerge-final
```

The final run completed successfully at `2026-09-20T22:13:08Z`, against app source
identity `89a39edb05bf` (build `96.309201627`, working tree based on `9544dc3`).
The app source identity stayed unchanged throughout verification.

| Check | Result |
|---|---|
| Diff/whitespace | Passed |
| Fast tier | 293 passing checks; six explicitly excluded historical pytest cases |
| Unsigned SDK build | Passed for iPhone, Watch, widgets, complications and hosted tests |
| Cached corpus audit | 101 exact-timed pairs, zero errors |
| iOS 27 hosted simulator suite | 300 tests executed, two expected skips, zero failures |

The fast total includes 16 diagnostics Python tests, 105 model/quality Python
tests, 83 pytest cases, 17 Node tests, 20 package tests, 26 native SwiftData tests,
and 26 native feed/Watch tests. These suites overlap with hosted tests; their
counts are not counts of unique behaviors. The two simulator skips are the
physical-device model benchmark and a retained fixture for an older V3 model.
No Watch simulator runtime is installed; the SDK build compiles that companion
and the native harness tests its storage implementation.

The initial simulator run exposed the old destructive-retention expectation.
The updated regression verifies actual audio removal and preservation of all
logical artifacts, while retaining the current episode's audio. A first-run
detection timing assertion also exceeded its unchanged three-second limit
(3.30 seconds); the isolated rerun took 0.59 seconds and the final full run took
0.57 seconds. The initial failed evidence remains in
`/private/tmp/listenarc-plan-premerge`; the final logs and machine-readable
`receipt.json` are in `/private/tmp/listenarc-plan-premerge-final`. These local
artifacts are temporary, so retain them separately if needed for release review.

Native harnesses exercise actual storage and protocol sources with substitutes
for scheduling, audio output and WatchConnectivity. The simulator and native
checks do not establish physical-device transport reliability.

## Work still required for the full sync plan

1. Implement remote record application, historical alias resolution, membership
   epochs, cross-replica queue ordering, artifact dependency validation, annotation
   conflict presentation, and statistics counters. Test convergence across three
   replicas and archive restore/rejoin. The outbound journal alone is insufficient.
   Measure journal storage and checkpoint/initial-seeding cost with long transcripts;
   the current projection serializes a changed episode's portable fields on the main actor.
2. Provision and implement CKSyncEngine/private-zone transport, account isolation,
   durable engine state, asset staging and quota policy after those reducers pass.
   iCloud Drive archive sharing already works; it is not automatic CloudKit sync.
3. Resolve MeshSync's recorded iOS dependency build failure or implement and qualify
   an authenticated nearby transport. No sibling-project code was changed here.
4. Execute the physical-device acceptance and capacity matrix. Independently review
   representative complete audio and audible joins, then attach oldest-device,
   background and exact-export evidence before changing detection qualification.

No release was signed, installed on physical devices, published, or uploaded.
