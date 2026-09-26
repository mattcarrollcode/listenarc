# Repository cleanup

Status: done, September 26, 2026 (commits `6cfb1de` through the phase 7 commit).

Outcome, and where it departed from the plan:
- Retired model code was tagged `archive/retired-ad-models` (local tag) before
  deletion. The `ad-quality-replay` tool and ~80 MB of tracked package build
  output were also removed.
- `train.py`'s selection metrics went to `selection.py`, not `evaluation.py`, so
  it isn't confused with the graded `evaluate.py`.
- `Pipeline.swift` was not split: moving the detection path would have widened
  eight private members. It gained section marks instead.
- The optional pointer-based Core ML I/O rewrite was skipped. Real-model parity
  is verified, and the gain is unmeasured.
- `brand/` and `brand/website/` were not merged; retired benchmark replays were deleted.

Goal: a repository where a newcomer (or Claude) can find the active work, the
durable reference docs and the code that actually runs, without wading through
retired experiments. Behavior does not change except where a section says so.

## Guardrails

- **One phase per commit**, each fully verified before the next: full simulator
  suite, native transfer/shared tests, `swift test` for both packages, Python
  `unittest` for `ad-detection-model`, and `scripts/verify.sh`. The release
  script must still archive (`scripts/release.sh --no-upload`) after any phase
  that touches `app/`, `scripts/` or `project.yml`.
- **Never modify** preserved data or receipts: `ad-detection-model/corpus-backups/`,
  `ad-detection-model/data/`, `ad-detection-model/results/`, or anything human32.
  Frozen SwiftData migration schemas (`LibrarySchemaV1`, `PreTransferLibrarySchema`)
  stay byte-identical.
- **Moves use `git mv`** so history follows the files. Every move updates all
  references in the same commit (`grep -rn` for the old path must come back empty,
  except inside archived documents, which keep their historical links).
- Model weights stay in Git LFS. No reset or rewrite of history.

## Phase 1 — Repository root

Current root: `README.md`, `.gitignore`, `.gitattributes`, a tracked empty file
`now`, plus local-only files (`.env`, `AuthKey_ZU7K5JQQ4G.p8`, `runpod-api-key.txt`,
`s3-api-key.txt`, `.DS_Store`, `.pytest_cache/`, an empty `data/`, `diagnostics/`).

| Item | Action |
| --- | --- |
| `now` (tracked, empty) | Delete. |
| `README.md`, `.gitignore`, `.gitattributes` | Stay at root (tooling and GitHub expect them). |
| `CLAUDE.md` | **New** at root (Phase 3). |
| `.env` | Stays at root (`scripts/release.sh` reads `$REPO_ROOT/.env`). |
| `AuthKey_*.p8`, `runpod-api-key.txt`, `s3-api-key.txt` | Move into a git-ignored `.secrets/` directory; point `ASC_KEY_PATH` in `.env` at `.secrets/AuthKey_…p8`; update the sampler's key lookup and the `.gitignore` entries. Delete the S3 key file and its Runpod key if unused (network volumes are no longer used). |
| `data/` (empty, untracked), `.pytest_cache/`, `.DS_Store` | Delete; add `.DS_Store` and `.pytest_cache/` to `.gitignore`. |
| `diagnostics/` | Keep (git-ignored user exports); document it in `CLAUDE.md`. |

After Phase 1 the root holds only the top-level folders, the three repo files,
`CLAUDE.md`, and git-ignored local files.

## Phase 2 — Plans: active at the top, everything else archived

New layout: `docs/plans/` holds only work that is still to be done; `docs/plans/archive/`
holds finished, superseded and historical plans (the current `docs/plans/previous/`
moves into it unchanged, including its `2026-09-12/` folder). Durable reference
material that describes how things *are* moves to `docs/`.

