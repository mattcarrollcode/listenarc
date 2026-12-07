# ListenArc

ListenArc is an iPhone and Apple Watch podcast player. It transcribes episodes on
device, finds chapters and ads with an on-device structure model, and skips ads
(and, if you choose, intros, promos and other parts around the show).
This repository contains the app, the shared detection and transfer packages,
the ad-model training code and data, and the project website.

## Prerequisites

- macOS with Xcode 27 or later and an iPhone simulator runtime. The app supports iOS 26 and watchOS 26.
- The watchOS platform (Xcode → Settings → Components); the `ListenArc` scheme embeds the Watch app.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) and [Git LFS](https://git-lfs.com) (the bundled structure model is ~480 MB in LFS).
- Python 3.12. The test tiers need the model environment (`ad-detection-model/.venv`) plus `pytest` from `scripts/requirements-test.txt`.
- For device work: a connected, unlocked, trusted iPhone. For releases: an App Store Connect API key (see below).

## Repository map

| Path | What it is |
|---|---|
| `app/project.yml` | Authoritative XcodeGen spec; `app/ListenArc.xcodeproj` is generated. |
| `app/ListenArc` | iOS app: playback, feeds, transcription, preparation, structure model runtime, UI. |
| `app/Watch`, `app/Widgets`, `app/Shared` | Watch app, widgets, and code/assets they share with the app. |
| `app/Packages/AdDetectionCore` | Pure detection library (engine, rules, decoder, timing features) and `ad-engine-replay`. |
| `app/Packages/LibraryTransferCore` | Portable library schema, encrypted archives, sync registers. |
| `app/Tests` | Hosted app, persistence, integration, migration and model contract tests. |
| `ad-detection-model` | Ad-model training, grading and export, with its corpus and results ([README](ad-detection-model/README.md)). |
| `brand` | Brand identity (icon and color generators), App Store screenshots, mockups, and the project website ([README](brand/README.md)). |
| `docs` | Reference documentation and plans ([index](docs/README.md)); active plans in `docs/plans/`, finished ones in `docs/plans/archive/`. |
| `scripts` | Build number, install, release, verification, and the diagnostics reader. |

## Build and test

```bash
xcodegen generate --spec app/project.yml --project app
xcodebuild -project app/ListenArc.xcodeproj -scheme ListenArc \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /private/tmp/listenarc-derived CODE_SIGNING_ALLOWED=NO build

PATH="$PWD/ad-detection-model/.venv/bin:$PATH" scripts/verify.sh all
                              # fast + corpus + simulator tiers
```

Tiers, the pre-merge receipt and Watch installs are in
[docs/testing.md](docs/testing.md). Install on a phone with
`scripts/install_listenarc.sh <device-id>`.

## Release to TestFlight

```bash
scripts/release.sh               # archive, export, upload, assign to the beta group
scripts/release.sh --no-upload   # archive and export an .ipa only
```

The full runbook (App Store Connect, screenshots, the website) is [docs/release.md](docs/release.md). Run it on `main` with the app sources committed. It reads `ASC_KEY_PATH` (the
`.p8` key, kept in the git-ignored `.secrets/`) and `ASC_BETA_GROUP_ID` from the
repo-root `.env`. The build number is derived from the source
(`scripts/build-number.sh`), so the same source always gets the same number.

## Learn more

- [How the app works](docs/app.md): preparation, ad detection, chapters, sync, Watch.
- [Design system](docs/design-system.md).
- [Ad detection model](ad-detection-model/README.md) and [what's next](docs/plans/AD-MODEL-NEXT.md).
- [Diagnostic logging](docs/diagnostics.md).
