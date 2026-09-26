# Live library sync implementation

September 20, 2026. This supersedes the phone-sync implementation gaps in the
[archive report](DATA-TRANSFER-AND-SYNC-IMPLEMENTATION.md) and
[repository follow-up](REPOSITORY-REVIEW-IMPLEMENTATION.md).

The app implementation now includes CloudKit sync and native paired-device
sync. Neither path requires a ListenArc account. CloudKit uses the user's Apple
Account; nearby sync requires no account or internet service. Production
CloudKit schema deployment and physical-device qualification remain release
gates, rather than being represented as completed by local tests.

## Delivered behavior

**Settings → Your data → Device sync** offers Off, iCloud, or Nearby devices.
Sync starts off. Enabling it explains the bidirectional merge. Full downloads
and Wi-Fi-only transfer are the defaults; metadata-only transfer is available.
The two transports are exclusive so enabling nearby sharing cannot silently
bridge a private iCloud library into another account.

Shared state includes subscriptions and episode metadata, queue membership and
order, playback position and completion, preparation intent, complete and
partial transcripts, transcription/analysis provenance, detected ads and their
evidence, manual corrections, annotations, chapters and their ledgers, shared
settings, and listening statistics. Exact downloaded audio is transferred in
verified 4 MiB chunks. Running tasks, local filenames, device retry/thermal
state, CloudKit cursors, secrets, and installation identities stay local.

Incoming metadata can appear before all audio arrives. A replacement prepared
result waits if it would overwrite an existing download with different bytes.
Adoption uses a new filename, whole-file digest validation and a short database
transaction; existing files are never overwritten. Playback protects its active
episode. Preparation workers are drained before applying changes, then resume.
Automatic preparation gives incoming prepared downloads a bounded head start;
an explicit Prepare action still works when the other device is unavailable.

Controls show pending changes/files, transferred bytes, local catch-up times,
errors, trusted devices, and concurrent playback/preparation/correction choices.
Pause keeps received chunks. Resume requests missing chunks. Removing a nearby
device closes its session/listener and removes its key. Clearing the transfer
cache requires paused sync and leaves the app's library/downloads intact.
Encrypted archive transfer and pre-import recovery copies remain available.

## Storage and merge design

- SwiftData remains local (`cloudKitDatabase: .none`). Additive schema V3 adds
  local projections, canonical identity links, and durable transport/inbox state
  to the existing field/register/outbox tables. V1 and V2 store migrations are
  covered by on-disk tests.
- Both transports use the same validated causal registers. Repeated delivery
  is idempotent. Membership epochs and retained tombstones prevent old devices
  from resurrecting removed shows, episodes, or queue entries. An explicit
  later re-add creates a new membership. Intentional rewind is not replaced by
  a maximum-position rule. Concurrent candidates remain available for review.
- Untouched settings and unplayed episodes begin with baseline priority, so a
  newly populated phone cannot override existing preferences or listening
  progress. Binding an audio digest preserves the original playback intent's
  timestamp; an explicit rewind still publishes a new intent.
- Current exact feed URL and parent-scoped GUID matches unify independently
  populated libraries while preserving local UUIDs used by playback/jobs/Watch.
  Ambiguous or reused historical identities fail rather than overwriting a
  different episode. Wire identity links propagate with the records.
- Last-applied local projections prevent an unrelated playback checkpoint from
  reasserting old preparation data while a newer remote result awaits audio.
  A prepared register carries its transcript, analysis, ads, chapters and
  provenance together. Independent correction records preserve user edits.
- Queue membership and position are separate. A concurrent move cannot undo a
  removal. Equal queue timestamps have the same publisher-identity tie-break on
  phone, playback, widgets, CarPlay, scheduling and Watch transfer.
- Statistics use per-author positive/negative monotonic counters, merged by
  component maxima. Archive baselines retain their identities across restores;
  repeated imports or deliveries do not add the same total twice.
- The incoming registers and a pending-materialization marker commit before
  acknowledgment. Preferences use a replay marker because UserDefaults is a
  projection outside the SwiftData transaction. Save failures roll back.
- Device-only Keychain identity plus an excluded-from-backup installation marker
  prevent restored phones or reinstalled apps from reusing an old author/counter
  pair. A missing local counter rotates identity and revokes old local pairings.
- Inventory and bootstrap paging explicitly use lexical sorting. Foundation's
  natural string ordering is incompatible with the keyset cursor comparison and
  was caught by the actual encrypted transport test.

## CloudKit

`CloudLibrarySync` uses `CKSyncEngine`, the private database in
`iCloud.app.listenarc`, and custom zones `ListenArcLibrary-v1` and
`ListenArcContent-v1`. Metadata changes use the engine's subscription, tokens
and scheduling. Content is immutable, content-addressed `CKAsset` data fetched
only when referenced. Large metadata payloads use the same chunk store.

Engine serialization, record system fields, pending payloads, server receipts
and unresolved incoming payloads persist in account-scoped local rows. Incoming
payloads are durable before an advanced cursor can be saved. An intake/save
failure invalidates that engine and preserves the last durable cursor.
Server-record conflicts are merged and resubmitted. Exact-revision receipts
cannot acknowledge a newer local edit. Subsequent uploads use the outbox rather
than rescanning every transcript.

Account sign-out/switch disables sync and keeps local data. Uploading that data
to another account requires enabling sync again. External zone removal pauses
the connection; **Reconnect iCloud** explicitly authorizes a full check and, if
necessary, reupload. Quota, network and permission errors are visible and
retryable. Missing audio on a metadata-only source does not block other records.
Foreground catch-up, remote notifications and bounded background refresh are
wired in; iOS determines when background execution is available.