| File | Destination | Reason |
| --- | --- | --- |
| `AD-DETECTION-MODERNBERT-POD-1..4`, `…-POD-CHECKLIST` | `archive/` | The Pod campaign ran; these are its record. |
| `AD-DETECTION-MODERNBERT-RUNPOD.md`, `…-COLAB.md` | `archive/` | Superseded by the Pod plan. |
| `AD-DETECTION-MODERNBERT-TRAINING.md` | `docs/ad-model/training-spec.md` | Still the governing data/grading rules; it is a spec, not a plan. |
| (new) `AD-MODEL-NEXT.md` | `docs/plans/` | Consolidates the real remaining ad-model work (below). |
| `CARPLAY-AND-HANDOFF.md`, `CHAPTERS-AND-CODEBASE-FIXES.md`, `SILENT-BACKGROUND-PREPARATION.md`, `UI-OVERHAUL-AND-BRAND.md`, `SCROLLING-PERFORMANCE-FIX.md`, `WATCHDOG-CRASH-FIX.md`, `REPOSITORY-REVIEW-IMPLEMENTATION.md`, `PERFORMANCE-AUDIT.md`, `DATA-TRANSFER-AND-SYNC-IMPLEMENTATION.md`, `LIVE-SYNC-IMPLEMENTATION.md` | `archive/` | Implementation records. Before archiving, copy any "remaining" items into an active plan (see below) so nothing open is buried. |
| `DATA-TRANSFER-AND-SYNC.md` | `archive/` after extracting its open items into `docs/plans/SYNC-REMAINING.md`, or kept active if most of it is still open | "Partially implemented": decide by counting open vs done items. |
| `FEEDBACK.md` | Triage into `docs/plans/BACKLOG.md` (open items only, each with a one-line status); archive the original | Several items are done (UI overhaul, Watch app); others are open (playback sound features, chapter list at top of transcript, queued transcription UI). |
| `website-mock.png` | `brand/` | An asset, not a plan. |
| `REPO-CLEANUP.md` (this file) | `archive/` when done | |

`AD-MODEL-NEXT.md` should list, with owners/decisions:
- on-device measurement of the shipped model (latency per window, memory,
  energy, background CPU path) — the gap every audit so far has named;
- a FP16 / Neural Engine variant (faster, background-capable, half the app
  size) with decoded-span parity and a fresh qualification decision;
- the unfinished Phase 4 items: development report (`devreport.py`), the
  32-episode Swift shipping-path check, and the human32 coverage blockers
  (creative IDs, DAI flags, multi-break groupings);
- `appStoreReceiptURL` deprecation → `AppTransaction` for the TestFlight gate.

`docs/plans/README.md` becomes a short index: active plans with one-line purpose,
a link to `archive/`, and a link to `docs/`.

## Phase 3 — Docs, `CLAUDE.md` and READMEs

**`CLAUDE.md` (new, root)** — short, imperative, kept current:
- repository map (one line per top-level folder);
- build/test commands that actually work: `xcodegen generate`, the simulator
  `xcodebuild test` invocation, `swift test` per package, the native test
  scripts, `ad-detection-model` venv and `unittest`, `scripts/verify.sh`;
- release: `scripts/release.sh` (clean tree on `main`, `.env`, external group);
- conventions already enforced in practice: test on the simulator, not the
  user's phone; the lexical parser is frozen; English-only detection; human32 is
  graded once and never used for fitting; Git LFS for model weights; the owner
  preview approval for unqualified models is TestFlight/debug-only;
- where plans, specs and archives live.

Optional short `CLAUDE.md` files in `app/` and `ad-detection-model/` only if the
root one grows past ~150 lines.

**READMEs**
- Root `README.md` (17 KB): keep user/developer onboarding; move deep topic
  sections (backup/transfer, verification tiers, schema compatibility,
  background preparation, design system) into `docs/` pages and link them.
  Remove or correct stale content (retired NextGen/line-level model mentions,
  old model workflow).
