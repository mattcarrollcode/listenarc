# ListenArc

ListenArc is an iPhone podcast player that transcribes episodes on device and combines lexical and learned signals to identify skippable ad blocks. This repository contains the generated iOS app project specification, the pure detection package, Python model/corpus tooling, reproducible benchmarks, release evidence, and the static project site.

## Prerequisites

- macOS with Xcode and at least one available iPhone simulator runtime for app tests.
- Swift 6 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
- Python 3.12 and [uv](https://docs.astral.sh/uv/).
- Git LFS for the bundled model weights. After cloning, run `git lfs install`
  and `git lfs pull` before building the app.
- A connected, unlocked, trusted iPhone for device-only validation.
- `ffmpeg` and enabled Apple Intelligence/Speech assets only for the optional transcription and Foundation Models benchmarks.

Create the locked Python environment once:

```bash
cd ad-detection-model
uv sync --locked
```

`pytest` is in the development dependency group and is installed by the default development sync. Ordinary verification never trains, exports, signs, uploads, downloads a corpus, or consumes a one-shot evaluation receipt.

## Repository map

| Path | Ownership |
|---|---|
| `app/project.yml` | Authoritative XcodeGen specification. `app/ListenArc.xcodeproj` is generated. |
| `app/ListenArc` | iOS application, bundled model/tokenizer/policy, persistence, playback, feeds, and UI. |
| `app/Packages/AdDetectionCore` | Pure detection library plus the shared `ad-engine-replay` executable. |
| `app/Tests` | Hosted app, persistence, integration, migration, and behavior tests. |
| `ad-detection-model` | Fresh, resumable top-100 YouTube podcast / SponsorBlock corpus collector. |
| `benchmarks` | Historical fixtures, frozen parser snapshots, replay matrix, macOS/device experiments, and reports. |
| `scripts` | Build identity, device installation, release, and tiered verification entry points. |
| `website` | Static public site and its fallback/accessibility tests. |
| `plans` | Active implementation records and archived design inputs; not an authoritative dataset location. |

## App generation, build, and tests

Regenerate before building so the project matches `app/project.yml`:

```bash
xcodegen generate --spec app/project.yml --project app
xcodebuild -project app/ListenArc.xcodeproj -scheme ListenArc \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /private/tmp/listenarc-derived CODE_SIGNING_ALLOWED=NO build
```

The shared detector is independently testable:

```bash
swift test --package-path app/Packages/AdDetectionCore
```

For a physical install, set `LISTENARC_DEVICE_ID` or pass the identifier directly:

```bash
scripts/install_listenarc.sh <device-id>
```

## Verification tiers

The tiers are independent; `all` runs fast, corpus, and simulator, but never the device tier.

```bash
scripts/verify.sh fast       # hermetic Python, shell/matrix/replay, Node, Swift, resources
scripts/verify.sh corpus     # cached corpus tests, offline validation, stored evidence
scripts/verify.sh simulator  # discover an installed runtime, regenerate, test the app
LISTENARC_DEVICE_ID=<uuid> scripts/verify.sh device
scripts/verify.sh all
```

The collector's fast Python tests use `python -m unittest -v`; the corpus tier audits locally acquired pairs without network access. The simulator tier discovers an available installed iPhone runtime, or accepts an explicit `LISTENARC_SIMULATOR_DESTINATION`. Signing, TestFlight upload, expensive inference, corpus downloads, training, and Core ML export are outside ordinary CI.

## Data and model workflow

The model directory was reset at the user's request on September 8, 2026. Previous model tooling, datasets, reports, and release evidence there are retired; old plans and benchmark instructions may reference those removed files. The active runtime bundle at `app/ListenArc/Resources/AdModel` is unchanged.

See [the new collector](ad-detection-model/README.md) for acquisition, quality filters, resume/stop commands, rate-limit handling, and licensing. It targets 5,000 eligible transcript/SponsorBlock pairs from the frozen YouTube US top-100 podcast chart. Acquired data stays local and gitignored. No new training or deployment is included yet.

## Schema and export compatibility

Annotation exports retain the existing episode/prediction/annotation/transcript fields and add versioned run provenance. Consumers must tolerate additive fields. An untouched prediction and an explicit user confirmation are distinct states; do not infer confirmation from a missing field. Export writes are atomic and failures must be surfaced rather than returning a stale file.

Episode identity is feed-scoped. Code importing older stores or exports must preserve the legacy GUID while deriving the scoped identity; migration behavior belongs in on-disk persistence tests before schema removal. Detection results bind the model/config/tokenizer/policy/build identity that produced them so later model installation cannot rewrite history.

## What automation cannot prove

Simulator tests do not validate real audio routes, lock-screen controls, background expiration/delivery, SpeechAnalyzer assets, thermal behavior, Apple Intelligence availability, device Core ML latency, signing, installation, or TestFlight upload. The device tier runs hosted tests on a selected phone but playback/transcription/background scenarios still require the checklist in the implementation record.

The static website has automated no-JavaScript/accessibility checks, but browser interaction and visual inspection were not available in this implementation environment. Treat those checks as necessary, not as evidence of cross-browser visual approval.

See `plans/previous/CODEBASE-SIMPLIFICATION-AND-RELIABILITY-IMPLEMENTATION.md` for the finding-by-finding completion and evidence matrix. The diagnostic logging plan is `plans/APP-DIAGNOSTIC-LOGGING.md`, with results in `plans/APP-DIAGNOSTIC-LOGGING-IMPLEMENTATION.md`.

Diagnostic logging is available in Settings beside Developer, **off by default**. Enable it to reproduce a problem, then explicitly export and choose Save/Share. Captures stay local and are never uploaded automatically. See [diagnostic logging](docs/diagnostics.md) for privacy, annotation content, and the offline reader.
