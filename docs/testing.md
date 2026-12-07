# Testing and verification

## Verification tiers

The tiers are independent; `all` runs fast, corpus, and simulator, but never the device tier.

```bash
scripts/verify.sh fast       # model and script tests, both Swift packages, website, native harnesses
scripts/verify.sh corpus     # cached corpus tests, offline validation, stored evidence
scripts/verify.sh sdk        # compile iPhone, Watch, widgets and hosted tests; no test execution
scripts/verify.sh simulator  # discover an installed runtime, regenerate, test the app
LISTENARC_DEVICE_ID=<uuid> scripts/verify.sh device
scripts/verify.sh all
```

The fast tier's Python runs with whatever `python3` is first on `PATH`. That
interpreter needs the model packages (numpy, torch, transformers) and `pytest`.
Use `ad-detection-model/.venv` with `scripts/requirements-test.txt` installed
into it.

The corpus tier validates all preserved input hashes and identities offline. Native harnesses use actual app sources with platform-boundary shims, not iOS/WatchConnectivity simulation. Simulator verification discovers an installed iPhone runtime or uses `LISTENARC_SIMULATOR_DESTINATION`; SDK verification needs iOS/watchOS SDKs but no runtime. Signing, TestFlight, training and Core ML export are separate operations.

The simulator tier regenerates `app/ListenArc.xcodeproj`, and the native test
scripts delete it. Run `xcodegen generate --spec app/project.yml --project app`
before opening Xcode afterward.

Opt-in tests are skipped unless their environment variables are set (prefix
them with `TEST_RUNNER_` for `xcodebuild`):

- `LISTENARC_STRUCTURE_HARNESS=<dir>`: the bundled structure model through
  the app's own path on prepared transcripts, for the dev parity check and the
  human32 shipping grade (`app/Tests/StructureHarnessTests.swift`, driven by
  `python -m structure_model.swift_grade`);
- `LISTENARC_PROGRESSIVE_URL=<url>`: playing from a download as it arrives,
  best against a slow local server with a `Content-Length`.

## Scroll and tab-switch benchmark

Debug builds carry a benchmark (`app/ListenArc/Sources/ScrollBenchmark.swift`)
for comparing list performance as numbers. On a simulator with an empty store:

- `-seedLibrary 1` creates 25 shows × 40 episodes with artwork, transcripts,
  ads, chapters, a queue and started episodes.
- `-scrollBenchmark home|queue|allEpisodes` opens that list and scrolls it at a
  steady 2,400 pt/s, then writes frame statistics to `Documents/scroll-benchmark.txt`.
- `-sheetBenchmark 1` opens and closes All Episodes, the Queue and Settings every
  1.5 s and records the longest frame after each.
- `-benchQuiet 1` pauses chapter generation, to separate UI cost from
  background saves.

Build Debug with `SWIFT_OPTIMIZATION_LEVEL=-O` for realistic numbers. Absolute
values on a Mac are several times better than on a phone; compare runs.

## Pre-merge receipt

```sh
python3 scripts/premerge.py --corpus
```

This runs the complete local workflow and keeps its logs and a JSON receipt. It
needs an available iPhone simulator as well as the SDKs. An explicit
`--without-simulator` run records partial verification.

## Apple Watch development builds

Use `scripts/install_listenarc.sh <iphone-id> <watch-udid>` (or set `LISTENARC_DEVICE_ID` and `LISTENARC_WATCH_DEVICE_ID`). With one available Watch destination the script can select it automatically. The iPhone and Watch must be paired, enabled for development, and prepared in Xcode. The script builds for the Watch destination with automatic device registration before embedding it in the iPhone build, then verifies that its provisioning profile includes that Watch.

A Watch install that fills the circle and returns to **Install** can be a provisioning failure: the Watch's UDID must appear in the embedded development profile ([Apple's installation troubleshooting](https://developer.apple.com/library/archive/technotes/tn2319/_index.html)). Installing the phone app successfully does not establish that the Watch is eligible. This build requires watchOS 26.0 or later.

Validate an existing build with `python3 scripts/validate_watch_bundle.py /path/to/ListenArc.app --device --watch-udid <watch-udid>`. Omit the last three arguments for simulator/archive metadata validation only. TestFlight distribution uses distribution provisioning instead of this development-device install workflow.

## What automation cannot prove

Simulator tests do not validate real audio routes, lock-screen controls, background expiration/delivery, SpeechAnalyzer assets, thermal behavior, Apple Intelligence availability, device Core ML latency, signing, installation, or TestFlight upload. Nor do they cover Apple Watch file transfers, which don't complete between a paired iPhone and watch simulator (the iPhone reports success; the watch never receives the file), or watch playback over Bluetooth. Both need a real iPhone and watch. On simulators, writing an episode into the watch app's `Documents/Episodes` (the audio plus `Library.json`) and launching it with `-watchPreview library|player|options` previews the rewritten screens without playing audio. The device tier runs hosted tests on a selected phone, but playback, transcription and background scenarios still need the [device acceptance procedure](device-acceptance.md).

The static website has automated no-JavaScript/accessibility checks, but not browser interaction or visual inspection. Treat those checks as necessary, not as evidence of cross-browser visual approval.
