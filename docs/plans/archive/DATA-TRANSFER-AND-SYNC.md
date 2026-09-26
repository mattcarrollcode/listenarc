# Full-library transfer, backup, and device sync

Status: partially implemented; see the [implementation record](DATA-TRANSFER-AND-SYNC-IMPLEMENTATION.md) for delivered archive transfer, validation, the MeshSync iOS build failure, and unfinished sync work. Research date: 2026-09-19; implementation update: 2026-09-20.
Scope: move to a new phone and merge/synchronize devices already in use, without a ListenArc account. The current-implementation inventory below describes the pre-change audit; the implementation record describes subsequent changes. Physical-device qualification remains pending.

## Recommendation

Build one portable, versioned library representation and one set of merge rules, with three delivery paths:

1. **Ship full backup/export and restore/import first.** A `.listenarcbackup` file includes metadata, preferences, preparation artifacts, and the exact downloaded audio. It can be moved through Files, AirDrop, external storage, or a computer. This is the required account-free recovery path and the foundation for testing every later transport.
2. **Add optional CloudKit private-database sync through `CKSyncEngine`.** This is the best fit for routine Apple-device sync when devices are not online together. It requires an Apple Account, but no new ListenArc account. Offer full audio/artifact replication as well as a clearly labeled metadata-only mode. Never describe metadata-only mode as a complete backup.
3. **Prototype MeshSync as the account-free paired-device path.** Adopt it only after the iOS integration, large-library, security, and lifecycle gates below pass. It is promising, but is not a drop-in SwiftData sync layer or an offline backup service. A native nearby transfer is the fallback if the prototype fails.

Keep SwiftData initially, with a substantial logical schema redesign. Do not replace it with MeshSync's SQLite store just to obtain a transport. Do not synchronize the live SQLite file through iCloud Drive. Keep transport state separate from the application's source of truth.

“Without accounts” has two meanings: absolutely no cloud identity (backup files and paired peers), and no additional app registration (iCloud). Support the former even when the user declines the latter. The assumed initial scope is supported Apple devices; Watch remains an explicitly selected companion subset, rather than becoming a full-library replica.

## Current implementation and gaps

The relevant implementation is spread across:

| State | Current source | Transfer/sync consequence |
| --- | --- | --- |
| Podcasts and episode metadata | [`Models.swift`](../../../app/ListenArc/Sources/Models.swift) | Podcast `stableID` and episode `internalID` are UUIDs generated locally. `publisherIdentity` combines a local podcast ID and RSS GUID; two independently populated devices will not necessarily agree. |
| Downloads | [`BackgroundDownloader.swift`](../../../app/ListenArc/Sources/BackgroundDownloader.swift), [`DownloadStore.swift`](../../../app/ListenArc/Sources/DownloadStore.swift) | Audio lives in `Documents/audio`; the database stores filenames and enclosure URLs. Copying models does not copy files. |
| Preparation | `Episode` plus [`EpisodeRepository.swift`](../../../app/ListenArc/Sources/EpisodeRepository.swift) | Transcripts, checkpoints, revision dependencies, analysis provenance, chapter ledgers, retries, and execution status share the episode row. Portable results and device execution state need separation. |
| Ads, chapters, corrections | `AdSegment`, `Chapter`, `Annotation` in `Models.swift` | These lack portable explicit row IDs. Corrections and captured provenance must survive regenerated results. |
| Playback and queue | [`PlaybackPersistence.swift`](../../../app/ListenArc/Sources/PlaybackPersistence.swift), [`PlaybackHandoff.swift`](../../../app/Shared/PlaybackHandoff.swift) | Position/completion live in the database; queue order uses `addedToQueueAt`. Watch handoff uses a separate bounded UserDefaults history and wall-clock/device ordering. |
| Preferences and statistics | [`AppPreferences.swift`](../../../app/ListenArc/Sources/AppPreferences.swift), [`PlaybackStats.swift`](../../../app/ListenArc/Sources/PlaybackStats.swift) | Global options and rolling skipped-ad totals are outside SwiftData. Copying UserDefaults wholesale would also copy device IDs, debug state, and task mappings. |
| Watch | [`WatchLibrary.swift`](../../../app/Watch/WatchLibrary.swift), [`WatchTransfer.swift`](../../../app/Shared/WatchTransfer.swift), [`WatchSync.swift`](../../../app/ListenArc/Sources/WatchSync.swift) | Separate JSON index/audio store, local preferences, deletion exclusions, and progress. Existing transfer is a playback subset, not a full library format. |
| Store setup | [`ListenArcApp.swift`](../../../app/ListenArc/Sources/ListenArcApp.swift), [`ListenArc.entitlements`](../../../app/ListenArc/ListenArc.entitlements) | Five SwiftData model types, identity backfill on launch, no current iCloud capability in the app entitlement file. |

