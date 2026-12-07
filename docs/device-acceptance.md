# Device acceptance

What simulators cannot show, checked on real devices before a public build:
the device matrix below, then the backup, sync and Watch transfer cases. This
is a procedure, not a test report; record results with the build hash
(Settings → About → Commit) and evidence. Native tests cover storage
transactions and transport contracts; they do not exercise delivery, file
providers, background expiration or audio playback on hardware.

## Device matrix

Run on the oldest and the newest supported iPhone, with a paired Apple Watch,
on the candidate build. Each row passes when playback, skipping and progress
behave as on a desk with Wi-Fi.

| Area | Check |
|---|---|
| Upgrade | Install over the current TestFlight build: library, model, Watch copies and settings survive. A clean install reaches Home after the welcome screens. |
| Structure model | First use verifies and compiles the model; record seconds per 4K window on the GPU (app open) and the CPU (background), peak memory, energy and heat for one 60-minute episode. |
| Overnight charging | Leave the phone on the charger overnight with a prepared Queue. Read Settings → Advanced → Background history and a diagnostics export: do processing tasks launch? If none do, check `BackgroundWork.submitProcessingRequests`, its network requirement, and whether iOS deprioritizes the app. |
| Limited phones | Without speech assets, and with a non-English episode: each says why clearly, and nothing stays "Preparing". |
| Accessibility | VoiceOver through Home, an episode, Now Playing and Settings; the largest Dynamic Type size; Reduce Motion; Increase Contrast. |
| Apple Watch | Send, play offline, skip an ad, delete on the Watch, reconnect. |
| CarPlay | In a car: browse, play, skip forward and back, a skipped ad, a phone call during playback. |
| Audio routes | AirPlay, Bluetooth headphones, wired; route changes pause as expected. |
| Interruptions | Incoming call, Siri, alarm; lock-screen and Control Center controls. |
| Offline | Airplane mode: downloaded episodes play and skip; feeds fail visibly and recover. |
| Low storage | Under 1 GB free: downloads stop with a clear message; nothing already downloaded is lost. |
| Large library | 500 episodes: Home, search and Settings stay responsive; launch time recorded. |

## Transfer, sync and Watch cases

### Record the environment

Use two iPhones and a paired Watch, running matching builds. Record the source
hash from Settings, device models, OS versions, free storage, library size, and
the archive's snapshot ID. Use a separate test library. Keep the backup and its
key in separate safe locations before interruption experiments.

Run both a normal library and a library with at least 20 GB of exact downloads.
Include partial transcripts, prepared episodes, corrected ads, generated and
publisher chapters, played episodes, deliberate rewinds, queue reordering,
per-show settings and statistics. Record expected values before starting.

### Acceptance cases

| Case | Action | Required result after relaunch |
|---|---|---|
| Empty destination | Export, AirDrop and restore on the second phone | All portable state and exact download hashes agree; no old task is shown as running |
| Existing destination | Import with each conflict choice | Unrelated episodes survive; conflicting aliases fail visibly; selected episode state agrees |
| File providers | Import from Files and an evicted iCloud Drive document | Provider materialization completes before verification; no premature success |
| Interrupted export | Terminate during pinning, chunk creation and archive writing | Library stays intact; unfinished storage is visible and removable |
| Interrupted import | Terminate during validation, recovery creation, assembly, and after commit | Retry succeeds or receipt identifies the completed import; no mixed audio/analysis |
| Recovery copy | Restore the before-import copy using the import key | The previous state is recoverable, including exact audio |
| Low space | Exhaust test-device free space before each write boundary | No file referenced by the previous library is replaced or deleted; errors allow retry |
| Corruption/key | Wrong key, modified archive and truncated archive | Rejected before database mutation |
| Local retention | Evict played audio, export and restore | Transcript, checkpoints, ads, corrections and chapters remain; new streamed bytes use no old skip times |
| Playback conflict | Listen offline, finish, then deliberately rewind | Latest listening action wins after exchange; stale acknowledgments do not erase it |
| Large Watch history | Reconcile more than 100 listening records and more than one receipt page | Every record arrives; membership changes only when a complete snapshot is received |
| Watch staging crash | Terminate after file callback staging but before index commit | Sidecar replay adopts the exact audio on activation; no false receipt |
| Watch deletion | Delete offline, relaunch, reconnect, then reselect on phone | Deletion survives; old retries/removals cannot undo the new selection |
| Watch replacement | Delay ads/artwork/removal messages until a new asset/selection is installed | Old messages leave the replacement untouched |
| Reinstall/reconnect | Reinstall the companion with test data, reconnect both directions | Full reconciliation repairs membership; old installation packets are ignored |
| CloudKit first sync | Enable on two signed phones using the same test Apple Account | Current subscriptions, artifacts, settings and exact media converge; pending status stays visible until locally complete |
| Existing independent libraries | Subscribe to the same feed separately, then enable sync | One logical show/episode per publisher identity; unrelated shows and corrections survive |
| Concurrent playback/queue | Rewind, finish, remove and reorder while devices are apart | Causal edits converge; a move does not undo removal; conflict choices propagate |
| CloudKit account switch | Sign out/switch accounts while writes are pending | Sync stops; local data remains; new-account upload needs explicit enablement |
| CloudKit external reset | Remove the test cloud library, reconnect a stale phone | No silent resurrection; explicit Reconnect controls reupload |
| CloudKit quota/network | Exhaust test-account quota; toggle Wi-Fi/cellular and connectivity | Errors remain visible, uploads retry, metadata/files never falsely report complete |
| Nearby discovery | Pair via QR/share/paste on local Wi-Fi; test Local Network permission denied/allowed | Invitation expires after ten minutes; only the paired identity authenticates; permission recovery works |
| Nearby revocation | Remove a trusted device during transfer, then reconnect it | Existing connection closes; revoked secret cannot reach a listener; received copies remain on the other device |
| Interrupted live files | Interrupt after one chunk, after all chunks, during assembly, and before/after DB commit | Resume requests only missing chunks; partial/new files cannot replace previously committed audio |
| Active playback | Receive progress, prepared replacement and deletion during playback | Active episode remains unchanged until idle; checkpointing cannot resurrect deleted membership |
| Phone restore/reinstall | Restore a test phone backup or reinstall while another phone remains active | Fresh author identity prevents counter reuse; old pairing credentials do not grant unintended access |
| Metadata-only source | Disable download copying on one device while sharing prepared results | Other metadata/episodes continue; unavailable audio stays pending without false availability |

For every case record pass/fail, steps, timestamp, build hash, evidence path, and
any manual recovery. A failed case blocks qualification; do not replace its
evidence with a successful retry.

### Capacity measurements

For each export/import record elapsed time, peak app memory, starting/minimum
free disk, archive bytes, temporary bytes, retained backup bytes and final free
disk. Observe memory and disk with Instruments/device tooling rather than
inferring them from archive size. Compare baseline and new builds on the oldest
supported phone. Include time to seed the shared-state journal and UI responsiveness.

The current cleanup control removes up to 32 unfinished sessions per action;
repeat if more remain. It never deletes saved backups. Watch cleanup removes up
to 32 unreferenced generated audio files older than one day per pass and stops
if its index cannot be read. Valid incoming deliveries remain available for retry.

## Detection qualification is a separate gate

Model qualification is not part of transfer acceptance. The structure model's
release gates and the on-device measurements still owed are in
[docs/plans/STRUCTURE-MODEL-APP.md](plans/STRUCTURE-MODEL-APP.md) and the
[training spec](ad-model/training-spec.md).
