# ListenArc

ListenArc is an iPhone podcast player that transcribes episodes on device and combines lexical and learned signals to identify skippable ad blocks. This repository contains the generated iOS app project specification, the pure detection package, Python model/corpus tooling, reproducible benchmarks, release evidence, and the static project site.

## Prerequisites

- macOS with Xcode 27 or later and at least one available iPhone simulator runtime for app tests. The app still supports iOS 26.
- The watchOS platform (Xcode → Settings → Components). The `ListenArc` scheme embeds the Apple Watch app, and Xcode refuses to build it without watchOS installed.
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

`pytest` is in the development dependency group and is installed by the default development sync. Ordinary verification never trains a production model, exports a release, signs, uploads, downloads a corpus, or consumes a one-shot evaluation receipt. Training-resume tests use small synthetic fixtures in temporary directories.

## Repository map

| Path | Ownership |
|---|---|
| `app/project.yml` | Authoritative XcodeGen specification. `app/ListenArc.xcodeproj` is generated. |
| `app/ListenArc` | iOS application, bundled model/tokenizer/policy, persistence, playback, feeds, and UI. |
| `app/Watch` | Apple Watch app, embedded in the iOS app: offline library, playback, and ad skipping. |
| `app/Shared` | Code and assets the app, widgets, and watch app share: brand, formatting, skip rule, watch transfer format. |
| `app/Packages/AdDetectionCore` | Pure detection library plus the shared `ad-engine-replay` executable. |
| `app/Packages/LibraryTransferCore` | Portable library schema, encrypted streaming archives, and causal-register prototype. |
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

## Backup and transfer

Full-library backup and restore is available under **Settings → Your data →
Transfer & backup**. It transfers exact downloaded audio, preparation artifacts,
queue/progress and portable settings in an encrypted `.listenarcbackup` file.
Save the recovery key separately; it is required to import the file. Files,
iCloud Drive and AirDrop can carry the archive.

**Settings → Your data → Device sync** adds opt-in iCloud or encrypted nearby
sync, including exact downloads and prepared results. Nearby pairing needs no
account; iCloud uses the same Apple Account across devices. Production CloudKit
schema deployment and two-phone qualification are still release gates; see the
[live sync implementation and setup](plans/LIVE-SYNC-IMPLEMENTATION.md).

Transfer-specific native checks (also usable without an installed iOS simulator):

```sh
swift test --package-path app/Packages/LibraryTransferCore
scripts/test-library-transfer-native.sh
```

## Verification tiers

Run the complete local pre-merge workflow with retained logs and a JSON receipt:

```sh
python3 scripts/premerge.py --corpus
```

It requires an available iPhone simulator as well as the SDKs. An explicit
`--without-simulator` run records partial verification. See the
[implementation report](plans/REPOSITORY-REVIEW-IMPLEMENTATION.md) and
[device acceptance procedure](docs/TRANSFER-ACCEPTANCE.md).

The tiers are independent; `all` runs fast, corpus, and simulator, but never the device tier.

```bash
scripts/verify.sh fast       # hermetic Python, shell/matrix/replay, Node, Swift, resources
scripts/verify.sh corpus     # cached corpus tests, offline validation, stored evidence
scripts/verify.sh sdk        # compile iPhone, Watch, widgets and hosted tests; no test execution
scripts/verify.sh simulator  # discover an installed runtime, regenerate, test the app
LISTENARC_DEVICE_ID=<uuid> scripts/verify.sh device
scripts/verify.sh all
```

The fast tier includes the collector's Python tests, browser acquisition/review checks, both Swift packages, and native storage/feed/Watch contract tests. The native harnesses run actual app sources with small platform-boundary shims; they do not simulate iOS or WatchConnectivity. The corpus tier audits locally acquired pairs without network access. The simulator tier discovers an available installed iPhone runtime, or accepts an explicit `LISTENARC_SIMULATOR_DESTINATION`. The SDK tier needs the iOS and watchOS SDKs, but no simulator runtime. Run verification locally; this repository has no GitHub Actions CI workflows. Signing, TestFlight upload, expensive inference, corpus downloads, training, and Core ML export are separate operations.

The latest [repository review](docs/2026-09-20-repository-review.md) records verified fixes, validation limits, and recommended next work.

## Data and model workflow

The model directory was reset at the user's request on September 8, 2026. Previous model tooling, datasets, reports, and release evidence there are retired; old plans and benchmark instructions may reference those removed files. The active runtime bundle at `app/ListenArc/Resources/AdModel` is unchanged.

See [the new collector](ad-detection-model/README.md) for acquisition, quality filters, resume/stop commands, rate-limit handling, and licensing. It targets 5,000 eligible transcript/SponsorBlock pairs from the frozen YouTube US top-100 podcast chart. Acquired data stays local and gitignored. The first model trained on that corpus ships in the bundle; see [its delivery report](ad-detection-model/reports/PRODUCTION-MODEL.md) for results and open work.

