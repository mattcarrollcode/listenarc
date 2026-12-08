# ListenArc repository guide

iPhone + Apple Watch podcast player with on-device transcription and ad skipping.
Start with [README.md](README.md) (map, build, release) and [docs/](docs/README.md).

## Where things live

- App: `app/` (XcodeGen spec `app/project.yml`; never edit the generated `.xcodeproj`).
  The structure model's runtime is `app/ListenArc/Sources/StructureModel/`; its
  pure inputs (tokenizer, time features, window math) are
  `app/Packages/AdDetectionCore`.
- Structure model labeling, training and grading: `ad-detection-model/`
  (`structure_labels`, `structure_model`, and the shared `text_ads`).
- Docs: reference docs in `docs/`; active plans at the top of `docs/plans/`
  (indexed in its README); finished plans move to `docs/plans/archive/`.
- Brand assets, App Store art and the website: `brand/`.
- Removed code is reachable through `archive/*` git tags (for example
  `archive/retired-ad-models`), not kept in the tree.

## Build and test

```sh
scripts/fetch-model.sh   # the structure model's weights, from a GitHub Release
xcodegen generate --spec app/project.yml --project app
PATH="$PWD/ad-detection-model/.venv/bin:$PATH" scripts/verify.sh all
```

- `verify.sh` fast tier runs Python tests with the first `python3` on `PATH`: the
  one model environment, `ad-detection-model/.venv` (`requirements.txt` plus
  `scripts/requirements-test.txt`).
- There is no CI: run the relevant tier locally.
- The native test scripts delete `app/ListenArc.xcodeproj`; rerun `xcodegen generate`.
- Model tests alone: `cd ad-detection-model && .venv/bin/python -B -m unittest discover -s tests`.
- Test on the simulator. Don't drive a physical iPhone unless asked for that run.

## Release

`scripts/release.sh` from `main` with committed app sources. Keys live in the
git-ignored `.secrets/`; `.env` points at them. Never commit or paste secrets.

## Conventions

- Detection is English-only by decision.
- Human32 (`ad-detection-model/data/human32`) is graded once and never used for
  fitting, calibration or selection.
- The bundled model's large files are not in Git: `scripts/fetch-model.sh`
  downloads them (pinned in `scripts/structure-model.json`). They are under the
  Gemma Terms (`NOTICE`, `LICENSES/`); the code is Apache-2.0.
- Never commit transcripts of real podcasts; fixtures use synthetic text.
- Signing team and app identifiers live in `app/Config/ListenArc.xcconfig`
  (override in the git-ignored `Local.xcconfig`), never in `project.yml`.
- Code comments explain why, briefly. Match the surrounding style.
- Commit one coherent change at a time; run the relevant tier before committing.
