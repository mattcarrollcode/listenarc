# Data transfer implementation record

Date: 2026-09-20. This records the initial archive-transfer work and its then-remaining sync gaps. **The subsequent [live sync implementation](LIVE-SYNC-IMPLEMENTATION.md) supersedes those gaps:** remote application, CloudKit and native nearby transports are now implemented. Production schema deployment and physical-device qualification remain explicit release gates. The historical details below describe the archive checkpoint.

## Available in the app

Settings → Your data → Transfer & backup:

- Create an encrypted `.listenarcbackup` and save/share it through Files, iCloud Drive, AirDrop, external storage, or a computer. No ListenArc account is needed.
- Keep the generated recovery key separately. Encryption uses Apple Encrypted Archive with a random 256-bit symmetric key and its authenticated streaming format. The app does not create its own cipher or password derivation scheme, and does not store the recovery key in the archive.
- Choose an archive and enter its key, verify the entire archive, preview show/episode/download counts, and choose how existing episodes are handled. Opening a `.listenarcbackup` from another app reaches the same importer.
- Merge without discarding unrelated local episodes. Explicitly choose to keep existing episode state or use backup state. When using backup state, local annotations absent from the archive are retained. This is a conservative, user-directed archive merge, not automatic field-level synchronization.
- Optionally restore portable settings and listening statistics. Statistics are restored as a baseline, never summed twice. Runtime task mappings, device IDs, developer switches and push/session state are not copied.
- Before applying an import, create an encrypted recovery copy using the imported archive's recovery key. Saved exports and recovery copies remain visible in the transfer screen across app launches, with share, restore and delete actions.

The format explicitly maps all stored scalar fields on Podcast, Episode, AdSegment, Chapter and Annotation, including transcript bytes/checkpoints, analysis provenance, generated/publisher chapters and ledgers, ad evidence/overrides, annotations, queue timestamps, preparation intent, Watch selection, and playback progress. Exact downloaded media is split into 4 MiB content-addressed chunks and reassembled with a whole-file SHA-256 check. Artifact identities are rebound only when their old provenance describes the transferred bytes.

In-progress tasks restart from durable intent/checkpoints with a new generation; another device's running task or hardware-specific backoff is not treated as a live local worker. Existing WatchConnectivity remains in place. The archive honestly reports that Watch changes not yet delivered to the phone may be missing; Watch now reconciles complete playback history and paged membership receipts with acknowledgments; archive capture still does not wait for an offline Watch.

## Data and lifecycle changes

- `LibrarySchemaV1` is frozen and `LibrarySchemaV2` adds sync metadata and per-ad asset identities; mirroring is explicitly disabled with `cloudKitDatabase: .none`.
- Add optional exact-audio digests and portable child IDs without removing existing columns. Backups backfill missing identities before capture. Pipeline preparation hashes unbound audio off the main actor before committing provenance.
- `LibraryIdentity` preserves the library ID on a new-device import; existing-library merges retain their destination identity.
- `LibraryTransferReceipt` makes repeated imports idempotent and lets preference writes replay after a crash. The graph and receipt share the database commit; failure rolls back to the pre-import saved state.
- Snapshot models synchronously and pin audio with hard links, then stream processing off the main actor. Do not copy a live database/WAL or load an entire episode into memory.
- Pause and drain preparation for import. Cancel download waiters and ignore late delegate callbacks by task ID. Prevent suspended queue promotions from becoming permanently stuck admissions.
- Assemble audio in a private staging directory, then move it into the audio directory immediately before the database commit. Old audio is never overwritten; failed commits remove only newly staged files.
- Authenticate and validate archive structure, supported version, record IDs/relationships, timing enums, digest/length limits and audio manifests. Extract only generated filenames/content hashes, never archive-supplied filesystem paths. Reject missing audio rather than claiming a complete backup.
- Reuse verified import chunks when the same archive is selected again. This saves staging writes; encrypted archive validation still reads the complete stream. This is **not** byte-range network resume or a promise of uninterrupted iOS background execution.
- Coordinate file-provider reads so Files/iCloud Drive can materialize an archive before the importer opens it.

The prototype `ReplicaRegister` in LibraryTransferCore preserves causal heads, retains concurrent candidates, lets concurrent removal win, supports causally later explicit re-add, and does not choose playback by maximum position. It now backs per-field persistent registers and a coalescing outbox at the app save boundary. It still does not implement cross-phone record application, artifact selection, queue ordering across replicas, or statistics CRDTs.

