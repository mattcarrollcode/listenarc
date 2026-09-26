# ListenArc repository guide

iPhone + Apple Watch podcast player with on-device transcription and ad skipping.
Start with [README.md](README.md) (map, build, release) and [docs/](docs/README.md).

## Where things live

- App: `app/` (XcodeGen spec `app/project.yml`; never edit the generated `.xcodeproj`).
  Ad model runtime is `app/ListenArc/Sources/AdModel/`; pure detection is
  `app/Packages/AdDetectionCore`.
- Ad model training/grading: `ad-detection-model/` (Python package `text_ads`).
- Docs: reference docs in `docs/`; active plans at the top of `docs/plans/`
  (indexed in its README); finished plans move to `docs/plans/archive/`.
- Brand assets, App Store art and the website: `brand/`.
- Removed code is reachable through `archive/*` git tags (for example
  `archive/retired-ad-models`), not kept in the tree.

## Build and test

```sh
xcodegen generate --spec app/project.yml --project app
PATH="$PWD/ad-detection-model/.venv/bin:$PATH" scripts/verify.sh all
```

- `verify.sh` fast tier runs Python tests with the first `python3` on `PATH`; it
  needs numpy/torch/transformers **and** pytest (`scripts/requirements-test.txt`).
- The native test scripts delete `app/ListenArc.xcodeproj`; rerun `xcodegen generate`.
- Model tests alone: `cd ad-detection-model && .venv/bin/python -B -m unittest discover -s tests`.
- Test on the simulator. Don't drive a physical iPhone unless asked for that run.

## Release

`scripts/release.sh` from `main` with committed app sources. Keys live in the
git-ignored `.secrets/`; `.env` points at them. Never commit or paste secrets.

## Conventions

- Detection is English-only by decision.
- The lexical detector is frozen and covered by the golden replay parity tests
  (`AdDetectionCoreTests/ReplayParityTests`); don't retune it or add tests for it.
- Human32 (`ad-detection-model/data/human32`) is graded once and never used for
  fitting, calibration or selection.
- Model weights and the bundled Core ML model are in Git LFS.
- Code comments explain why, briefly. Match the surrounding style.
- Commit one coherent change at a time; run the relevant tier before committing.