The project declares CloudKit, APNs and remote-notification capabilities. Debug
uses the development CloudKit environment; Release and App Store export select
production explicitly. A development build was signed and its signature and
CloudKit/push entitlements were checked. Nothing was installed on the physical
phone. At the user's request, implementation commit `56b6664` was pushed to
GitHub `main`, and `scripts/release.sh` successfully archived and uploaded
version **1.0 (97.984599564)** to App Store Connect. Upload does not establish
CloudKit server readiness or physical-device qualification.

Schema source: [app/CloudKit/Library.ckdb](../../../app/CloudKit/Library.ckdb).
Tooling: [scripts/cloudkit-schema.sh](../../../scripts/cloudkit-schema.sh).

### Provisioning and production handoff

After local credential setup, `cktool get-teams` reports **“Session has expired
or is invalid. A new management token may be required.”** Server-side schema
validation/import/promotion remains blocked by developer authorization. Generate
a replacement management token in CloudKit Console and save it locally; do not
commit a token or paste it into a report:

```sh
xcrun cktool save-token --type management
scripts/cloudkit-schema.sh export development
# Inspect the export and preserve any existing unrelated types/fields before import.
scripts/cloudkit-schema.sh validate development
scripts/cloudkit-schema.sh import-development
```

Confirm the `iCloud.app.listenarc` container is associated with `app.listenarc`
under team `DDVFBD62K8`. Review the development schema and run the two-device
CloudKit cases below before deploying the schema to production in CloudKit
Console. Then run `scripts/cloudkit-schema.sh validate production` and verify a
distribution-signed build's environment. The helper never resets a container,
deletes user records, or promotes a production schema automatically.

Apple's [CKSyncEngine sample](https://github.com/apple/sample-cloudkit-sync-engine)
and [cktool/schema workflow](https://developer.apple.com/videos/play/wwdc2021/10118/)
describe the corresponding account/container and schema setup.

## Nearby transport

Native Network framework replaces the proposed MeshSync dependency. The sibling
checkout was left unchanged; its previously recorded iOS dependency failure
still makes it unsuitable for direct inclusion. Apple recommends Network for
new work after [Multipeer Connectivity's deprecation](https://developer.apple.com/documentation/technotes/tn3213-moving-from-multipeer-connectivity-to-network-framework).

Each invitation contains a random 256-bit TLS pre-shared key and a pairing ID.
The UI offers a QR code, share action, and paste field. Invitations expire after
ten minutes and bind to one authenticated installation. Accepted peer identities
and keys persist in device-only Keychain items. Bonjour advertises opaque
pairing/service identifiers, never the key or feed information. TLS 1.2 PSK uses
Apple's networking implementation; the code does not implement a custom cipher.

The protocol has bounded, length-prefixed control/data frames, paged inventories,
exact record receipts, sequential requests, connection deadlines, cancellation,
and missing-chunk requests. Both directions run over the authenticated session.
Verified chunks survive disconnect/relaunch. Pairing does not depend on an app
account, a relay or a backend. Both apps must be open/reachable; foreground
activation reconnects. Local Network permission and Wi-Fi are required. There
is no promised continuous LAN service while iOS suspends the app.

## Verification and remaining qualification

Local tests exercise three independently populated libraries, conflicting edits,
queue remove/move/re-add, causal deletion and protected playback, failure rollback,
pending audio versus local saves, lexical multi-page delivery, V2→V3 migration,
and payload-revision validation. The actual Network/TLS implementation exchanges
two independent test databases, a chunked transcript, chapters, ad overrides,
annotations, progress and exact audio. A preexisting 4 MiB chunk is not sent
again, and a different pairing key cannot establish a session.

Final stable-tree verification passed on September 20 at 23:31 UTC for app
source `764a960c2a48`: diff checks, fast checks, all SDK targets, corpus audit,
and simulator tests. The simulator executed 315 tests with two expected skips
and zero failures. The native library harness passed all 41 tests, including
fresh-phone defaults/progress and actual TLS transfer. The receipt and logs are
at `/private/tmp/listenarc-live-sync-premerge-final/receipt.json` on this machine.
The final development build also signed successfully; strict signature checking
confirmed the expected CloudKit container, Development environment, and APNs.
SDK compilation and native loopback tests do not establish real CloudKit
delivery, Bonjour discovery/privacy prompts, or background behavior between
phones.

A standalone simulator UI check was inconclusive: the unsigned verification
app could not access Keychain (`-34018`), and a separately ad-hoc signed copy
failed to launch. The simulator test suite passed, but the settings UI still
needs a smoke check in a normally signed installation.

Remaining qualification follows [docs/TRANSFER-ACCEPTANCE.md](../../TRANSFER-ACCEPTANCE.md):

1. Provision/validate/promote the CloudKit schema with developer authorization.
2. Run two signed phones through CloudKit and nearby discovery, offline edits,
   account switch, revocation, force-quit/relaunch, background expiration, quota,
   low disk and interruption cases. Only one physical iPhone was available here.
3. Measure 20 GB transfers, initial journal seeding, subsequent progress-only
   sync cost, peak memory/disk and responsiveness on the oldest supported phone.
4. Qualify the existing Watch reconciliation and detection model independently.

Tombstones and old content are retained conservatively; no age-based history
pruning can resurrect data from an offline device. Sync caches duplicate some
download bytes and can be cleared while paused. Server content garbage collection
and explicit replica-epoch compaction are future capacity work. Limits are
explicit: 16 nearby pairings, 128 causal authors per register, 100 GB per content
manifest, and bounded metadata/frame sizes. These are not claims of unlimited
history or production capacity qualification.
