# Contributing to ListenArc

Issues and pull requests are welcome. For anything larger than a fix, open
an issue first so we can agree on the approach.

By contributing you agree that your contribution is licensed under the
Apache License 2.0, as its section 5 describes. There is no CLA.

## Set up

1. Install Xcode 27 or later with an iOS 26 simulator runtime (and the
   watchOS platform for the Watch app), [XcodeGen](https://github.com/yonaskolb/XcodeGen),
   Python 3.12 and Node.
2. Fetch the structure model (about 500 MB, from a GitHub Release; it is not
   in Git):

   ```sh
   scripts/fetch-model.sh
   ```

3. Generate the project and build for the simulator; no Apple account is
   needed:

   ```sh
   xcodegen generate --spec app/project.yml --project app
   xcodebuild -project app/ListenArc.xcodeproj -scheme ListenArc \
     -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
   ```

4. To run on your own iPhone, copy `app/Config/Local.xcconfig.example` to
   `app/Config/Local.xcconfig` and set your team ID and your own bundle ID,
   App Group and iCloud container.

For the Python tests, make the model environment:

```sh
uv venv --seed --python 3.12 ad-detection-model/.venv
uv pip install --python ad-detection-model/.venv/bin/python -r ad-detection-model/requirements.txt -r scripts/requirements-test.txt
```

## Test

```sh
PATH="$PWD/ad-detection-model/.venv/bin:$PATH" scripts/verify.sh fast       # Python, Swift packages, website, resources
PATH="$PWD/ad-detection-model/.venv/bin:$PATH" scripts/verify.sh simulator  # app tests on the newest iPhone simulator
```

There is no CI: run both before you send a pull request.
[docs/testing.md](docs/testing.md) describes every tier.

## Rules of the project

- **Detection is English-only**, by decision.
- **human32 is a frozen grade.** Its labels are public
  (`ad-detection-model/corpus-backups/human32-labels.tar.gz`), but it is
  graded once per model and never used for fitting, calibration or
  selection. Results that tuned on it are not comparable.
- **No transcripts of real shows in the repository.** Transcripts are
  derivative works of other people's podcasts. Test fixtures use synthetic
  text (see `app/ListenArc/DebugResources/`).
- **Never commit secrets** (keys live in the git-ignored `.secrets/`) or
  diagnostics exports.
- Edit `app/project.yml`, never the generated `.xcodeproj`.
- Code comments explain why, briefly. Match the surrounding style.
- One coherent change per commit, with a message that says what and why.

Releases to TestFlight and the App Store are made by the maintainer
(`scripts/release.sh`, which needs the project's App Store Connect key).
