# Simplification and reliability implementation record

Archived after implementation in `c4ebe67`. Diagnostic capture for the reported device background-processing failures is planned in `../APP-DIAGNOSTIC-LOGGING.md`; the automated evidence below does not establish on-device background reliability.

This record maps the findings in `CODEBASE-SIMPLIFICATION-AND-RELIABILITY.md` to the implementation present in the working tree on 2026-09-04. “Implemented” means code and an automated check exist; it does not turn simulator or fixture evidence into a device, network, browser, signing, or quality claim.

## Completion and evidence matrix

| Item | Status | Implementation and evidence | Remaining validation |
|---|---|---|---|
| B1 V4 curated input | Implemented | Curated URLs live at `ad-detection-model/data/source-lists/v4-curated-youtube.txt`; V4 path and clean-room tests cover relative resolution, missing-input diagnostics, uniqueness, and manifest agreement. | Reacquiring/training the full corpus requires the optional source data and is not a CI task. |
| B2 download truthfulness | Implemented, device pending | Download staging validates HTTP status/content and preserves an existing valid asset on replacement failure; reliability tests cover error paths. | Exercise cancellation, partial responses, and replacement failure against real publisher servers on device. |
| B3 release failure masking | Implemented | `scripts/release.sh` checks archive/export status and output existence; hermetic shell tests inject both failures. | A signed archive/export/upload was deliberately not attempted. |
| B4 upload cleanliness | Implemented | Upload eligibility includes tracked, staged, unstaged, untracked app/package/spec inputs; shell tests cover new/modified/deleted/package changes and unrelated-plan edits. | Validate with real App Store Connect credentials only during an authorized release. |
| B5 scoped episode identity | Implemented | Feed-scoped identity and compatibility fields are represented in persistence/model code. A hosted on-disk pre-identity schema fixture reopens through the current schema and preserves podcast/audio relationships, play position, queue/preparation intent, user override, annotation, and ready state; its pre-migration legacy transfer still resolves correctly after a second feed imports the same raw GUID. | Validate a backup copy of a production-device store before any future removal of legacy fields. |
| B6 refresh merge | Implemented | Feed refresh merges mutable metadata into existing episodes while preserving user/local state; repository and queue/import tests cover the merge rules. | Confirm against feeds that mutate enclosure URLs and publication metadata in the wild. |
| B7 truthful persistence | Implemented | Repository operations throw/propagate save failures and workflows no longer report success before persistence; reliability tests inject failures. | Device background-delivery failure UI remains a manual scenario. |
| B8 missing policy | Implemented | Policy loading distinguishes imported, bundled, malformed, and unavailable states; missing policy cannot silently report successful full analysis. Resource verification requires the bundled policy. | Verify the user-visible recovery path on device. |
| B9 OPML cleanup scope | Implemented | Cleanup is limited to normalized Inbox containment with explicit ownership; tests retain sibling/Documents/external inputs and cover read failure. | Files-provider/security-scoped behavior should be checked with a real external provider. |
| B10 annotation export | Implemented | Typed/versioned export records, interval intersection, provenance, and atomic unique writes prevent stale-file success; tests cover malformed/nonfinite/failure cases. | Validate import compatibility with downstream consumers of older exports. |
| B11 chapter availability retry | Implemented | Chapter capability state is retryable rather than process-lifetime terminal; lifecycle tests cover recovery. | Exercise Apple Intelligence asset loss/restoration on supported hardware. |
| B12 website reveal fallback | Implemented, browser pending | Content is visible by default and enhancement is opt-in; website tests cover no-JavaScript and reduced-motion behavior. | Cross-browser interaction and visual review were unavailable and remain required. |
| R1 processing ownership | Implemented, device pending | Explicit admission/state transitions, generation guards, repository ownership, and background/foreground recovery tests cover replacement and stale callbacks. | Cancellation during real SpeechAnalyzer work and BGTask expiration require device runs. |
| R2 pure detection package | Implemented | `app/Packages/AdDetectionCore` owns pure detector/rules/engine/policy/types and `ad-engine-replay`; Swift parity tests compare frozen blocks, provenance, and rejection reasons. Python/benchmark runners build this shared executable and hash `Package.swift` plus package sources. | Re-run expensive full matrix only when intentionally producing new evidence; stored reports were replayed without rebaselining. |
| R3 playback split | Implemented, device pending | `PlaybackTransport`, queue/position persistence, skip/completion policy, and Now Playing publishing are separate boundaries. Hosted fake-transport tests cover load failure/retry, buffering recovery and toggle intent, interruption, route loss, paused seek, measured duration, completion/queue advance, stale callbacks, and undoable skipping. | Validate real stalls, routes, interruptions, lock-screen commands, and end-of-item timing on a physical device. |
| R4 feed/network/UI split | Implemented | Feed discovery/retrieval/parse/merge boundaries preserve HTTP metadata and distinguish unavailable, malformed, and empty outcomes; refresh uses a bounded structured task group with cancellation coverage. App preferences and formatting have focused owners. Podcast settings exposes an explicit language choice, with hosted device/podcast-language mismatch and fallback tests. | Check real publisher compatibility, network loss, and on-device speech-locale asset behavior. |
| R5 Python/tooling consolidation | Implemented | Shared path/schema/atomic artifact/provenance helpers; actual V3 corpus ownership split into common, normalization, validation, acquisition/cache, manifest/report, and CLI modules; evaluator split into validation, metrics/gates, receipts, and CLI. Matrix has separate input, execution/cache, scoring, reporting, and I/O helpers. Compatibility imports/CLIs and historical digest algorithms are tested. | Optional full corpus and expensive model inference are intentionally outside fast verification; no one-shot receipt was consumed. |
| R6 atomic release/provenance | Implemented, device pending | Versioned release descriptors bind model/config/tokenizer/policy hashes; one actor snapshot selects adapter, policy, and identity as a unit. Activation validates schema, hashes, tokenizer, policy, and Core ML usability before switching; startup recovers the prior directory after an interrupted switch. Hosted tests cover incomplete/changed releases, stale compiled identity, corrupt-candidate rejection, rollback, and interrupted activation. V3 and V4 digest encodings remain distinct. | Exercise an end-to-end imported Core ML activation and rollback on a physical device. |