Two especially important correctness gaps:

- `currentAssetIdentity` currently derives from filename and enclosure URL, not audio bytes. An enclosure can serve different dynamically inserted ads on successive downloads. The Watch transfer code already documents this hazard. A portable system needs a content digest and must keep analysis attached to that exact asset.
- `EpisodeRepository` invalidates/removes derived data during audio deletion/reprocessing. Local storage eviction must become distinct from removing the logical artifact everywhere. Otherwise freeing space on one device can destroy the state being preserved for another.

## Options evaluated

| Option | Identity/account | New-phone recovery | Existing-device sync | Assessment |
| --- | --- | --- | --- | --- |
| Full backup file through Files/AirDrop/external disk | No app or cloud account required for local files | Yes, if a complete archive survives | Explicit imports; merge rules required | Required baseline. User-operated, potentially large, and only as current as the export. |
| MeshSync paired peers | Device keys and explicit pairing; no user account | Yes while another complete peer is available | Live convergence while peers overlap online | Conditional choice for account-free ongoing sync. Significant host integration and qualification work. |
| CloudKit + `CKSyncEngine` | Same Apple Account for private database; no ListenArc login | Yes for successfully uploaded state/assets | Asynchronous cloud synchronization | Recommended cloud option; quota, network, and background delays must be visible. |
| Automatic SwiftData + CloudKit | Apple Account | Model data, with additional asset work | Automatic model mirroring | Less code initially, but poor fit for explicit artifact dependencies, selective large files, and common peer/cloud conflict semantics. |
| iCloud Drive documents | Apple Account | Good for versioned immutable archive files | Possible document sync; app must resolve conflicts | Useful archive destination. Do not put an open database/WAL there or use one mutable giant archive as live sync. |
| iCloud key-value store | Apple Account | Small preferences only | Small key/value updates | Cannot hold the library: 1 MB total and 1,024 keys. Keep preferences in the common sync model instead of adding another authority. |
| Native nearby transfer (Multipeer Connectivity or Network framework) | Explicit device pairing, no account | Yes while source is present | Requires app-defined protocol/merge | Good fallback for foreground transfer. Less storage infrastructure than MeshSync, but discovery is not authentication and transport does not supply reconciliation. |
| Quick Start / iCloud or computer device backup | OS-managed; iCloud uses Apple Account | Useful existing baseline | No selective merge of two active libraries | Test compatibility and document it, but cannot be the sole app-level feature. |
| User-hosted WebDAV/NAS/object storage | Usually server credentials or a secret capability | Yes if encrypted snapshots survive | Requires our own log, locking/conflict, and retention scheme | Future power-user destination, not initial scope. “No ListenArc account” does not mean no credentials or server administration. |
| Anonymous encrypted hosted mailbox | Recovery secret/device pairing instead of login | Possible with durable ciphertext and key recovery | Works without simultaneous presence | Technically possible, but creates backend cost, abuse/quota controls, retention and key-recovery obligations. Not an initial choice. |
| OPML / episode links | None | Subscriptions or individual episodes only | No full state | Retain as interoperability tools, never call these a migration backup. |