- `ad-detection-model/README.md`: retitle (it still says "Text-only ModernBERT
  reset"); describe the timed baseline, campaign, results layout, and how to
  reproduce; drop the stopped local `full-v1` narrative.
- `benchmarks/README.md`, `brand/website/README.md`, `corpus-backups/README.md`:
  check each command still runs; fix or delete what doesn't.
- `docs/`: add `docs/README.md` index; group the two dated reviews under
  `docs/reviews/`; keep `diagnostics.md`, `TRANSFER-ACCEPTANCE.md`; add
  `docs/ad-model/` (training spec, model/release architecture, qualification,
  preview approval).

## Phase 4 — Top-level folders

Current: `app/`, `ad-detection-model/`, `benchmarks/`, `brand/`, `docs/`,
`docs/plans/`, `scripts/`, `brand/website/`.

Recommendation — keep the structure, with two small changes:

| Folder | Recommendation | Why |
| --- | --- | --- |
| `app/` | Keep. | Clear; `project.yml`, packages and tests are already coherent. |
| `ad-detection-model/` | **Keep the name.** | It is baked into receipts, the source bundle tooling (`bundle.py` subtree), the Swift golden-fixture test path, results and LFS rules. A rename (for example `ml/ad-detection/`) is cosmetic and would break historical receipt paths. |
| `benchmarks/` | Keep, pruned (Phase 6). | Still run by `scripts/verify.sh`; its golden tests protect the lexical fallback. |
| `brand/` + `brand/website/` | Optional merge into `brand/` (`brand/icons`, `brand/app-store`, `brand/website`). | Both are brand/marketing assets; do it only if you want one fewer top-level folder. |
| `docs/`, `docs/plans/`, `scripts/` | Keep. | Roles become clear after Phases 2–3. |

## Phase 5 — App refactors (readability, simplicity, performance)

Each item: verify it is dead/unchanged-behavior first, then change, then run the
full suite. Order is by value.

1. **Remove the retired NextGen audio ad model** (~4,400 lines):
   `AdNextGen*` and `NextGenAudioFeatureExtractor` in `app/ListenArc/Sources/AdModel/`,
   `NextGen*.swift` in `AdDetectionCore`, their tests, the `nextGenAdapter`
   snapshot field and NextGen branches of `AdModelReleaseLayout`. Precondition:
   confirm nothing can select it (the store only selects ModernBERT) and no
   installed release on a user device depends on it (it would fall back to
   lexical, which is the intended behavior).
2. **Remove the retired line-level model API**: `AdModelAdapter` line
   probabilities/verifier, `AdEpisodeAdapter`, `AdModelDetector`,
   `AdModelConfig`, `WordPiece` + `Resources/vocab.txt`, the legacy
   `AdClassifier.mlpackage` release layout, and the Settings code that reads the
   retired `adModelConfiguration` (gate/calibration text). Keep
   `ModernBERTRuntimeSelection` only if something still needs it.
3. **Split evaluation-only code out of the app target**:
   `ModernBERTDensePrediction.swift` mixes runtime config, pipeline integration,
   transcript building and the human32/parity runners; move the runners and
   `ModernBERTQualificationCoordinator` (from `ModernBERTArtifact.swift`, 917
   lines) into files compiled only for tests or `#if DEBUG`.
4. **Break up the largest files** where there are natural seams:
   `Pipeline.swift` (1,118 lines: admission, redetect, detection, progress),
   `TranscriptView.swift` (927), `Chapters.swift` (842), `WatchSync.swift` (635).
   Pure moves plus extensions; no logic changes in the same commit.
5. **Adapter I/O**: fill Core ML inputs and read outputs through buffer
   pointers instead of per-element `NSNumber` subscripts (small, measurable).
6. **`installBundledReleaseIfNeeded` / release layout**: after items 1–2, the
   release layout only has to handle ModernBERT; simplify accordingly.

## Phase 6 — `ad-detection-model/` and `benchmarks/`

`ad-detection-model/`:
- remove paths that only served the stopped text-only local campaign and the
  A100 handoff (`scripts/continue-full-campaign.zsh`, the four-run legacy branch
  in `runpod.export`, A100-only wording), keeping everything the timing
  campaign and grading use;
- split `train.py` (780 lines) into `window_cache.py`, `evaluation.py` and the
  training loop; no numerical changes (the interrupted-vs-uninterrupted and
  microbatch tests must still pass bit-for-bit);
- speed up run startup: cache the split audit and label counts across runs of
  one campaign (each run spent ~5 CPU minutes before training on the Pod);
- make `bundle.py`, `diagnostic.py`, `devreport.py` and `runpod-availability.py`
  discoverable from the README.

`benchmarks/`:
- inventory what still runs (`verify.sh` runs `test_benchmarks.py` and
  `test_cleanup_pcm.py`; the Swift `goldentest` guards the lexical engine);
- move retired-engine material (NextGen/v3 model replays under `data/analysis/`,
  `ASSESSMENT*.md`, SponsorBlock/top-100 acquisition scripts if unused) to
  `docs/plans/archive/benchmarks/` or delete, keeping git history;
- rename `ASSESSMENT2.MD` casing if it stays.

## Phase 7 — Final pass

- Re-run every verification tier; archive-only `scripts/release.sh --no-upload`.
- `grep` for dead references (moved paths, removed types, "NextGen",
  "line-level", "A100", "network volume").
- Update `CLAUDE.md` and the READMEs with anything the refactors changed.
- Archive this plan.

## Decisions needed from you

1. Merge `brand/` and `brand/website/` into `brand/`? (Recommended: optional; default no.)
2. Remove the NextGen and line-level model code outright, or first move it to
   an archive branch/tag? (Recommended: tag the last commit that has it, then delete.)
3. For retired benchmark data: archive in-repo or delete (history keeps it)?
   (Recommended: delete; history is the archive.)
4. Keep `DATA-TRANSFER-AND-SYNC.md` active, or distill it into `SYNC-REMAINING.md`?