## Verification performed

Commands (local outputs under `/private/tmp` are transient):

```sh
CLANG_MODULE_CACHE_PATH=/private/tmp/listenarc-swift-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/private/tmp/listenarc-swift-module-cache \
swift test --disable-sandbox --package-path app/Packages/LibraryTransferCore \
  --scratch-path /private/tmp/listenarc-transfer-build

scripts/test-library-transfer-native.sh

xcodebuild -project app/ListenArc.xcodeproj -scheme ListenArc \
  -configuration Debug -destination 'generic/platform=iOS' \
  -derivedDataPath /private/tmp/listenarc-transfer-derived \
  CODE_SIGNING_ALLOWED=NO build-for-testing
```

- Native archive/register tests cover encrypted round-trip, exact media, recovery keys, truncated/corrupt input, missing files, unsafe extensions, duplicate/future identities, causal rewind, concurrent deletion/re-add, duplicate delivery and merge ordering.
- Native SwiftData harness runs the actual app model, mapping, schema and importer sources. It now also runs actual persistence, retention, playback, automation and feed merge sources, with shims for media probing, audio output, diagnostics and work scheduling. Tests cover attribute inventory, all mapped artifact categories, imported task normalization, repeated imports, independently populated library matching, same GUID across feeds, local annotation retention, commit rollback, preference replay, and migration of an on-disk store built with frozen pre-transfer attributes.
- The app and hosted test target compile against the installed iOS SDK. The current `sdk` tier builds the complete iPhone and Watch products, widgets, complications and hosted test target. The phone simulator tier can temporarily omit the embedded Watch when a Watch runtime is unavailable.
- The follow-up installed the iOS 27 simulator runtime and executes the hosted iPhone suite; current counts and results are in the [implementation report](REPOSITORY-REVIEW-IMPLEMENTATION.md#validation). Actual UI/file-provider acceptance, device playback, WatchConnectivity delivery, background expiration, and 20 GB physical-device measurements remain unqualified. No signing, physical-device installation, App Store upload, or production service change was performed.

## MeshSync feasibility result

The local iOS compile probe was:

```sh
cargo +1.95.0 check --offline --locked \
  --manifest-path ~/dev/meshsync/Cargo.toml \
  -p meshsync-ffi --target aarch64-apple-ios \
  --target-dir /private/tmp/listenarc-mesh-spike
```

It fails in `natpmp-ng` compiling `src/getgateway.c`: the dependency includes `net/route.h`, which is absent from the iOS SDK. This is a concrete **no-go for adopting the current build**, before Swift packaging, protected keystorage and two-device qualification. No sibling-project files were modified. The original simultaneous-online, memory/blob-size and key-lifecycle constraints also still apply.

AirDrop of a complete encrypted archive is the working nearby transfer path in this change. It is not a paired live-sync replacement for MeshSync. An upstream iOS compatibility change or a native nearby transport still needs its own implementation and qualification.

## Remaining work, in dependency order

1. Qualify the implemented logical-artifact retention behavior on devices. Local eviction now retains transcripts/checkpoints, derived results, chapters and corrections. Transcript reuse and ad skipping require matching audio identity; local execution fields are excluded from the sync journal.
2. Build remote record application and semantic reducers on the persisted alias/register/tombstone/outbox foundation. Finish membership epochs, queue ordering, artifact dependencies, annotation conflict presentation and statistics counters. Portable preferences and statistics are currently captured from durable defaults; remote application needs a single authoritative mutation boundary and recovery rules. Archive restores do not transfer the local replica journal.
3. Implement automatic CloudKit with CKSyncEngine, a provisioned private container/custom zone, account isolation, durable engine state, asset staging, retry/quota handling and full-audio policy. **This is not implemented by exporting to iCloud Drive.** CloudKit entitlements have deliberately not been added to this archive-only release.
4. Resolve MeshSync's iOS build failure and then qualify its Swift/Keychain integration, or build an authenticated resumable native nearby session protocol. File sharing already works without an app account, but persistent pairing/background catch-up does not exist yet.
5. Qualify the new Watch reconciliation and bounded storage cleanup on hardware. Transfer settings scoped to destination devices, explicit whole-library replacement and stale-phone-replica recovery remain. The current archive import is a merge; it never erases unrelated destination episodes.
6. Run the physical-device acceptance matrix, large-library capacity/disk/memory benchmarks and failure injection across all lifecycle boundaries before advertising unattended synchronization or production-qualified full-device migration.
