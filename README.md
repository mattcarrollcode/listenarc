# ListenArc

ListenArc is an iPhone and Apple Watch podcast player. It transcribes episodes on
device, finds chapters and ads with an on-device structure model, and skips ads
(and, if you choose, intros, promos and other parts around the show).
This repository contains the app, the shared detection and transfer packages,
the ad-model training code and data, and the project website.

## Prerequisites

- macOS with Xcode 27 or later and an iPhone simulator runtime. The app supports iOS 26 and watchOS 26.
- The watchOS platform (Xcode → Settings → Components); the `ListenArc` scheme embeds the Watch app.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen). The bundled structure model (~500 MB) is not in Git: `scripts/fetch-model.sh` downloads it from a GitHub Release.
- Python 3.12. The test tiers need the one model environment, `ad-detection-model/.venv`, built from `ad-detection-model/requirements.txt` and `scripts/requirements-test.txt` ([setup](ad-detection-model/README.md#setup-and-tests)).
- For device work: a connected, unlocked, trusted iPhone, and your own team and identifiers in `app/Config/Local.xcconfig` (copy `Local.xcconfig.example`). Releases are made by the maintainer with the project's App Store Connect key.

## Repository map

| Path | What it is |
|---|---|
| `app/project.yml` | Authoritative XcodeGen spec; `app/ListenArc.xcodeproj` is generated. |
| `app/ListenArc` | iOS app: playback, feeds, transcription, preparation, structure model runtime, UI. |
| `app/Watch`, `app/Widgets`, `app/Shared` | Watch app, widgets, and code/assets they share with the app. |
| `app/Packages/AdDetectionCore` | The structure model's pure inputs and outputs: Gemma tokenizer, model input windows, time features, and structure inference (chapter and ad decoding). |
| `app/Packages/LibraryTransferCore` | Portable library schema, encrypted archives, sync registers. |
| `app/Tests` | Hosted app, persistence, integration, migration and model contract tests. |
| `ad-detection-model` | Structure-model labeling, training, export and grading, with its corpus and results ([README](ad-detection-model/README.md)). |
| `brand` | Brand identity (icon and color generators), App Store screenshots, mockups, and the project website ([README](brand/README.md)). |
| `docs` | Reference documentation and plans ([index](docs/README.md)); active plans in `docs/plans/`, finished ones in `docs/plans/archive/`. |
| `scripts` | Model download, build number, install, release, verification, and the diagnostics reader. |
| `app/Config` | Signing team, bundle ID, App Group and iCloud container (`ListenArc.xcconfig`; override in the git-ignored `Local.xcconfig`). |

## Build and test

```bash
scripts/fetch-model.sh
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

## Release to TestFlight (maintainer)

```bash
scripts/release.sh               # archive, export, upload, assign to the beta group
scripts/release.sh --no-upload   # archive and export an .ipa only
```

The full runbook (App Store Connect, screenshots, the website) is [docs/release.md](docs/release.md). Run it on `main` with the app sources committed. It reads `ASC_KEY_PATH` (the
`.p8` key, kept in the git-ignored `.secrets/`) and `ASC_BETA_GROUP_ID` from the
repo-root `.env`. The build number is derived from the source
(`scripts/build-number.sh`), so the same source always gets the same number.

## Contributing and licence

Issues and pull requests are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md),
the [code of conduct](CODE_OF_CONDUCT.md) and [SECURITY.md](SECURITY.md).

The code is licensed under [Apache-2.0](LICENSE). The structure model is a
model derivative of Google's T5Gemma 2 and is provided under the
[Gemma Terms of Use](LICENSES/Gemma-Terms.txt); the fonts are under the SIL
Open Font License; the ListenArc name, icon and brand art are not licensed
([NOTICE](NOTICE), [TRADEMARKS.md](TRADEMARKS.md)). The training corpus is
transcripts of other people's podcasts and is not published; its labels and
the human32 benchmark's labels are
([corpus archives](ad-detection-model/corpus-backups/README.md)).

## Learn more

- [How the app works](docs/app.md): preparation, ad detection, chapters, sync, Watch.
- [Design system](docs/design-system.md).
- [The structure model](docs/structure-model.md) (chapters and ads), its [training code](ad-detection-model/README.md) and [what to explore next](docs/structure-model.md#what-to-explore-next).
- [Diagnostic logging](docs/diagnostics.md).
