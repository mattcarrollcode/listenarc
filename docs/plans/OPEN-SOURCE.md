# Publishing ListenArc as an open-source repository

Status: active, December 7, 2026. Decisions are in §0. An audit of this repository (working tree,
all 226 commits on every local ref, the five `archive/*` tags and Git LFS),
of the website in `brand/website/` and of the store listing.

Each item is marked **Must** (blocks publishing), **Should** (do before or
soon after) or **Decide** (the owner's call; collected in [§0](#0-decisions)). This file names where sensitive
values live but does not repeat them; keep it that way, because the file will
be public too.

## Summary

- **No credentials were ever committed.** No private key, `.p8`, RunPod, S3,
  Hugging Face, GCP service-account, GitHub or AWS token is in any blob on
  any ref. The `.env` committed in `e27fddd` held placeholders only.
- **The history is kept, but it cannot go public as it is.** It carries full
  ASR transcripts of about 1,000 third-party podcast episodes, Xcode build
  products with a provisioning profile listing two of the owner's device
  UDIDs, and absolute paths into the owner's home folder. Rewrite it with `git filter-repo`
  in a separate mirror clone and push the result to a **new** public
  repository (§1.4); the current private repository stays as the archive.
- **The model weights can be redistributed only under the Gemma Terms of
  Use**, so the repository needs two licences: one for the code, the Gemma
  Terms for the bundled structure model.
- **Size:** the current tree is 423 MB of ordinary Git objects (396 MB of it
  the corpus backups) plus 498 MB in LFS. GitHub's free LFS quota is 10 GiB
  of bandwidth a month, about 20 clones; the model should move out of LFS.

## Progress (December 7, 2026)

Done on `main` (this repository is still private):

- §4: team, bundle ID, App Group and iCloud container in
  `app/Config/ListenArc.xcconfig`, overridable in the git-ignored
  `Local.xcconfig`; scripts read them through `scripts/app-identity.sh`.
- §3: the model's two large files left Git LFS (`.gitattributes` has no LFS
  rule); `scripts/fetch-model.sh` downloads them from a release and checks
  them against `scripts/structure-model.json`; `scripts/package-model.sh`
  makes the asset.