## Chapters

Chapters come from three sources, in precedence order: the publisher's feed (`podcast:chapters` JSON or Podlove Simple Chapters), chapters muxed into the downloaded audio, and on-device Foundation Models generation from the transcript. `ChapterWorker` runs all of it: one episode at a time, checkpointed after every chunk, in the order `PreparationScheduler` gives it, and only where chapter work is admitted — the foreground and background processing tasks. Generation asks for structured topics first (capped at six per chunk); a chunk the guardrails refuse gets one plain-text retry under permissive guardrails, accepted only if it names a few separated topic starts, and otherwise just that chunk is skipped. Bump `ChapterService.generatorVersion` when generation changes enough that existing generated chapters should be replaced.

## Background preparation

ListenArc prepares only what was asked for: the episode playing, **Prepare now**, the queue when **Automatically prepare queued episodes** is on (including episodes a show's **Add new episodes to queue** puts there), and a show's **Prepare latest episodes**. `PreparationScheduler` orders that work in those tiers and starts, in each window, only the stages the window can finish: everything in the foreground and in `BGProcessingTask`s (one request requires power, one does not; **Only run background processing while charging** withdraws the second), downloads and a short ad pass in the ~30 seconds after leaving the app, and downloads alone in feed refreshes and download deliveries. Nothing shows system UI — there are no continued-processing tasks or notifications — so an episode left mid-way finishes while charging or at the next open. Settings → Developer shows the last 20 background windows and how much was ready at the last open. Design and device acceptance: [plans/SILENT-BACKGROUND-PREPARATION.md](plans/SILENT-BACKGROUND-PREPARATION.md).

## Design system

The identity is "the arc over the ad": a playhead lifted over a hatched ad block. It is the app icon, the readiness ring (four arcs closing as an episode downloads, is transcribed, has its ads found, and gets chapters), and the one animation that matters, the hop on the player's timeline when a skip lands. The proposal and mockups are in [plans/UI-OVERHAUL-AND-BRAND.md](plans/UI-OVERHAUL-AND-BRAND.md).

- **Colors** are roles, not literals: `Palette` in `app/Shared/Palette.swift`, backed by color sets in `app/Shared/Brand.xcassets` with light, dark, and high-contrast appearances. `design/brand/make_brand_assets.py` generates them and the icon SVG masters; `design/brand/render_icons.sh` renders the app icons (default, dark, tinted) and the alternate icons (Paper, Highlighter, Classic). Highlighter yellow is a wash behind text on light grounds and a stroke only on ink.
- **Type:** Literata (SIL Open Font License, `app/ListenArc/Resources/Fonts`) as three static instances subset to Latin: display for large titles, title for headings, text for transcripts and show notes. SF Pro handles everything you tap and SF Mono every number. Custom styles go through `relativeTo:` so they follow Dynamic Type.
- **Components** in `app/ListenArc/Views/DesignSystem`: `EpisodeRow`, `ReadyRing`, `ArcTimeline`, `Notice`, `EmptyState`, `SkipToast`, and the filled button style. `Readiness` is the one mapping from an episode's state to what every surface shows.
- **Widgets:** `app/Widgets` (Up Next on the Home Screen and Lock Screen) share `app/Shared` with the app and read a snapshot the app writes to the `group.app.listenarc` app group.
- **Screenshots without taps:** Debug builds accept `-selectedTab upNext|latest|library|settings` and `-debugScreen player|transcript|episode|settings|welcome`.

## Apple Watch

The watch app (`app/Watch`) plays episodes offline and skips their ads by the same rule as the iPhone, `PlaybackSkipPolicy` in `app/Shared/SkipPolicy.swift`. The iPhone sends the exact file it prepared, with its ads, chapters, and position as the transfer's metadata (`WatchEpisode` in `app/Shared/WatchTransfer.swift`). The watch never downloads its own copy: with dynamic ad insertion, another download of the same episode can carry different ads at different times.

- **Getting episodes there:** Open **Up Next → Apple Watch** and explicitly select episodes. A Watch copy is a subset of Up Next; queueing an episode alone does not send it. Preparation finishes download, transcription, ads, and chapters (or records why chapters are unavailable) before transfer. Removing an episode from Up Next cancels its transfer and removes its Watch copy. “On Apple Watch” means the Watch has reported the saved file, not just that the phone finished sending it. Copies selected in earlier versions remain available while queued.
- **Back to the iPhone:** the watch reports its position on pause and every five minutes, and finished episodes. An episode playing on the iPhone at the time keeps the iPhone's position. Ad corrections made on the iPhone reach the watch copy at the next sync.
- **On the watch:** a scrollable list of downloaded episode cards opens a full-screen, nonscrolling player with offline artwork, a scrolling title, time remaining, and 15-second back / 30-second forward controls. The top-right library button reopens the current or last episode without resuming paused audio. The player’s ⋯ sheet has AirPlay and quarter-step playback speed (0.5–3×), with no Playing Next row. The crown controls system volume; its indicator briefly appears beside the cover. Ad skipping and Undo remain active. Artwork is attached to new audio transfers and backfilled separately for older downloads.
- **Audio output:** the AirPlay row opens an in-app output sheet, never a second system player. Connecting requests the public watchOS audio-session route prompt without starting playback. Apple does not expose its always-presentable Podcasts route picker to third-party Watch apps; switching an existing output uses **side button → Control Center → AirPlay**.
- **Code:** `WatchSync` on the iPhone; `WatchSession`, `WatchLibrary`, and `WatchPlayer` on the watch. Diagnostic events are `watch.*`.

### Installing a development build on Apple Watch

Use `scripts/install_listenarc.sh <iphone-id> <watch-udid>` (or set `LISTENARC_DEVICE_ID` and `LISTENARC_WATCH_DEVICE_ID`). With one available Watch destination the script can select it automatically. The iPhone and Watch must be paired, enabled for development, and prepared in Xcode. The script builds for the Watch destination with automatic device registration before embedding it in the iPhone build, then verifies that its provisioning profile includes that Watch.

A Watch install that fills the circle and returns to **Install** can be a provisioning failure. The cached development build inspected on September 14 had valid signatures, but its Watch profile authorized only the iPhone and Mac. Installing the phone app successfully does not establish that the Watch is eligible. [Apple's installation troubleshooting](https://developer.apple.com/library/archive/technotes/tn2319/_index.html) explains the requirement for a device's UDID to appear in the embedded development profile. This build requires watchOS 26.0 or later.

Validate an existing build with `python3 scripts/validate_watch_bundle.py /path/to/ListenArc.app --device --watch-udid <watch-udid>`. Omit the last three arguments for simulator/archive metadata validation only. TestFlight distribution uses distribution provisioning instead of this development-device install workflow.

## Browsing and preparation

The tabs are Up Next, Latest, Library, and Settings. Library’s search button opens podcast discovery. Open any search result to browse its episodes without following; add one episode to Up Next to prepare it under the queue preparation preference. Only followed shows appear in Library and Latest or receive automatic feed refreshes. Following a browsed show later preserves its queued episodes and their prepared artifacts.

Preparation has four visible stages: Download, Transcribe, Ads, and Chapters. Chapter progress and retry controls live inside the same preparation card, and the queue, player, widgets, and Watch transfer eligibility use the fourth stage. If Apple Intelligence is unavailable, that stage says “Unavailable” rather than preventing listening indefinitely.

## Schema and export compatibility

Annotation exports retain the existing episode/prediction/annotation/transcript fields and add versioned run provenance. Consumers must tolerate additive fields. An untouched prediction and an explicit user confirmation are distinct states; do not infer confirmation from a missing field. Export writes are atomic and failures must be surfaced rather than returning a stale file.

Episode identity is feed-scoped. Code importing older stores or exports must preserve the legacy GUID while deriving the scoped identity; migration behavior belongs in on-disk persistence tests before schema removal. Detection results bind the model/config/tokenizer/policy/build identity that produced them so later model installation cannot rewrite history.

## What automation cannot prove

Simulator tests do not validate real audio routes, lock-screen controls, background expiration/delivery, SpeechAnalyzer assets, thermal behavior, Apple Intelligence availability, device Core ML latency, signing, installation, or TestFlight upload. Nor do they cover Apple Watch file transfers, which don't complete between a paired iPhone and watch simulator (the iPhone reports success; the watch never receives the file), or watch playback over Bluetooth. Both need a real iPhone and watch. On simulators, writing an episode into the watch app's `Documents/Episodes` (the audio plus `Library.json`) and launching it with `-watchPreview library|player|options` previews the rewritten screens without playing audio. The device tier runs hosted tests on a selected phone but playback/transcription/background scenarios still require the checklist in the implementation record.

The static website has automated no-JavaScript/accessibility checks, but browser interaction and visual inspection were not available in this implementation environment. Treat those checks as necessary, not as evidence of cross-browser visual approval.

See [the earlier reliability implementation record](plans/previous/CODEBASE-SIMPLIFICATION-AND-RELIABILITY-IMPLEMENTATION.md) for its finding-by-finding evidence matrix. The [diagnostic logging plan](plans/previous/2026-09-12/APP-DIAGNOSTIC-LOGGING.md) and [implementation record](plans/previous/2026-09-12/APP-DIAGNOSTIC-LOGGING-IMPLEMENTATION.md) are archived.

Diagnostic logging is available in Settings beside Developer, **off by default**. Enable it to reproduce a problem, then explicitly export and choose Save/Share. Captures stay local and are never uploaded automatically. See [diagnostic logging](docs/diagnostics.md) for privacy, annotation content, and the offline reader.
