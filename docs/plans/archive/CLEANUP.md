# Repository cleanup after the structure model

Status: done December 7, 2026, except pruning local data (see
[Left](#left-local-data-for-the-owner)). The survey below is as written
before the work. It follows the December 4–7 structure-model work and the
ModernBERT retirement. Publishing steps are in
[OPEN-SOURCE.md](../OPEN-SOURCE.md) and are not repeated here.

## What was done

Decisions (Matt, December 7): no CI at all, tests run locally; turn Actions
off on GitHub; publish the model release; give up the ModernBERT
checkpoints; prune the listed local data.

| Step | Outcome |
| --- | --- |
| CI | `.github/` (workflow and Dependabot) removed (`7521a50`); CONTRIBUTING, CLAUDE.md, testing and release docs say there is no CI. Actions are off on `listenarc` and `listenarc-archive`; all 16 Dependabot PRs closed and their branches deleted. |
| 1 | Release `structure-7da1ba84a66e5199e5c4-fp16` on the public repository; the asset downloads and matches (`5fd9d4e` records it in OPEN-SOURCE.md). |
| 4–7 | Four finished plans archived with links rebased; listening-model checks moved to the episode screen plan; status lines refreshed; every broken link fixed (the only one the checker still flags was this file, until this commit); README and docs index updated (`bdfa4fb`). |
| 8, 10, 11 | ModernBERT training, campaign, export and RunPod tooling deleted behind `archive/modernbert-training` (local tag). The grader and every file hashed into frozen receipts are unchanged. One environment: `requirements.txt` pins the structure-model stack, `.venv` rebuilt with uv, `.venv-structure` removed. Model README rewritten (`03907bb`). |
| 9 | Shipped model's receipts in `ad-detection-model/results/structure-v1/` (`872c17a`). |
| 13–15 | Branch `plan/episode-structure-model` deleted; `.gitignore` gains `.swiftpm/` and `.claude/settings.local.json` (`ea07fef`). The eight checkpoint LFS objects (4.5 GB) were deleted from `.git/lfs`; the tag keeps pointers only. |
| 12 | Waits on OPEN-SOURCE.md step 5, as planned. |

Checked: `scripts/verify.sh fast` passes on the new `.venv` (73 model
tests, 16 diagnostics tests, 51 script tests, Swift packages, resources).
Not run: the simulator tier (only a test comment changed in the app).

Not pushed: these commits and the `archive/modernbert-training` tag are
local. `listenarc-archive`'s `main` still has the Dependabot config until
pushed; the public repository gets these commits through the rewrite in
OPEN-SOURCE.md step 4.

## Left: local data, for the owner

The permission check refused the bulk deletion, so this is left. Run from
the repository root. **Keep** `runs/timing-v1-final/…/split-audit.json`: the
structure model's grader reads it and the frozen receipts hash it.

```sh
cd ad-detection-model/runs
sa=timing-v1-final/8fb4de3cc7a443eaa9bdc9d880936416-timed-seed-20260926-lr-2e-05-epoch-5/split-audit.json
mv "$sa" ../split-audit.keep.json
rm -rf local-smoke* timing-v1-final timing-v1-pod timing-v1-return* timed-diagnostic* \
  integration-smoke bundle-b75f6f1 full-v1 proof export-feasibility-smoke runpod-availability.jsonl
mkdir -p "$(dirname "$sa")" && mv ../split-audit.keep.json "$sa"
rm -rf structure-model/{smoke,proof-overfit,proof-real,proof-shuffled,cpu-base,cpu-pretrained,export-spike,windows-t5g2,windows-4k,windows-dev,windows-4k.log,cache-t5g2.log}
cd ../..
rm -f ad-detection-model/results/timing-v1/*/best-model.safetensors ad-detection-model/results/timing-v1/low-false-positive/*.safetensors
ls -1d app/.build-release/*/ | sed '$d' | sed '$d' | sed '$d' | xargs rm -rf   # keep the newest 3
rm -rf app/Packages/*/.build app/Packages/*/build /private/tmp/listenarc-* ~/Library/Developer/Xcode/DerivedData/ListenArc-*
```

That frees about 50 GB. Keep `runs/structure/`, `structure-model/{base,base-heads,sweep-1,eval-1,swift-human32,swift-dev,parity,runpod-1}`:
the receipts point at them.

---

# The survey (as written before the work)

Each step is one commit (or one local action) and is marked **safe**,
**decide** (needs Matt's call first) or **risky** (hard to undo, or can break
the build or the model's tests).

## What I found

### The public repository is red

- `mattcarrollcode/listenarc` is public and was pushed on December 7 with
  `main` and all five `archive/*` tags. This checkout's `origin` is now the
  private `listenarc-archive`.
- It has **no releases**. `scripts/structure-model.json` points at
  `releases/download/structure-7da1ba84a66e5199e5c4-fp16/…` there, so
  `scripts/fetch-model.sh` returns 404 for everyone. Both CI jobs on `main`
  fail at that step (OPEN-SOURCE.md "Left" step 3).
- Dependabot opened 8 PRs on each repository (16 in all). All CI runs on the
  public ones fail for the same 404. The pip PRs bump
  `ad-detection-model/requirements.txt`, which pins the **retired
  ModernBERT** environment (torch 2.8, transformers 4.56) that CI still
  installs; `libtpu` is in `structure_model/requirements-tpu.txt`.
- New commits here reach the public repository only through
  `scripts/open-source/rewrite_history.py` or the re-clone in OPEN-SOURCE.md
  step 5. Until that happens, the two diverge with every commit.

### Git

| Item | State |
| --- | --- |
| Working tree | Only other sessions' files: `docs/plans/MESHSYNC.md`, the MeshSync row in `docs/plans/README.md`, `.claude/`. `docs/plans/OPEN-SOURCE.md` is committed, not pending. |
| Stashes, worktrees | None; one worktree. |
| Local branch `plan/episode-structure-model` | Fully merged into `main` (last commit December 6). Never pushed. |
| Remote branches | Only `main` plus the Dependabot branches above. |
| Tags | Five `archive/*`. `archive/dev-scripts` and `archive/model-checkpoints` (both on `c6f8865`) are **not on `listenarc-archive`**; they are on the public repo, but rewritten without LFS. |
| LFS | `.git/lfs` is 6.4 GB: mostly the eight 596 MB ModernBERT checkpoints behind `archive/model-checkpoints`. They exist only on this disk. |
| Size | `.git` 9.0 GB (2.6 GB packs + 6.4 GB LFS); 240 commits on `main`. |
| Largest blobs in history | The four 90 MB transcript archive parts and four 32 MB `AdClassifier` weights. Both are handled by the rewrite in OPEN-SOURCE.md §1.4; the private archive keeps them. |

### Plans (`docs/plans/`)

| Plan | Status line says | Reality | Action |
| --- | --- | --- | --- |
| `STRUCTURE-MODEL-RUNPOD.md` | Done December 7 | Done; report in `docs/ad-model/`. The index still calls it "Proposed". | Archive. |
| `STRUCTURE-MODEL-FROM-822.md` | §2–5 done December 6 | Done; the app part moved to `STRUCTURE-MODEL-APP.md`. **Missing from the index.** | Archive. |
| `EPISODE-STRUCTURE-MODEL.md` | Labeling, training and app done | Nothing of its own left; what remains is in `STRUCTURE-MODEL-APP.md`. | Archive. |
| `LISTENING-MODEL.md` | "Active, October 1" | §2 says the redesign was implemented October 1 (single screen, `AppTab` retired). Left: two small-screen device checks. The index row still promises "three tabs (Listen, Shows, Search)", which contradicts it. | Move the checks into `EPISODE-SCREEN.md` or the launch plan; archive. |
| `EPISODE-SCREEN.md` | Third pass implemented | Left: SE-size, largest Dynamic Type and VoiceOver checks, recapture of screenshots 3 and 5. | Keep; update the status line. |
| `STRUCTURE-MODEL-APP.md` | Implemented December 6 except the iPhone run and TestFlight | Matches. Links to the moved `AD-MODEL-NEXT.md` (broken). | Keep; fix the link. |
| `APP-STORE-LAUNCH.md` | "Active, September 30"; progress as of October 3 | Edited December 6, so the date is stale. | Keep; refresh the status line. |
| `SYNC-REMAINING.md` | "Active, September 26" | Untouched since October 3. `MESHSYNC.md` would supersede it. | Keep until the MeshSync decision. |
| `OPEN-SOURCE.md`, `BACKLOG.md`, `MESHSYNC.md` | Active / proposed | Current. | Leave (MESHSYNC and the index row belong to another session). |

### Docs

Broken relative links (11 in all; checked every tracked Markdown file):

- `AD-MODEL-NEXT.md` moved to `archive/` but three files still link to
  `docs/plans/AD-MODEL-NEXT.md`: `README.md:80`,
  `ad-detection-model/README.md:13`, `docs/plans/STRUCTURE-MODEL-APP.md:329`.
  Inside the archived copy, two links were not rebased
  (`archive/AD-MODEL-NEXT.md:11,13`), and `archive/TPU-MODEL-LIFECYCLE.md:184`
  points at the old place.
- `archive/DATA-TRANSFER-AND-SYNC.md:62–67`: five links to a sibling
  `meshsync` checkout outside this repository. Historical; leave, or turn
  them into plain text before the public copy is refreshed.

Docs that contradict the code:

- `ad-detection-model/README.md` still says the shipped model is timed
  ModernBERT from `timing-v1`, documents only `text_ads`, campaign Stage A/B
  and the RunPod pod scripts, and never mentions `structure_model/` (training,
  sweep, export, grading). `structure_labels` has a section.
- `README.md:24` says `AdDetectionCore` holds "engine, rules, decoder, timing
  features and `ad-engine-replay`". It now has four files (817 lines):
  `GemmaTokenizer`, `ModelInput`, `StructureInference`, `TimeFeatures`, and
  no executable. `README.md:80` "what's next" points at the archived
  ModernBERT plan.
- `CLAUDE.md` names the model package as `text_ads`; the live code is
  `structure_model` and `structure_labels`, with shared pieces of `text_ads`.
- `docs/README.md` does not list
  `ad-model/2026-12-06-structure-model-first-run.md` (it is linked from
  elsewhere, so not orphaned).

Overlap, not wrong: `ad-model/2026-12-07-tpu-to-iphone-summary.md` (620
lines) retells much of `structure-model.md`, the run reports and the friction
log, by design as a summary. `ad-model/training-spec.md` is correctly marked
"superseded for the model, still in force for its rules".

### Code

- **App:** clean. The only ModernBERT reference is
  `StructureModel/RetiredModels.swift`, which deletes the old model's caches
  on upgrade; keep it. No TODO/FIXME/HACK markers anywhere in tracked text.
- **`text_ads` (26 modules, about 5,000 lines) is half retired.** The
  structure model imports `data`, `windows`, `time_features`, `decode`,
  `calibrate`, `evaluate`, `grade` and `package`; `grade` and `package` pull
  in the ModernBERT `model` and `predict`, and `package` imports
  `BACKBONE_REVISION`. Reached only by ModernBERT training and its tests:
  `campaign`, `train`, `selection`, `splits`, `source`, `runtime`,
  `window_cache`, `devreport`, `diagnostic`, `export_coreml`,
  `compare_precision`, `finalize`, `proof`, `bundle`, `runpod` (420 lines).
- **ModernBERT-only tests:** `test_campaign`, `test_finalize`,
  `test_cuda_training`, `test_runpod`, and parts of `test_package` and
  `test_timing`. They run in `verify.sh fast` and in CI.
- **ModernBERT pod tooling:** `ad-detection-model/scripts/`
  (`runpod-availability.py`, `setup-runpod.sh`, `train-runpod.sh`) and
  `requirements-runpod.txt`. The December 7 GPU run used
  `structure_model/requirements-gpu.txt` instead.
- **Two Python environments.** `requirements.txt` + `requirements.lock`
  (ModernBERT: torch 2.8, transformers 4.56) is what `.venv`, `verify.sh` and
  CI use. `structure_model/requirements.txt` (torch 2.15, transformers 5.26,
  JAX, flax) is `.venv-structure`. The structure-model tests run under the
  old pins.
- **One-off and spike code** to keep or drop: `structure_model/export_spike.py`
  (the shipping export path; despite the name, keep),
  `structure_model/torch_mirror.py`, `scripts/open-source/rewrite_history.py`
  (needed until OPEN-SOURCE.md step 5, then archive).
- **Committed ModernBERT results:** `ad-detection-model/results/` holds 99
  tracked files (11 MB), all `timing-v1` and `timing-v1-final`, including a
  7 MB `campaign-console.log`. The shipped structure model's own receipts
  (Swift human32 grade, first-run metrics) are **not committed**; they live
  only in the ignored `runs/structure-model/swift-human32/` (59 MB) and
  `eval-1/`.

### Ignored data on this disk (nothing deleted)

| Path | Size | Notes |
| --- | --- | --- |
| `app/.build-release/` | **18 GB** | 42 timestamped `release.sh` builds since September 19, 0.6–1.1 GB each. Only the archives of builds still in TestFlight matter (dSYMs for crash logs). |
| `ad-detection-model/runs/` | **29 GB** | See below. |
| `ad-detection-model/results/timing-v1/**/*.safetensors` | 4.5 GB | Ignored ModernBERT checkpoints (8 files). |
| `.git/lfs/` | 6.4 GB | The `archive/model-checkpoints` objects; only copy (see Git). |
| `ad-detection-model/data/` | 4.5 GB | Corpus and human32. Keep. |
| `ad-detection-model/.venv-structure/` | 1.2 GB | Live. |
| `ad-detection-model/.venv/` | 579 MB | ModernBERT pins, but `verify.sh` uses it. |
| `app/StructureModel` resources | 480 MB | Fetched model. Keep. |
| `corpus-backups/` (ignored parts) | 377 MB | Private transcript archives. Keep. |
| `app/Packages/*/.build`, `*/build` | 850 MB + 82 MB | Rebuildable. |
| `/private/tmp/listenarc-*` | about 2.5 GB | Derived data and test harnesses; rebuildable. |
| `~/Library/Developer/Xcode/DerivedData` | 2.7 GB | Four `ListenArc-*` folders plus another project's. |

`runs/` in detail: `local-smoke` 8.9 GB, `structure-model` 6.9 GB
(`sweep-1` 2.6 GB, `eval-1` 789 MB, `cpu-pretrained` 858 MB, `export-spike`
596 MB, four 430 MB runs), `timing-v1-return` 2.8 GB **and** its own
`timing-v1-return.tar.gz` 2.6 GB, `timing-v1-pod` 2.2 GB, `timing-v1-final`
2.2 GB, `timed-diagnostic` and `integration-smoke` 1.1 GB each, `structure`
537 MB (the labeling runs; the corpus is built from `structure/full`),
`bundle-b75f6f1` 377 MB.

Prunable without losing anything the docs cite, after the receipts are
committed (step 9): all ModernBERT runs (`local-smoke`, `timing-v1-*`,
`timed-diagnostic`, `integration-smoke`, `bundle-b75f6f1`, about 20 GB) and
the structure-model scratch runs (`smoke`, `proof-*`, `cpu-*`, `export-spike`,
`windows-*` caches, about 2.5 GB). Keep `structure/full`, `sweep-1`'s winning
run, `eval-1` and `swift-human32` until the next model replaces them.

### Hygiene

- No credentials in any tracked file (pattern scan for AWS, private-key,
  RunPod, Hugging Face, GitHub and OpenAI-style tokens). `.secrets/` and
  `.env` are ignored and untracked; OPEN-SOURCE.md §1.2 covers the history.
- No tracked `__pycache__`, `.pyc`, `.DS_Store` or generated `.xcodeproj`.
- No real transcripts in the tree: the two sample transcripts are synthetic;
  the transcript archives are ignored. The 1.4 MB
  `AdDetectionCoreTests/Fixtures/structure-parity.json` is still on
  OPEN-SOURCE.md §2.3's spot-check list.
- `.gitignore` gaps: none that leak. Small ones: no rule covers
  `app/Packages/LibraryTransferCore/.swiftpm/` (it is untracked only because
  its contents happen to be ignored; add `.swiftpm/` at the root, as
  `AdDetectionCore` does), and
  `ad-detection-model/.gitignore` still lists `.venv-runpod/`, which no
  longer exists.
- `.claude/settings.local.json` is ignored by a global rule, not this
  repository's. Add `.claude/settings.local.json` to `.gitignore` so a
  fresh clone is safe too.

## Steps

In priority order. Each is one commit unless it says "local".

### Unblock the public repository (do first)

1. **decide** — Create the public release `structure-7da1ba84a66e5199e5c4-fp16`
   and upload the `scripts/package-model.sh` asset (OPEN-SOURCE.md step 3).
   This alone turns CI green on `main`. Owner only (outward action).
2. **safe** — Close the eight Dependabot PRs on `listenarc-archive` and stop
   Dependabot there; the archive does not need updates.
3. **decide** — On the public repository, close the pip PRs against
   `ad-detection-model/requirements.txt` until step 11 settles which
   environment CI pins. Re-run the Actions PRs once step 1 is done and merge
   them if green.

### Plans and docs (safe, no code)

4. **safe** — Move `STRUCTURE-MODEL-RUNPOD.md`, `STRUCTURE-MODEL-FROM-822.md`
   and `EPISODE-STRUCTURE-MODEL.md` to `docs/plans/archive/`, fixing their
   inbound links (`docs/ad-model/2026-12-0{5,6,7}-*.md`, `training-spec.md`,
   `STRUCTURE-MODEL-APP.md`, `structure_labels/__init__.py`'s docstring) and
   their own relative links. Do it after the MeshSync row in
   `docs/plans/README.md` is committed, then update the index rows and the
   "Recently finished" line in the same commit.
5. **safe** — Fold `LISTENING-MODEL.md`'s two remaining device checks into
   `EPISODE-SCREEN.md`'s "Still open"; archive `LISTENING-MODEL.md`; drop its
   index row. Refresh the status lines of `EPISODE-SCREEN.md` and
   `APP-STORE-LAUNCH.md`.
6. **safe** — Fix the 6 broken links around `AD-MODEL-NEXT.md` (3 live
   files point at its old place; 3 links in the archive were not rebased). Point `README.md`'s "what's next" at
   `docs/structure-model.md`'s next-steps section and the backlog.
7. **safe** — `README.md` repository map: describe `AdDetectionCore` as the
   tokenizer, model input, structure inference and time features; drop
   `ad-engine-replay`. Add the first-run report to `docs/README.md`.
8. **safe** — Rewrite `ad-detection-model/README.md` around the structure
   model: layout (`structure_labels`, `structure_model`, the shared parts of
   `text_ads`), the two environments, labeling, training, export and grading
   commands; move the ModernBERT campaign text to a short "Retired" section
   pointing at `archive/modernbert-and-fm-chapters` and
   `docs/ad-model/training-spec.md`. Update `CLAUDE.md`'s one-line package
   description to match.

### Model code

9. **decide** — Commit the shipped model's receipts: copy
   `runs/structure-model/swift-human32/grade/` (metrics, per-ad, per-episode,
   candidate receipt, errors; check for transcript text and absolute paths
   first) and the first run's metrics to `ad-detection-model/results/structure-v1/`.
   Optionally drop the 7 MB ModernBERT `campaign-console.log` in the same
   pass. Must come before any pruning of `runs/`.
10. **risky** — Retire ModernBERT training from `text_ads`, in three commits:
    (a) tag the current `main` as `archive/modernbert-training`;
    (b) delete `campaign`, `train`, `selection`, `splits`, `source`,
    `runtime`, `window_cache`, `devreport`, `diagnostic`, `export_coreml`,
    `compare_precision`, `finalize`, `proof`, `bundle`, `runpod`,
    `ad-detection-model/scripts/`, `requirements-runpod.txt`, and the tests
    that only cover them; (c) cut `grade` and `package` loose from the
    ModernBERT `model`/`predict`, or move the shared modules into
    `structure_model`. Risky because `grade.py` (623 lines) is the human32
    grader; the Swift and Python grades must reproduce the committed
    receipts from step 9 byte for byte before and after. No new grade of
    human32 is run.
11. **risky** — One Python environment for tests and CI: make
    `structure_model/requirements.txt` (plus pytest) the CI and `verify.sh`
    environment, regenerate the lock, retire `requirements.txt`'s
    ModernBERT pins and `.venv`. Depends on step 10, since the ModernBERT
    tests need transformers 4.x. Then re-enable Dependabot pip updates.
12. **decide** — After step 5 of OPEN-SOURCE.md (re-clone from the public
    repository), move `scripts/open-source/rewrite_history.py` behind an
    `archive/open-source-rewrite` tag.

### Git (local)

13. **safe, local** — Delete the merged local branch
    `plan/episode-structure-model`.
14. **decide** — Push `archive/dev-scripts` and `archive/model-checkpoints`
    (with their 4.8 GB of LFS objects) to `listenarc-archive`, or record
    that the checkpoints are given up. Until then, `.git/lfs` is their only
    copy: do not run `git lfs prune` or delete this checkout.
15. **safe** — `.gitignore`: add `.claude/settings.local.json` and a root
    `.swiftpm/`; drop `.venv-runpod/` from `ad-detection-model/.gitignore`.

### Disk (local, nothing committed)

16. **decide, local** — `app/.build-release/` (18 GB): keep the archives of
    builds still in TestFlight or the App Store (their dSYMs), delete the
    rest. Consider pointing `LISTENARC_RELEASE_BUILD_ROOT` outside the repo.
17. **decide, local** — `runs/`: after step 9, delete the ModernBERT runs
    (about 20 GB) and the structure-model scratch runs (about 2.5 GB). If
    any ModernBERT run is worth keeping, keep `timing-v1-return.tar.gz` and
    delete its unpacked twin (2.8 GB).
18. **decide, local** — After step 14, the ignored ModernBERT checkpoints
    in `results/timing-v1/` (4.5 GB) duplicate the tagged ones; delete them.
19. **safe, local** — Rebuildable caches: `app/Packages/*/.build` and
    `build`, `/private/tmp/listenarc-*`, the `ListenArc-*` DerivedData
    folders (about 6 GB in all).

Total reclaimable after the decisions: about 50 GB of the roughly 70 GB
this checkout and its caches use.

## Open questions for Matt

1. Who creates the public release (step 1), and when? CI on the public
   repository stays red until then.
2. Are the eight ModernBERT checkpoints worth 4.8 GB of LFS storage on
   `listenarc-archive` (step 14), or can they go?
3. Do you still want anything from the ModernBERT runs (the return tarball,
   the pod logs), or is the tag plus the committed receipts enough?
4. Which `.build-release` archives back builds still in TestFlight?
5. For step 10, keep `text_ads` as the shared grading package under a new
   name, or fold the shared modules into `structure_model`?
6. Is `SYNC-REMAINING.md` still the launch path, or does it wait on the
   MeshSync decision?