## Verification commands

| Tier | Command | Scope |
|---|---|---|
| Fast | `scripts/verify.sh fast` | Fresh-checkout-safe `hermetic` Python tests; shell, replay, and matrix helpers; website Node tests; shared Swift package tests; required resources. |
| Corpus | `scripts/verify.sh corpus` | Explicit `corpus` tests requiring ignored acquired/normalized data, offline V3 validation, frozen manifest validation, and stored matrix evidence. |
| Simulator | `scripts/verify.sh simulator` | Regenerated Xcode project and hosted app tests on a dynamically discovered installed iPhone runtime, or an explicit destination override. |
| Device | `LISTENARC_DEVICE_ID=<uuid> scripts/verify.sh device` | Hosted test bundle on a connected phone; still not the manual playback/transcription/background checklist. |

The GitHub workflow runs only the fresh-checkout-safe Python selector plus shell/replay/matrix, website Node, shared Swift, resource, and hosted simulator checks. Cache-backed corpus integration is a separate local tier. CI excludes signing, upload, downloads, training, export, expensive inference, and B0/final one-shot evaluation.

## Executed verification

- Complete model suite: 122 passed.
- Fresh-checkout-safe fast tier: 117 hermetic Python tests (5 corpus tests deselected), 55 shell/replay/matrix tests, 4 website Node tests, 3 shared Swift package tests, and 8 required-resource checks passed.
- Corpus tier selectors: 5 corpus tests passed; the offline V3 manifest and stored matrix checks passed without reacquiring data or consuming an evaluation receipt.
- Shared detector parity: the frozen replay preserved 103 episodes and 223 emitted blocks exactly, in addition to synthetic block/provenance/rejection fixtures.
- Hosted app suite: 175 tests passed on iPhone 17 Pro / iOS 26.5 simulator, with one expected Core ML release-parity skip. The complete suite includes the real on-disk pre-identity migration fixture; skipped release parity remains a macOS/physical-device test.
- Shell syntax and behavior: release/build/install syntax checks and 8 injected release-script behavior tests passed.

## Artifact inventory and retention

| Class | Location | Policy |
|---|---|---|
| Active app inputs | `app/project.yml`, `app/ListenArc`, `app/Packages/AdDetectionCore` | Authoritative source; generated `.xcodeproj`, `.build`, and DerivedData are disposable. |
| Active model inputs | `ad-detection-model/configs`, `data/source-lists`, selected manifests | Hash and review changes; large acquired data stays local/gitignored. |
| Active runtime release | `app/ListenArc/Resources/AdModel` | Must contain a mutually compatible model, vocabulary, configuration/policy, and recorded identity. |
| Versioned releases | `ad-detection-model/releases/adclassifier-v*` | Retain as integration/evidence bundles; never silently overwrite. |
| Scientific evidence | `ad-detection-model/reports`, frozen manifests/receipts, `benchmarks/matrix/results` | Historical and potentially one-shot; replay stored evidence, do not rebaseline during refactors. |
| Frozen comparison code | `benchmarks/matrix/parsers/lexical_v1.py`, `lexical_v2.py`, provenance fixtures | Immutable historical baselines; do not redirect to current detector code. |
| Generated/local data | audio, normalized/raw caches, checkpoints, matrix cell blobs, `.venv`, `.uv-cache`, `.build`, DerivedData | Re-creatable or machine-specific; keep gitignored and validate provenance before reuse. |

## Manual device checklist

- Start, cancel, replace, background, expire, and recover preparation for the same episode; confirm exactly-once completion and no readiness regression.
- Exercise download HTTP failure, cancellation, partial data, and replacement while a known-good file already exists.
- Exercise playback load failure, stall/recovery, interruption, headphone removal, paused seek, end-of-item, queue advance, stale callbacks, and undoable ad skip.
- Remove/malformed/import model policy and model bundle components; confirm truthful failure or the documented lexical-only behavior and rollback.
- Import OPML from Files/Inbox and an external provider; confirm only the app-owned Inbox copy is removed.
- Export annotations after model upgrades and confirm the persisted run provenance still identifies the producing release.
- Remove and restore Speech/Foundation Models assets and verify chapter capability retries.
- Record Core ML parity, latency, memory/thermal behavior, signing/install identity, and background delivery only on supported hardware.

## Deferred or unavailable checks

- Browser automation and cross-browser visual comparison were unavailable in this environment; website unit checks are not a substitute.
- Hosted app tests were executed with the local iOS 26.5 simulator; this does not substitute for the physical-device checklist.
- No App Store signing, export, upload, external message, destructive data migration, corpus download, training run, or one-shot evaluation was authorized or performed.