- §2.3: the transcript archives are untracked and git-ignored (still on disk
  and in this repository's history); `human32-labels.tar.gz` added; the two
  sample transcripts are now synthetic.
- §1.1: home paths, the TestFlight group ID and the GCP project/bucket
  (now `LISTENARC_GCP_PROJECT`/`LISTENARC_GCP_BUCKET`) are out of the tree.
- §2, §5: `LICENSE` (Apache-2.0), `NOTICE`, `LICENSES/` (Gemma Terms and
  Prohibited Use Policy, copied December 7, 2026), `TRADEMARKS.md`,
  `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `SECURITY.md`, `AGENTS.md`;
  README, CLAUDE.md and the model docs updated.
- §6: CI (`.github/workflows/verify.yml`) and Dependabot were added, then
  removed December 7, 2026 by decision: one maintainer, tests run locally
  with `scripts/verify.sh`. Actions are off on both GitHub repositories. The
  corpus tier skips without the private data.
- §1.4: `scripts/open-source/rewrite_history.py` makes and checks the
  rewritten mirror.
  Trial run December 7 (`pip install git-filter-repo`): 231 commits on
  `main` and the five `archive/*` tags, 65 blobs stripped (transcripts,
  LFS pointers), committed `__pycache__` removed, every author on the
  noreply address, a 138 MB pack, all checks passed, and `main`'s tree
  identical to this repository's. The largest blobs left are four 34 MB
  copies of the retired MiniLM-based ad classifier (MIT base model) in
  older commits.

Done on `main` and deployed with it (December 7, 2026, before the
repository is public): §7, a `/source` link on every page, and GitHub,
website-hosting and other-builds sections in the privacy policy. Until step
4 below, `/source` leads to a private repository.

Left, in order (owner):

1. Decide D8, D10 and D11 below.
2. Done December 7: this repository is now `listenarc-archive` (private),
   and the public `mattcarrollcode/listenarc` exists.
3. Done December 7: release `structure-7da1ba84a66e5199e5c4-fp16` with the
   `scripts/package-model.sh` asset; `scripts/fetch-model.sh` downloads it.
4. First push done December 7 (rewritten `main` and the five `archive/*`
   tags; secret scanning and push protection on). Rerun the rewrite before
   step 5 so later commits reach it, and turn on private vulnerability
   reporting, which `SECURITY.md` names and which is still off.
5. Re-clone (copying `.env`, `.secrets/` and `ad-detection-model/data/`).
6. Add the Gemma Terms to the app's Acknowledgements and the App Store
   custom licence agreement (already in `STRUCTURE-MODEL-APP.md`).

## 0. Decisions

Decided December 7, 2026 (D1, D2, D4–D6 by the owner; D3, D7 and D9 take
the recommended default and can still change):

| # | Question | Decision |
| --- | --- | --- |
| D1 | **History** | **Keep it, rewritten** with `git filter-repo` in a mirror clone and pushed to a new public repository (§1.4). Not a squashed copy, and not the existing GitHub repository made public. |
| D2 | **Code licence** | **Apache-2.0** for the code. The model weights stay under the Gemma Terms; the name, icon and brand art are not licensed (§2). |
| D3 | **Model weights** | **Out of the repository**: a GitHub Release asset of the public repository, fetched by `scripts/fetch-model.sh` and checked against a pinned SHA-256 (§3). |
| D4 | **Datasets** | **Labels, no transcripts**: `structure-corpus-v1` (typed chapter labels) and human32's annotations and manifest are published; every transcript is removed from the tree and the history (§2.3). The 1,000-episode `text-corpus-v1` ad labels stay private for now. |
| D5 | **Human32 in public** | **Published** (annotations and manifest, no transcripts or audio). It stays this project's frozen grade: CONTRIBUTING says it is graded once and never used for fitting, calibration or selection. |
| D6 | **Personal docs** | **Kept** as project history. |
| D7 | **Bundle identity** | `app.listenarc` and your team stay the defaults; contributors override them in a git-ignored `app/Config/Local.xcconfig` (§4). |
| D7a | **Author email** | All commits rewritten to your GitHub noreply address (§1.4). |
| D9 | **Contributions** | Issues and pull requests welcome, no CLA; contributions are under Apache-2.0 (its §5). |

Still open, only the owner can decide:

| # | Question | Options and a recommendation |
| --- | --- | --- |
| D8 | **Name and brand** | Register the ListenArc trademark (or check it is clear) before publishing; license code but **not** the name, icon or brand art (§8). |
| D10 | **Seller** | The launch plan's open individual-or-LLC choice also decides who holds the copyright line (`brand/app-store/metadata/copyright.txt`, LICENSE) and who is liable for the ad-skipping product. |
| D11 | **Contact aliases** | `CODE_OF_CONDUCT.md` and `TRADEMARKS.md` use `hello@listenarc.app`, `SECURITY.md` uses `support@listenarc.app` (and GitHub's private reporting). Add `security@` and `conduct@` aliases if you want them separate. |

## 1. Secrets, personal data and history

### 1.1 Working tree

| Mark | Finding | Action |
| --- | --- | --- |
| Must | `.secrets/` (App Store Connect `.p8`, `runpod-api-key.txt`, `s3-api-key.txt`) and `.env` are ignored (`.gitignore`) and untracked. The three key files are mode `644` inside a `700` folder. | Never committed (§1.2), so a rewrite of the history cannot carry them. Optionally `chmod 600` the keys. |
| Must | The owner's home path appears in 9 tracked files: `ad-detection-model/results/timing-v1-final/{finalize-result.json, finalize.log, grade.log}`, `…/human32-grade/{candidate-receipt.json (24×), errors.md}`, and five archived plans (`APP-AUDIT-FIXES.md`, `AD-DETECTION-MODERNBERT-RUNPOD.md`, `FEEDBACK.md`, `DATA-TRANSFER-AND-SYNC-IMPLEMENTATION.md`). | Make the paths repo-relative, or drop the results (§3). |
| Should | The TestFlight external group ID ("Family") is written out in `docs/plans/archive/PERFORMANCE-AUDIT.md` (added in `b85a7f4`). Not a secret, but it identifies a private tester group. | Remove it from the published copy. |
| Should | `docs/plans/archive/LIVE-SYNC-IMPLEMENTATION.md:136` and four scripts name the Apple team ID (see §4). | See §4. |
| Should | GCP project and bucket are hard-coded: `ad-detection-model/structure_labels/session.py:38-40` (`PROJECT`, `BUCKET`). Not secrets, but they name your billing project. | Read them from the environment, with no default. |
| OK | Emails in the tree are only the `listenarc.app` aliases (`hello@`, `support@`, `privacy@`) and `test@example.com`. Your name appears as author in `copyright.txt`, the friction log and `@mattcarrollcode` owner lines in archived plans; fine for an open-source author. | None, or D6. |

### 1.2 History (all refs and tags)

Scanned every blob reachable from `main`, `plan/episode-structure-model` and
the five `archive/*` tags (5,986 blobs) for key, token and credential
patterns, and every path ever committed.

| Mark | Finding | Commits |
| --- | --- | --- |
| OK | No private key, App Store Connect key, RunPod, S3, Hugging Face, GCP, GitHub, AWS or Slack credential in any blob. The real ASC key ID and issuer ID never appear. | all |
| OK | `.env` was committed with **placeholder** values (`your…`) only, then deleted. | added `e27fddd`, removed `5de2763` |
| OK | `scripts/release.sh:31-32` shows an example key ID and issuer ID; they are not yours. | |
| Must | Xcode build output was committed: `app/.build-device/` (incl. `ListenArc.app` and the pre-rename `Dop.app`, each with `embedded.mobileprovision`) and `app/Packages/*/build/`. The profile names your team and lists **two device UDIDs**; the same UDIDs are in two `XCBuildData/…/build-request.json` files. | `9ea0113`, `216d29e` … removed `dce4ba6` |
| Must | Third-party transcripts: `ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-a[a–e]` (5 files, 388 MB), `human32-text.tar.gz` (7 MB); earlier `benchmarks/data/transcripts/*` and `data/browser-inbox/*.json` (one holds a podcast's contact address). | from `8f10aba`; corpus from `bfe0e37`; in `main` today |
| Must | The owner's home path in 137 historical paths (manifests, reports, release metadata). | many |
| Should | `benchmarks/devicebench/build.sh` held your personal email; commit author emails are a personal address (208 commits) and a Gmail address (17). | `archive/benchmarks` |

### 1.3 Refs that exist only here

`git ls-remote origin` shows `main` and three tags (`archive/benchmarks`,
`archive/modernbert-and-fm-chapters`, `archive/retired-ad-models`). Local only:
tags `archive/dev-scripts` and `archive/model-checkpoints` (eight 596 MB
safetensors checkpoints), and branch `plan/episode-structure-model`. If the
existing GitHub repo were flipped to public, the pushed tags and all their LFS
objects would go public with it.

### 1.4 Keeping the history (D1)

**Why a new repository.** Force-pushing rewritten history over
`mattcarrollcode/listenarc` and making it public would not remove the old
objects: GitHub keeps commits reachable by hash (and through cached views and
forks) and keeps LFS objects until the repository is deleted. So the rewrite
goes to a new, empty repository, and the current one stays private as the
unrewritten archive.

**Must: the rewrite**, by `scripts/open-source/rewrite-history.sh`, run in a
fresh `git clone --mirror` of this repository, never in a working checkout:

1. **Refs:** `main` and the five `archive/*` tags (so the `archive/*`
   convention in `CLAUDE.md` still works). The local branch
   `plan/episode-structure-model` is not published.
2. **Paths removed from every commit:**
   - transcripts: `ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-*`,
     `…/human32-text.tar.gz`, `benchmarks/data/`, `data/`,
     `ad-detection-model/data/`, the sample transcripts
     (`app/*/DebugResources/SampleTranscript*.json`) and any other path the
     script's transcript scan finds;
   - build products: `app/.build-device/`, `app/.build*/`, `app/build/`,
     `app/Packages/*/build/`;
   - every Git LFS path (structure model, retired ad models, checkpoints), so
     the public repository has no LFS objects; older commits then build only
     after `scripts/fetch-model.sh` (§3);
   - `.env`, `.env.example` (placeholders only, but nothing to keep).
3. **Text replaced in every blob** (`--replace-text`, rules generated at run
   time so no value is written into the script): the home path → a
   neutral path, device UDIDs (regex) → `<device>`, the TestFlight group ID
   from `.env` → `<beta-group>`, personal email addresses → the noreply
   address.
4. **Authors** (`--mailmap`): every commit's author and committer to the
   GitHub noreply address.
5. **Commit hashes** change. `git filter-repo` rewrites abbreviated hashes
   in commit messages; hashes cited inside docs (for example in archived
   plans) are left stale. The run keeps `filter-repo/commit-map` in the
   private archive to translate them.

The rewrite has to be rerun at publish time, because `main` keeps moving;
the script is idempotent from a fresh mirror.

**Must: check the result** before any push: rescan every blob for
credentials, UDIDs, `/Users/`, personal emails and transcript-shaped JSON,
confirm `git lfs ls-files --all` is empty, and compare the rewritten `main`
tree with this `main` minus the removed paths.

**Should:** turn on GitHub secret scanning and push protection on the new
repository before the first push.

## 2. Licensing

### 2.1 Code

| Mark | Finding | Action |
| --- | --- | --- |
| Must | No `LICENSE` file. `NOTICE` holds only the Gemma notice. | Add `LICENSE` for the code (D2) and keep `NOTICE`. |
| Should | No SPDX headers. | Optional; a top-level licence is enough. |
| OK | No third-party Swift packages: `app/project.yml` lists only the local `LibraryTransferCore` and `AdDetectionCore`. Python deps (`ad-detection-model/requirements*.txt`: torch, transformers, tokenizers, safetensors, coremltools, numpy; JAX for `structure_model`) are installed, not vendored. | None. |

### 2.2 Model weights

| Mark | Finding | Action |
| --- | --- | --- |
| Must | `app/ListenArc/Resources/StructureModel/StructureModel.mlpackage/…/weight.bin` (492 MB, LFS) and `merges.bin` (6.2 MB, LFS) are a **model derivative of T5Gemma 2** (`google/t5gemma-2-270m-270m`), so redistribution is under the **Gemma Terms of Use**: give recipients a copy of the terms, pass on the use restrictions (Prohibited Use Policy) as an enforceable condition, mark the modifications (done in `NOTICE`), and keep the "Gemma is provided under…" notice. | Add the full terms as `LICENSES/Gemma-Terms.txt` (the app plans already call for `Resources/Licenses/Gemma-Terms.txt`); state in `README` and `LICENSE` that the code licence **does not** cover the weights or `vocabulary.json`/`merges.bin`, which are under the Gemma Terms. |
| Should | `vocabulary.json` (3.3 MB, pruned T5Gemma 2 vocabulary) is a Gemma derivative too. | Same licence note. |
| OK | Labels came from Gemma 4 31B, which the repo's own records list as Apache-2.0 (`docs/structure-model.md:101`); Gemma's terms claim no rights in outputs. | None. |
| OK | ModernBERT (Apache-2.0) weights are no longer in the tree; they live only in LFS objects behind `archive/modernbert-and-fm-chapters` (299 MB and 598 MB) and are not in a fresh repo. | None. |
| Should | Older Core ML classifiers (`AdClassifier*`, `AdEpisode*`, from MiniLM-family bases) exist only in history. | Gone with a fresh repo. |

### 2.3 Datasets

| Mark | Finding | Action |
| --- | --- | --- |
| Must | `ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-*` (388 MB) are full word-timed ASR transcripts of ~1,000 episodes of third-party shows; `human32-text.tar.gz` (7 MB) has 32 more (the first record is an episode of *The Daily*). Transcripts are derivative works of copyrighted audio; publishing them is redistribution you have no licence for. | Remove from the tree and the history (D4, §1.4). In their place, publish `human32-labels.tar.gz`: human32's manifest and annotations without transcripts or audio. |
| Must | `app/ListenArc/DebugResources/SampleTranscript.json` (16 KB) is a real transcript of NPR's *The Indicator from Planet Money*; `SampleTranscriptLarge.json` (132 KB) contains real ad copy (opens with a Monday.com read). | Replace with synthetic text, as `brand/app-store/capture.sh` already does for screenshots. |
| Should | `ad-detection-model/corpus-backups/structure-corpus-v1.tar.gz` (0.8 MB) holds Gemma-4 labels only, but generated chapter titles and summaries can paraphrase or quote episodes; `data/human32` annotations are your own work. | Published (D4) under Apache-2.0 with the code. Checked for quoted transcript text before publishing. |
| Should | `ad-detection-model/results/timing-v1-final/human32-grade/{per-ad,per-episode,predictions}.json` and `errors.md` name episodes and give ad spans; no transcript text found. | Keep or drop with §3; strip absolute paths. |
| Should | `app/Packages/AdDetectionCore/Tests/AdDetectionCoreTests/Fixtures/structure-parity.json` (1.4 MB): first texts are synthetic. | Spot-check it for real transcript text. |
| OK | No SponsorBlock data (CC BY-NC-SA) in the tree; it was removed in `e27fddd`. | None. |

### 2.4 Fonts and assets

| Mark | Finding | Action |
| --- | --- | --- |
| OK | Literata (app, `Resources/Fonts/*.ttf`) ships with `Resources/Licenses/Literata-OFL.txt`. Manrope and DM Mono (website) have `assets/fonts/*-OFL.txt`. | None. |
| Must | Brand assets (`brand/identity/`, app icons, `brand/app-store/*.png`, `brand/website/assets/`, `brand/mockups/website-mock.png`) would fall under the code licence by default. | Exclude them from the code licence in `LICENSE`/`NOTICE` ("all rights reserved; the name and marks are not licensed") or license them separately (D8). |
| Should | The App Store screenshots and press images: the launch plan (§1 #6) already found real publishers' artwork in earlier captures. | Check every published image shows only fictional shows and original art. |

## 3. Size and Git LFS

| Mark | Finding | Action |
| --- | --- | --- |
| Must | Current LFS on `main`: `weight.bin` 492 MB + `merges.bin` 6.2 MB. LFS across all local refs: 6.8 GB (mostly the eight checkpoints behind `archive/model-checkpoints`). GitHub Free/Pro includes 10 GiB LFS storage and **10 GiB bandwidth a month** per account; forks' downloads count against the parent; overage is metered (about $0.07/GiB-month stored, $0.0875/GiB downloaded), or LFS is blocked for the month at a $0 budget. A public repo with a 498 MB LFS checkout exhausts the free bandwidth in about 20 clones, and CI clones count. | Move the model out of LFS (D3): attach `StructureModel.mlpackage` (zipped) and `merges.bin` to a GitHub Release (no bandwidth charge) or a Hugging Face model repo, pin the SHA-256 in `StructureModel/manifest.json`, and add `scripts/fetch-model.sh`, called by `verify.sh` (which already detects unresolved LFS pointers). Drop the LFS rules from `.gitattributes`. |
| Must | `corpus-backups/` is 396 MB of ordinary Git objects in `main` (five 90 MiB parts; GitHub warns above 50 MB a file). | Remove (§2.3). |
| Should | `ad-detection-model/results/` (99 files, 11.4 MB): run receipts and logs. | Keep the final receipts the docs cite; drop logs; strip paths. |
| OK | Without the corpus and LFS, the cleaned tree is about 28 MB, 11 MB of it `results/`. | |

## 4. Personal and infrastructure identifiers

| Mark | Finding | Action |
| --- | --- | --- |
| Should | Apple team ID hard-coded in `app/project.yml:34,209,257,299,353`, `scripts/install_listenarc.sh:109`, `scripts/release.sh:226` (export options plist), `scripts/cloudkit-schema.sh:7` (env-overridable default). Team IDs are public in every signed app, but contributors cannot build with yours. | Move `DEVELOPMENT_TEAM` and the bundle prefix to a git-ignored `app/Local.xcconfig` (with a committed `Local.xcconfig.example`) via XcodeGen `configFiles`; read the team from the environment in the scripts. |
| Should | Bundle IDs `app.listenarc` (+ `.widgets`, `.watchkitapp`, `.watchkitapp.complications`, `.tests`; `project.yml:3`), App Group `group.app.listenarc`, iCloud container `iCloud.app.listenarc` (`ListenArc.entitlements`, `Widgets/ListenArcWidgets.entitlements`, `project.yml:79-81,253`, `Shared/UpNextSnapshot.swift`, `Sync/CloudLibrarySync.swift`, `brand/website/support.html`). Anyone else's build collides with these on the App Store and in CloudKit. | Derive the group and container from the bundle prefix in the xcconfig; read them in code from `Info.plist` instead of literals. Keep `app.listenarc` as the default for your builds (D7). |
| Should | `scripts/testflight.py:94` looks the app up by bundle ID; `.env` holds the "Family" beta group ID. | Fine once the bundle ID is configurable. |
| Should | GCP project/bucket (§1.1); RunPod S3 endpoints and volume conventions in `ad-detection-model/text_ads/runpod.py`, `scripts/{setup,train}-runpod.sh`, `scripts/runpod-availability.py`. | Read from environment; document in the model README. |
| OK | `/private/tmp/listenarc-*` derived-data defaults are generic. | None. |

## 5. Contributor-facing docs

| Mark | Finding | Action |
| --- | --- | --- |
| Must | `README.md` assumes your machine: LFS pull of the model, `scripts/release.sh` with your ASC key, "connected, trusted iPhone". | Rewrite Build for an outsider: clone, `scripts/fetch-model.sh`, `xcodegen`, simulator build with `CODE_SIGNING_ALLOWED=NO`, `verify.sh fast`; device builds with their own team (§4); release is maintainer-only. Add a licences section (§2). |
| Must | No `LICENSE`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `SECURITY.md`. | Add all four. SECURITY: private reporting address (`security@` or GitHub private vulnerability reporting). CONTRIBUTING: the verify tiers, the human32 rule, English-only detection, commit style, contributions under Apache-2.0. |
| Should | `CLAUDE.md` is the only agent file; no `AGENTS.md`. It refers to `.secrets/`, `archive/*` tags (rewritten and published with the history, §1.4), and "don't drive a physical iPhone". | Keep `CLAUDE.md` (useful to contributors using Claude Code), add `AGENTS.md` as a pointer or symlink, and keep the secrets rule. `.claude/` (local settings) stays untracked. |
| Should | `ad-detection-model/README.md`, `docs/release.md`, `docs/testing.md`, `docs/device-acceptance.md`, `ad-detection-model/corpus-backups/README.md` describe restoring data that will not be public. | Say what is public (labels, human32 annotations, manifests with feed URLs and GUIDs) and what is not (transcripts, audio). |
| Should | `docs/plans/` and `docs/plans/archive/` (51 files) are internal working notes. | Kept (D6); the history rewrite covers the items in §1. |
| Should | `ad-detection-model/__pycache__/`, `.pytest_cache/`, `.DS_Store` exist locally (all ignored). | None: ignored files are never in the history. |

## 6. CI and scripts

Decided December 7, 2026: no CI and no Dependabot. The rows below are
the original audit.

| Mark | Finding | Action |
| --- | --- | --- |
| Must | No `.github/` at all. | Add GitHub Actions on macOS runners: `verify.sh fast` (Python tests + Swift package tests), `verify.sh resources` and a simulator build with `CODE_SIGNING_ALLOWED=NO`. Cache the fetched model by its SHA-256 instead of using LFS (§3). |
| Should | `verify.sh corpus` and the corpus-dependent model tests need `ad-detection-model/data/` (ignored, 4.5 GB locally). | Skip them cleanly when the data is absent; CI runs only the synthetic-fixture tests. |
| Should | `scripts/release.sh`, `scripts/testflight.py`, `scripts/asc_metadata.py` and `scripts/cloudkit-schema.sh` need your ASC key and team. They read credentials from `.env`/environment and never contain them. | Keep, labelled maintainer-only. If releases move to Actions, store the key as an encrypted secret in a protected environment, never on pull-request workflows from forks. |
| Should | Fork pull requests must never see secrets or run the release. | `pull_request` (not `pull_request_target`) for CI; restrict Actions permissions to read. |
| Should | Dependabot for Actions and `requirements*.txt`. | Enable. |

## 7. Website (`brand/website/`)

| Mark | Finding | Action |
| --- | --- | --- |
| OK | No analytics, trackers or third-party scripts; only `script.js`. Fonts are self-hosted with licences. Headers in `vercel.json`. | None. |
| Must | No link to the source anywhere (`index.html`, `press.html`, footer). | Add a "Source on GitHub" link in the footer and press kit, and an "Open source" line on the home page once the repo exists. |
| Must | `privacy.html` covers only the app. Once public: issues and pull requests on GitHub are public and governed by GitHub's policy; users may paste diagnostics or ad-correction exports that contain transcript excerpts. | Add a "GitHub" paragraph: what is public there, and to email diagnostics instead of attaching them to issues. Also add one line for site visitors (Vercel serves the site and keeps request logs). Update the effective date. |
| Should | `privacy.html` and `press.html` speak for "we, the people who make it" and the App Store builds. Self-built copies and forks are not covered. | Say the policy covers builds distributed by ListenArc through the App Store and TestFlight. |
| Should | `support.html` asks beta testers to email; bug reports could go to GitHub Issues. | Add an Issues link next to email. |
| Done | `/beta` redirected to `/support#beta`. | It now opens the public TestFlight link (December 7, 2026). |
| Should | `brand/website/README.md` and `docs/release.md#website` describe the Vercel project deploying on every push to `main`. | Confirm the Vercel project is connected to the new repository, and that preview deployments from fork PRs are off. |
| Should | `sitemap.xml`, `robots.txt`, OG image. | No change needed beyond a new page if one is added. |

## 8. Product and legal risks

| Mark | Finding | Action |
| --- | --- | --- |
| Decide | **Trademark.** The name "ListenArc", the mark and the domain are yours but nothing in the repo reserves them; an open-source licence invites forks that ship under the same name. | Search and register the mark (D8); add `TRADEMARKS.md`: forks must rename and use their own icon. |
| Should | **Ad skipping.** The subtitle "Podcasts, minus the ads", keyword `skip ads,ad skipper`, home page "Podcasts. Minus the ads." Publishers depend on ad revenue; a public, reusable ad detector raises the profile. Ad skipping by a player on the user's own device is a common feature, but publisher complaints and App Review are the practical risks. | Keep the framing on the listener's choice and Undo (already in the review notes). Consider whether publishing the trained detector separately from the app changes the risk; get legal advice if the project is under an LLC (D10). |
| Should | **Gemma Prohibited Use Policy** must reach end users: App Store Connect custom licence agreement (already in `STRUCTURE-MODEL-APP.md`), and now also the repo (§2.2). | Do both before publishing. |
| Should | **Export compliance.** Open source with encryption (`LibraryTransferCore/LibraryArchive.swift`, nearby sync TLS) using only Apple's standard crypto; `ITSAppUsesNonExemptEncryption` is set in the three `Info.plist`s. Publicly available source with standard cryptography needs no BIS notification under current EAR §742.15(b). | Confirm no non-standard cryptography; keep the Info.plist answer. |
| Should | **App Store listing.** Copyright line `2026 Matt Carroll` (`brand/app-store/metadata/copyright.txt`). Nothing else in the listing changes; the review notes do not mention a demo account. | Align the copyright holder with LICENSE (D10). |
| Should | **Clones on the App Store.** Apple may reject copies of your app as spam (Guideline 4.3) but you may need to report them. | Covered by TRADEMARKS.md and D8. |

## 9. Order of work

See [Progress](#progress-december-7-2026): the work in this repository is
done; what is left is the owner's, in that order.