Apple distinguishes backup snapshots from ongoing synchronization. Quick Start supports direct migration; restoring an OS backup to an already configured phone can require erasing it, unlike an in-app merge. Sources: [Quick Start](https://support.apple.com/en-us/102659), [restore from backup](https://support.apple.com/en-us/118105), [iCloud Backup contents](https://support.apple.com/en-us/108770).

Apple documents that automatic SwiftData cloud mirroring does not support unique constraints or nonoptional relationships; the current model has `@Attribute(.unique)` and nonoptional relationship arrays. It would require schema work even before solving file transfer. Sources: [SwiftData cloud synchronization](https://developer.apple.com/documentation/swiftdata/syncing-model-data-across-a-persons-devices), [iCloud service choices](https://developer.apple.com/documentation/Xcode/configuring-icloud-services), [key-value quotas](https://developer.apple.com/documentation/foundation/nsubiquitouskeyvaluestorequotaviolationchange).

### MeshSync: what exists and what ListenArc must supply

Inspected sibling checkout `../../meshsync`, commit `bd60e3d`. Its current guides, C header, merge implementation, and blob transfer implementation were inspected; historical plans were not treated as current capabilities. This was a source review, not a run of its test gate or a security audit.

- It provides a SQLite document store with signed causal revisions, encrypted payloads/blobs, WireGuard-protected sync, device pairing, LAN discovery, and optional NAT/DERP relay support. Both peers must be concurrently online; push requests a wake but does not store documents for later delivery. See [README](../../../../meshsync/README.md) and [sync guide](../../../../meshsync/docs/SYNC.md).
- The C ABI is the integration boundary. There is no shipped Swift binding, Apple packaging, or production Apple keystore adapter. ListenArc must build/pin an XCFramework, write ownership-safe Swift wrappers, supply a Keychain-backed keystore, and own lifecycle/cancellation. A NULL keystore selects the development plaintext store and must be forbidden in release builds. See [embedding guide](../../../../meshsync/docs/EMBEDDING.md) and [header](../../../../meshsync/crates/meshsync-ffi/include/meshsync.h).
- **Blob limit is 25 MiB**, and document payloads through the C ABI are bounded at 4 MiB. The network helper buffers a complete blob; in-pass retry retains verified offsets in memory, not durable cross-launch partial progress. A typical episode must be split into independently verified application chunks. See header constants and [`blob_transfer.rs`](../../../../meshsync/crates/meshsync-net/src/blob_transfer.rs).
- Default merge is document-level, with an absorbing purge, concurrent upsert over soft delete, then deterministic HLC/counter/device/revision ordering. It is not a semantic merge of listening state or queue edits. Do not store an entire mutable Episode as a single mesh document. See [`sync/merge.rs`](../../../../meshsync/crates/meshsync-core/src/sync/merge.rs).
- Whole-history planning has bounded revision counts/bytes; frequent progress writes can exhaust these without a tested checkpoint/compaction strategy. Chunk metadata also counts toward limits. Benchmark total retained history, not just the size of one sync pass.
- Revoking a device does not automatically rotate the ordinary master content key. Protected content generations and host-maintained checkpoints require deliberate adoption; revoked devices cannot be made to forget already received data. Names/roster/blob metadata are not all encrypted at rest. See [security model](../../../../meshsync/docs/SECURITY_MODEL.md) and [content keys](../../../../meshsync/docs/CONTENT_KEYS.md).

**Decision gate:** demonstrate two physical iOS devices, trusted pairing, production key storage, foreground transfer and restart/resume of 20 GB, bounded memory, convergence after offline edits, and no false completion on partial sync. Demonstrate LAN first, then different networks/DERP. Measure relay cost and wake reliability separately. The project's docs explicitly disclaim external audit, production qualification, and real-device testing; do not inherit assurances it does not make.

Do not change MeshSync's simultaneous-online design or on-disk/wire formats as part of ListenArc integration. If changes to those invariants become necessary, propose them separately in that repository under its ADR rules. Chunking can remain an application-layer format.

### CloudKit: recommended implementation

Use an explicit private custom zone and `CKSyncEngine` adapter over the common records/operations. Keep the local SwiftData configuration explicitly local when adding entitlements, so automatic mirroring cannot accidentally run alongside this adapter.

Persist engine state, CloudKit record system fields/change tags, and pending sends. Handle server-record conflicts by feeding them through the same domain merge rules and resubmitting, not by silently taking the server's entire episode. Engine state updates must follow committed incoming data; a crash must replay safely. Apple assigns persistence and account-change handling to the host: [engine state](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/state-swift.class), [account changes](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/event/accountchange), [Apple sample](https://github.com/apple/sample-cloudkit-sync-engine).

Store audio and larger artifacts as bounded `CKAsset` chunks, with manifests/dependency references in records. Stage asset files until the operation completes, then adopt downloaded files into our own verified blob store. Do not rely on a temporary asset URL as permanent storage. Choose an initial 4 MiB chunk size shared with peer/archive formats; benchmark before freezing v1. Verify native CloudKit asset/request limits in the implementation spike rather than assuming web-service limits apply. [CKAsset documentation](https://developer.apple.com/documentation/cloudkit/ckasset).

Metadata sync is prioritized over audio. Full-library mode uploads all existing exact audio, transcripts, analyses, chapters and durable checkpoints; show bytes remaining and distinguish “library state synced” from “all downloads copied.” An explicit metadata-only mode can save quota, but reports that existing audio is not recoverable through that mode. Paired transfer can fill missing content by digest without redownloading from the publisher.

Handle quota exhaustion, throttling/retry-after, no network, account unavailable, deleted zones, expired change tokens, partial batch failures, and app termination. Never evict the only local copy because an upload was merely queued. Show pending/failed bytes and an export alternative. Private storage capacity is a user-facing constraint; measure representative libraries before setting defaults.

On sign-out/account switch, stop the adapter and segregate its tokens, remote IDs, and pending work by account/library. Keep a recoverable local library, but never automatically upload the previous account's library to a new account. Require an explicit library connection/import choice. Disabling sync must not silently delete either copy.

Do not promise application-controlled end-to-end encryption merely because CloudKit is private. The initial cloud option must accurately disclose its platform security model. If provider-blind storage becomes a requirement, add reviewed client-side encryption and a recovery-key flow before making that claim; possession of ciphertext alone does not restore lost keys.

## Portable data model

### Keep storage local; redesign ownership and identity

Add versioned SwiftData schemas/migrations and a `LibraryRepository` mutation boundary around all user and pipeline writes. Extend the existing episode repository rather than replacing every view at once. The domain change and its outbox operation must commit in the **same local transaction**. Incoming operations, deduplication markers, and materialized state likewise commit together. Files are staged first and become visible only after verification and a recoverable database commit.

Proposed logical entities (names are illustrative):

| Entity | Portable fields / responsibility |
| --- | --- |
| `Library` | Library UUID, format/schema versions, checkpoint epoch. Independent of Apple account and device installation. |
| `PodcastRecord` / `IdentityAlias` | Stable ID, feed URL aliases, RSS metadata, follow/unfollow intent, per-show preferences. |
| `EpisodeRecord` | Stable ID, feed-scoped GUID aliases, publisher metadata and enclosure history. |
| `MediaAsset` / `BlobManifest` | SHA-256 of exact bytes, length, media type, measured duration, ordered chunk digests/lengths; source URL is provenance, not identity. |
| `TranscriptArtifact` | Immutable revision, asset digest, language/engine/timebase versions, content digest, complete flag or valid checkpoint boundary. |
| `AnalysisArtifact` | Asset and transcript revision, detector/model/policy/release identities, generated time, complete immutable segment set. |
| `ChapterArtifact` | Source precedence, asset/analysis/transcript dependencies as applicable, publisher/embedded/generated chapters and generation ledger. |
| `Correction` / `Annotation` | Stable IDs, edits/tombstones, original bounds, captured asset/transcript/release, user overrides independent of generated segments. |
| `PlaybackState` | Episode/asset, listening session, position, played/unplayed intent, causal revision and author. |
| `QueueEntry` | Stable entry ID, episode, ordering token, membership/move revision and removal tombstone. |
| `PreparationIntent` | Requested result, explicit priority, scope/target devices, revision; distinct from a running task. |
| `Preference` / `Statistics` | Allowlisted typed preferences; per-device counter components or identified skip/undo events. |
| `SyncOperation` / `Outbox` / `Inbox` | Operation UUID, author installation, counter, causal context, format version, payload; dedupe and per-transport delivery state. |
| `LocalAsset`, `LocalJob`, `TransferSession` | Device-only paths, verified chunks, execution generation, task IDs, retries, leases and local readiness. |

Retain existing UUIDs during migration. On importing an independently populated library, reconcile podcasts using conservatively normalized feed URLs and known redirects/aliases, then episodes by canonical podcast plus exact publisher GUID. Do not strip tokens from private feeds or merge by title/date alone. Missing or contradictory GUIDs need conservative aliases or a reviewable duplicate, not guessed deletion. Persist the resulting ID mapping and rewrite queue, artifact, playback and annotation references atomically. For two peers, choose a deterministic canonical ID among proven aliases so opposite import order converges.

Use explicit IDs for ads/chapters/annotations; SwiftData `persistentModelID` is not a wire identity. Keep generated segment sets immutable and map user overrides to their source artifact/segment. Preserve old analysis when a new one arrives until dependency validation selects an active revision.

### What “entire state” means

- Copy subscriptions (including unfollowed shows retained by queued episodes), feed metadata, every stored episode, queue order, playback progress/completion, global/per-show settings, skipped-ad statistics, manual corrections and annotations.
- Copy **exact downloaded audio**, complete/partial transcripts, detected ads/evidence/provenance, publisher/embedded/generated chapters, and compatible chapter ledgers/checkpoints. Preserve artifact dependency chains, not just visible text.
- Copy preparation requests and explicit priorities. Completed valid work is immediately reusable when its required bytes are present. A transferred `.transcribing` flag cannot mean a worker is running on the destination: reconstruct pending work from intent and verified checkpoints, with a fresh generation. Device-specific failures/backoff are retained only as historical diagnostic information where useful, not as permanent blockers on a capable new device.
- Preserve download selections and Watch selection/exclusion intent, with explicit target mapping when replacing a phone. Local storage policies can differ on an additional device. Persist portable preferences in the database; use UserDefaults only as a local UI/cache mirror if necessary.
- Refresh local notification registrations, URLSession tasks, background task registrations, permissions, hardware/model caches, widget snapshots and active playback sessions. These are runtime/platform state, not transferable live processes. Keep useful UI preferences in a restore-only allowlist; do not synchronize debug switches.
- Generate a fresh installation identity and new device private keys on each destination. Never clone a peer identity, push token, sync cursor, or task mapping from a backup. Secret feed URLs are sensitive library data and must be protected with the archive; external credentials, if introduced, need an explicit secure credential migration policy.
- Before exporting, request pending Watch progress and deletion changes. Report an unavailable Watch as not recently reconciled; the phone cannot export state it has never received. Retain WatchConnectivity and adapt its messages to the same IDs/revisions. Do not promise a complete iPhone library can be recovered from today's Watch subset.

### Merge rules to freeze before implementing adapters

| Area | Rule |
| --- | --- |
| Common ordering | Causal successors win. For truly concurrent scalar edits use bounded HLC plus author/counter/operation ID tie-break; preserve conflict candidates where user data would otherwise disappear. Reject/quarantine invalid future clocks. Do not use transport arrival order. |
| Follow/preferences | Merge independent fields, so a playback-rate edit cannot overwrite a concurrent follow change. Explicit unfollow is a durable operation, not absence from an export. |
| Playback | Latest causally ordered listening action, never maximum position. Intentional rewind/replay and mark-unplayed propagate. Keep per-session candidates for concurrent offline listening; deterministic winner for resume, with another-device resume choice if needed. Never seek an actively playing device automatically. Position/skip timing requires a matching asset digest; unknown identity is not proof of a match. |
| Queue | Ordered entries with deterministic position tokens and independent membership revisions. Moves commute for different entries; ties break by entry ID. Concurrent removal wins over a stale move; a causally later explicit re-add creates a new membership generation. |
| Preparation | Sync intent and immutable outputs; local workers decide readiness. Default additional devices fetch available results before recomputing. Cross-device work coordination is best effort, so duplicate computation must be harmless. |
| Generated outputs | Select only complete compatible dependency sets. Preserve alternate valid revisions; select deterministically by explicit policy/version and revision tie-break, not arrival or wall time alone. Stage partial sets until all dependencies arrive. Preserve publisher > embedded > generated chapter precedence. |
| User corrections | Stable independent records; later regeneration cannot overwrite them. Conflicting boundary edits retain candidates for review. Never blindly apply a correction to different audio bytes. |
| Deletion | Distinguish unfollow, queue removal, local download eviction, and “remove from library everywhere.” Use logical tombstones/causal context. Background refresh cannot resurrect deleted intent. Restore is a deliberate new operation, not a stale upsert. |
| Statistics | Merge identified events or per-device positive/negative counter components idempotently. Do not add duplicated exported daily totals. Import old totals as a single identified baseline. |

Tombstones cannot expire merely because time passed. Compact only after the supported replicas acknowledge a checkpoint, or retire old replicas into a new epoch requiring full bootstrap. An ancient device/backup must not resurrect deletions. Preserve explicit recovery snapshots separately from live tombstones.

MeshSync's native document precedence differs from several of these rules. Use immutable application operations/checkpoints as mesh documents and reduce them in ListenArc, or prove that a smaller per-field encoding preserves every rule. Do not pretend a transport winner implements the domain reducer. The same operation IDs pass through cloud and mesh unchanged, preventing echo loops. Stage rollout with one ongoing sync adapter at a time; enable simultaneous adapters only after bridge/idempotence tests pass.

## Backup and transfer protocol

1. Offer “Move/copy everything,” “Merge with this library,” and a separately labeled lightweight export. Full transfer is the default for replacing a phone; merging is non-destructive by default on an existing device. Preview counts, conflicts, total bytes and destination free-space requirements before import.
2. Capture a consistent generation: checkpoint playback, briefly serialize mutations, record a manifest/revision watermark, and pin immutable files. Then release the writer while streaming those pinned files. Do not copy an open SQLite/WAL pair or read a changing transcript halfway through export. New changes after the watermark can be sent as a final delta in live transfer.
3. Package a versioned manifest, logical records/operations, and deduplicated content chunks. Encrypt archives by default using a reviewed authenticated streaming format and a passphrase/recovery key; store algorithm/KDF version and bounded parameters. Verify manifest authenticity as well as chunk digests. Loss of the recovery secret must be explained at creation time. Avoid inventing a cryptographic protocol.
4. Bound record sizes, nesting, counts, decompression ratios and total expanded bytes; reject path traversal, symlinks, duplicate/conflicting manifests and unsupported future formats. Validate numeric timestamps, relationships, digest/length matches and enums before activation.
5. Stage incoming chunks under protected storage and persist a verified-chunk bitmap. Resume by manifest ID plus digest, not arbitrary byte offsets. Stream reassembly to a local playable file; never load an entire episode/archive into memory. A complete verified 4 MiB chunk is the initial durable resume unit.
6. Preflight space for source/destination staging, final playable audio, and any temporary duplication. Protect pinned/exported/importing blobs from the existing orphan sweeper. Garbage-collect abandoned sessions only after a grace period and reference checks.
7. Import into an isolated staging library or recoverable transaction sequence. Do not publish a half-imported graph. Metadata may be visible during live sync, but “downloaded” and “ready” become true only after local file verification and dependency validation. Failures leave the existing library usable.
8. Provide a completion receipt listing metadata/artifacts/audio verified, missing items and source watermark. Missing/corrupt files block the “full transfer complete” claim; a user may explicitly accept an incomplete transfer. Never delete the source as part of successful copy.
9. Keep versioned backups with retention independent of live sync. Sync propagates mistakes/deletions; it is not by itself protection from them. Expose last complete backup separately from last sync.

For nearby sessions require encrypted transport, short-lived invitation plus authenticated key/fingerprint confirmation, explicit receiving-device consent, cancellation, and peer revocation. Native Multipeer Connectivity supports nearby file/resource exchange but disconnects sessions when the app backgrounds; plan foreground copy and durable reconnect, not uninterrupted background transfer. [Apple documentation](https://developer.apple.com/documentation/multipeerconnectivity).

## Migration and implementation sequence

Effort labels are relative, not delivery-date commitments. Each phase produces a usable or decision-making increment.

### Phase 0 — inventory and feasibility (small/medium)

- Enumerate every durable model field, UserDefaults/AppStorage key, file directory and Watch-only datum into an export classification test fixture. Audit backup exclusions and test existing Quick Start/computer-backup recovery on physical devices.
- Measure real metadata/audio/transcript sizes and episode counts; define small, typical and 20 GB stress fixtures.
- Prototype CloudKit record/asset round-trip and MeshSync Swift/Keychain/4 MiB chunk round-trip. Validate iOS signing, network permissions/Bonjour declarations, background expiration and actual memory behavior. Do not require a VPN entitlement merely because MeshSync uses userspace WireGuard; determine required capabilities from the integration.
- Deliver a go/no-go note for MeshSync and measured chunk-size recommendation. If it fails, choose native foreground nearby transfer without blocking backup delivery.

### Phase 1 — identities, artifacts and mutation boundary (large; prerequisite)

- Introduce versioned schemas and repository operations; audit direct writes in Player, Automation, feeds, views, preparation, Watch sync and deletion paths.
- Backfill IDs, aliases, explicit child IDs and provenance. Hash existing audio incrementally outside the main actor, reuse paths initially, and maintain legacy identity mappings until validated. Never mark legacy artifacts byte-bound without establishing their source asset.
- Split portable artifact/intent state from local availability/jobs. Preserve old columns as compatibility projections while consumers migrate. Move portable preferences/statistics behind the same boundary.
- Add outbox/inbox and domain reducer. Prove a committed local mutation cannot be lost between state save and sync scheduling.
- Before destructive schema changes, create a verified local recovery snapshot. Migration is restartable and reports counts/hash coverage; retain the original store until validation passes. If interrupted, resume or reopen the old library rather than replacing it with an empty one.

### Phase 2 — full archive export/import (medium/large; first user release)

- Implement the format, encryption, consistent export, Files/share-sheet integration, staged restore, merge preview and completion receipt.
- Ship full-state round-trip without a cloud account and offline playback immediately after import.
- Support explicit replacement with a retained pre-import recovery copy. Old backups are upgraded through format migrations; future unsupported formats fail safely.

### Phase 3 — ongoing sync (large)

- Ship optional CloudKit adapter, account isolation, metadata/artifact dependency staging, full audio mode, status/retry UI and quota handling.
- Integrate selected nearby adapter for foreground migration; if MeshSync passes, add persisted pairing and manual “Sync now,” followed by carefully bounded opportunistic sessions.
- Keep background work opportunistic; foreground reconciliation is the reliable catch-up path. No guarantee that suspended iPhones are continuously reachable.
- Add Watch event reconciliation/selection migration and regenerate widgets/CarPlay projections after import.

### Phase 4 — qualification and recovery (medium/large)

- Test multi-device convergence, transport bridging, old-device retirement, compaction, lost-phone restoration, peer revocation/key lifecycle and supported schema-version interoperability.
- Measure large-library memory, battery, disk amplification, initial transfer time and incremental sync latency on supported low-memory hardware. Publish measured limits before enabling full audio sync broadly.
- Roll out behind separate transfer/cloud/mesh feature flags. Disabling an adapter preserves local data and export. Diagnostics include counts, byte totals and structured errors, not feed URLs, transcript text, keys or library contents.

### When a database replacement becomes justified

Prefer additive SwiftData work first. A custom CloudKit adapter does not require CloudKit-compatible SwiftData schemas because it does not use automatic mirroring. MeshSync remains a replication store/outbox target, with one-way imports through the repository, not an unrelated second mutable library.

Reconsider SQLite/GRDB or a MeshSync-authoritative store only if the prototype cannot provide atomic state+outbox writes, acceptable migration behavior, bounded large-library queries, or reliable projections in SwiftData. Record the failing evidence and compare total cost, including replacing `@Query`, relationships, repository transactions, Watch integration and tests. If MeshSync becomes authoritative, SwiftData must be a rebuildable read projection with no independent writes. Do not maintain two competing sources of truth.

## Required acceptance tests

- Full populated-library export/import compares normalized state and all blob digests: podcasts, queue, exact audio, transcript words/times, ads/evidence, corrections, chapters/ledger, preparation intent, playback and preferences/statistics. Disconnect networking and verify playback/skipping/transcripts without any reprocessing.
- Two independently populated devices following the same feed converge without duplicate episodes; same GUID in different feeds stays distinct; redirects/private-feed URLs and ambiguous identities are covered.
- Two different audio responses from the same enclosure never share ad/chapter/position timing without verified identity. Losing audio availability never silently implies a fresh download is interchangeable.
- Offline rewind versus forward listening, replay versus completion, concurrent queue moves/removal, unfollow versus refresh, annotation versus reanalysis, and local eviction versus remote retention have deterministic expected outcomes.
- Interrupted transcript/chapter work imports as a compatible resumable checkpoint or preserved but nonresumable artifact; it never claims a remote task is running. Stale generation callbacks cannot overwrite imported results.
- Kill the process at every staging/commit/checkpoint boundary; corrupt/missing chunk, full disk, cancellation and repeated import preserve the existing library and resume without duplicating data. Include malformed hostile archives and newer format versions.
- Restart a 20 GB transfer and resend only missing verified chunks; record peak memory and disk usage. Test mesh payload/history limits and prove compaction does not erase correction/deletion semantics.
- CloudKit offline, quota, account switch, change-token reset and partial asset uploads cannot leak libraries between accounts or report a complete backup prematurely.
- Watch unavailable during export is disclosed; later Watch progress merges once. New-phone restore has a fresh installation identity, no cloned URLSession/push/peer state and no doubled statistics.
- Old backups/offline devices cannot resurrect tombstoned state; explicit restore/re-add still works. Recover from retained snapshots after a synchronized accidental deletion.

## Decisions carried into implementation

Proceed with full local archives plus optional iCloud, and gate MeshSync adoption on the prototype. Start with 4 MiB chunks and one active ongoing-sync adapter, subject to measured validation. New-phone full transfer includes all existing downloads; additional-device sync offers an explicit storage policy. Do not remove the account-free export path even if CloudKit proves successful.

The remaining product choices are defaults for cloud audio retention/cellular use, whether simultaneous cross-account peer/cloud bridging is exposed, and whether application-controlled end-to-end cloud encryption is a launch requirement. These do not block the identity/artifact redesign or full archive work; do not silently decide them by enabling a transport.
