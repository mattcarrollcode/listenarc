# ModernBERT + episode timing on a Runpod Pod — Phase 4: return to the laptop and the repo

Status: plan, September 25, 2026. Requires [Phase 3](AD-DETECTION-MODERNBERT-POD-3-TRAIN.md)
complete. Nothing on the Runpod volume is deleted until every step below has
verified its copies.

Flow: **Pod → return archive → laptop (verify) → export/calibrate/grade on the
Mac → GitHub (receipts in git, weights as release assets) → teardown.**

**Estimated cost of this phase: under $0.50.** A few minutes of A40 time ($0.49/h)
to build the archive, plus volume storage (~$0.14/day) until teardown. The
download is free, and so is Mac grading. GitHub release assets don't count
against Git LFS quota.

## 1. What comes back

| Item | Size | Destination |
| --- | --- | --- |
| `best-model.safetensors` for every run (timed baseline seeds + text ablation) | ~0.6 GB each | laptop; GitHub release asset for the selected baseline |
| Per-run `config.json`, `inputs.json`, `split-audit.json`, `label-counts.json`, `epoch-*.json`, `training-result.json`, `runtime/*.json` | small | laptop and git |
| Campaign receipt (stages, gate decision, selected run), benchmark/pilot report, preflight report, console logs | small | laptop and git |
| `return-SHA256SUMS.json` + archive checksum | small | laptop and git |
| Training checkpoints (`training-state*.pt`, optimizer state, ~1.8 GB each) | large | **stay on the volume** until teardown; not needed for grading |

No transcript text, per-word predictions or human32 material is added to git by
this phase.

## 2. Build the return archive on the Pod

On the Pod (still running after the campaign, or restarted from stopped):

```bash
cd /workspace/listenarc/ad-detection-model
bash scripts/train-runpod.sh export
```

This reuses `runpod.export` (`text_ads/runpod.py:229`) with the Phase 1 changes:
the expected run list comes from the campaign receipt (2 runs if the gate stopped
the campaign, 5 if not), and the selected run must be timed. It writes
`runs/<campaign>-return.tar.gz` and a `.sha256` next to it.

## 3. Download to this laptop

1. From the laptop, over the Pod's direct TCP SSH:
   `rsync -av --partial -e "ssh -p <port>" root@<host>:/workspace/listenarc/ad-detection-model/runs/<campaign>-return.tar.gz* ad-detection-model/runs/`
   (`--partial` resumes an interrupted transfer; ~3.5 GB for 5 runs).
2. Verify with `shasum -a 256 -c <campaign>-return.tar.gz.sha256`, extract into
   `ad-detection-model/runs/<experiment-id>/` (ignored by git), and run
   `python -m text_ads.runpod verify-return --campaign …`.
3. Check each `best-model.safetensors` against its `training-result.json`
   `checkpoint_sha256`, and each run's `inputs.json` source hashes against the
   frozen commit.
4. Copy the verified archive to a second local location (external drive or other
   backup).
5. **Terminate the Pod.** The archive is on the laptop and all state remains on
   the network volume. If the Pod is already gone, fetch the archive from the
   volume with the S3 API (Phase 2 credentials) instead.

## 4. Export, calibrate and grade on the Mac

Uses the existing `text_ads.finalize` flow (`finalize.py:22`), with Phase 1's
timing support in `export_coreml.py`, `grade.py` and `package.py`:

1. Report development results (selection role only): baseline seed mean and
   spread; timed vs text at seed 20260924 (content loss, ad-time recall, full-ad
   completion, boundary error, ad-free false skips, edge check, strata by episode
   duration and position); the baseline with timing absent.
2. `finalize` on the campaign: FP32 Core ML export of the selected timed run
   (three inputs), development calibration on the calibration role, freeze all 32
   human32 predictions, then read labels and grade once, then package an
   **unqualified** candidate.
3. Swift parity on the packaged candidate (logits and decoded spans) and the
   shipping-path harness, which records timing schema, timing vector hash and
   duration provenance. Simulator runs only; a physical iPhone memory/latency run
   happens only when the user asks for it.
4. Report the known human32 coverage gaps (creative/DAI/multi-break) as
   blockers. No invented annotations.

Mac inference measured 0.61 s per 2,048-token window on the M1 Pro, so
calibration and grading take on the order of an hour; no cloud compute is needed.

## 5. Record it in the GitHub repo

Nothing is pushed or uploaded without the user's approval at that step.

**In git** (small, reviewable), under `ad-detection-model/results/<experiment-id>/`
(new, tracked; `runs/` stays ignored):

- campaign receipt, gate decision, benchmark/pilot and preflight reports,
- per-run config, inputs, split audit, label counts, epoch receipts, training result,
- `return-SHA256SUMS.json` and archive checksum,
- export receipt, calibration receipt, human32 freeze receipt and `metrics.json`,
  `finalize-result.json`, parity receipts,
- `RESULTS.md`: short summary with the development comparison, the human32 grade,
  and measured Pod hours and spend next to the Phase 3 estimate.

**Weights as GitHub release assets** (git itself rejects files over 100 MB):

- A draft release tagged `modernbert-time-<experiment-id>` with the selected
  run's `best-model.safetensors` and the zipped unqualified candidate package
  (each under the 2 GB asset limit).
- The release notes and `results/<experiment-id>/ASSETS.json` record each
  asset's sha256. After upload, download the assets back and verify the hashes.
- Confirm the repository is private before uploading.
- The repo already uses Git LFS for bundled Core ML `weight.bin` under
  `app/ListenArc/Resources/AdModel/`. Use that path only if a candidate later
  becomes **release-qualified** and ships through ListenArc's existing release
  mechanism; an unqualified candidate does not go into the app bundle.

Commit on a branch, open a PR with the results summary, and let the user merge.

## 6. Teardown

Only after §3 and §5 verification succeed and the user approves:

1. Confirm the Pod is terminated (a stopped Pod can still bill for its container
   disk).
2. Delete the network volume (checkpoints and optimizer state go with it; they
   were only needed to resume training). Until then it bills ~$4.20/month.
3. Record the final measured spend in `RESULTS.md`.

**Phase 4 done:** verified weights and receipts exist on this laptop and in a
backup, the selected baseline is exported, calibrated, graded and packaged as an
unqualified candidate, results are in a PR with weights attached to a verified
release, and Runpod resources are deleted or deliberately kept.
