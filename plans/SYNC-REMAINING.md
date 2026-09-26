# Library sync: remaining qualification

Status: active, September 26, 2026.

Archive transfer, CloudKit library sync and the nearby (Bonjour/TLS) transport
are implemented; see the [live sync record](archive/LIVE-SYNC-IMPLEMENTATION.md)
and the original [transfer and sync plan](archive/DATA-TRANSFER-AND-SYNC.md).
Acceptance steps live in [docs/TRANSFER-ACCEPTANCE.md](../docs/TRANSFER-ACCEPTANCE.md).

## Still to do

1. **CloudKit schema**: provision, validate and promote the production schema
   (needs developer authorization).
2. **Two signed phones**: CloudKit and nearby discovery, offline edits, account
   switch, revocation, force-quit/relaunch, background expiration, quota, low
   disk and interruption cases. Only one physical iPhone was available so far.
3. **Scale**: 20 GB transfers, initial journal seeding, progress-only sync cost,
   peak memory/disk and responsiveness on the oldest supported phone.
4. **Settings UI smoke check** in a normally signed installation (the simulator
   check was inconclusive: Keychain `-34018`).
5. **Watch** reconciliation qualification, independent of sync.

## Future capacity work (not scheduled)

Server content garbage collection and replica-epoch compaction. Current limits
are explicit: 16 nearby pairings, 128 causal authors per register, 100 GB per
content manifest.
