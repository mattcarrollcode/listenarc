# ModernBERT on Runpod A100: executable handoff

## 1. Outcome and status

Train the current full-backbone text-only ModernBERT detector on one rented A100,
using only the preserved 1,000 transcript/final-annotation pairs from 399 shows.
Return the selected model to the Mac for Core ML conversion and final grading on
the user's 32 manually annotated episodes. Do not acquire or label more data.
Do not use SponsorBlock, retired weights, or human32 labels for fitting, selection,
threshold tuning, early stopping, or hyperparameter decisions.

The code changes in this handoff implement CUDA/BF16 training, checkpoint recovery,
training-only validation, archive restoration, timing pilot, export and verification.
They have NOT been executed on an A100 during preparation. The on-Pod pilot and
smoke below are mandatory acceptance tests, not steps we claim already passed.
No paid Pod was launched, and local Mac training remains stopped.

The scientific/release requirements in
[AD-DETECTION-MODERNBERT-TRAINING.md](../../ad-model/training-spec.md) remain
authoritative. This is an execution workflow, not permission to weaken those gates.

## 2. What is included

| File | Purpose |
| --- | --- |
| `ad-detection-model/requirements-runpod.txt` | Pinned Linux training dependencies; no Core ML dependency |
| `ad-detection-model/scripts/setup-runpod.sh` | Isolated environment, data restore, pinned backbone download, preflight |
| `ad-detection-model/scripts/train-runpod.sh` | Benchmark, smoke, guarded campaign/resume, return export |
| `ad-detection-model/text_ads/runpod.py` | Checksums, restricted extraction, A100 checks, timing, packaging |
| `ad-detection-model/text_ads/train.py` | CUDA BF16, runtime receipts, portable identity, progress and checkpoint state |
| `ad-detection-model/text_ads/campaign.py` | Fixed four-run experiment, development-only model selection |

The backups are already tracked in Git: five corpus archive parts and the human32
text archive (about 377 MiB total). No separate data service or per-file upload is
needed. A shallow clone avoids downloading obsolete model history.

Cloud restoration extracts the full corpus plus only human32's manifest, inventory
and transcripts for leakage checks. It does NOT extract the manual labels, original
review package or audio. Important: the tracked compressed human32 backup still
exists in the cloned repository. This is enforced non-use by the training code,
not an access-control boundary against someone intentionally opening that archive.
Do not open it during model development. Keep the repository and Pod private.

## 3. Publish this preparation before cloning

These new changes must be committed and pushed before a fresh GitHub clone has
them. Preparation itself does not push or publish anything. On the Mac, review:

```bash
cd .
git status --short
git diff --check
git diff -- ad-detection-model plans
```

Stage only this workflow's files (do not stage the unrelated cleanup script):

```bash
git add ad-detection-model/.gitignore ad-detection-model/README.md \
  ad-detection-model/requirements-runpod.txt ad-detection-model/corpus.py \
  ad-detection-model/scripts/setup-runpod.sh \
  ad-detection-model/scripts/train-runpod.sh \
  ad-detection-model/text_ads/runpod.py ad-detection-model/text_ads/train.py \
  ad-detection-model/text_ads/campaign.py ad-detection-model/text_ads/data.py \
  ad-detection-model/text_ads/finalize.py \
  ad-detection-model/tests/test_runpod.py ad-detection-model/tests/test_cuda_training.py \
  ad-detection-model/tests/test_corpus.py ad-detection-model/tests/test_finalize.py \
  docs/plans/AD-DETECTION-MODERNBERT-RUNPOD.md docs/plans/README.md \
  docs/plans/AD-DETECTION-MODERNBERT-COLAB.md
git diff --cached --stat
git commit -m "Prepare reproducible ModernBERT CUDA training on Runpod A100"
git push origin HEAD
git rev-parse HEAD
git branch --show-current
```

Record the commit and branch displayed. Use that exact commit on the Pod. If GitHub
credentials or branch policy block the push, resolve that before buying GPU time.
Existing dataset archives must appear in `git ls-files ad-detection-model/corpus-backups`.

## 4. Rent the right Pod and storage

In the Runpod console:

1. Add an SSH public key to your account. Never upload a private key.
2. Choose a data center with an available **single A100 80GB**. A full A100 40GB
   should also fit the conservative microbatch-one recipe; its timing is measured
   separately. Do not choose a MIG slice, Serverless endpoint, or multi-GPU cluster.
3. Create a **100GB network volume** in that data center. Attach it during Pod
   creation at `/workspace`. Confirm the console calls it a NETWORK volume, not
   merely a volume disk. We require 50 GiB free after installation/restoration.
4. Choose an **on-demand Secure Cloud Pod**, with at least 8 vCPUs and 32GB host RAM
   (64GB preferred), plus about 30GB container disk. Avoid interruptible/spot for
   the first successful campaign.
5. Select **Runpod PyTorch 2.8.0 — Prebuilt PyTorch 2.8 with CUDA 12.8**, as
   requested. Enable SSH and a terminal. Both Python 3.11 and 3.12 template variants
   are supported; setup checks the actual interpreter rather than assuming a
   particular Ubuntu release. Record the template image tag/digest from the console
   for replacement Pods. The script installs the SAME PyTorch 2.8.0 CUDA 12.8
   version into an isolated environment, leaving prebuilt/global packages untouched.
6. Check the displayed hourly GPU/CPU and storage charges before launching. No
   script creates resources, purchases credits, or terminates the Pod for you.
7. Connect using the console's SSH command or web terminal. For later `scp`, use
   the **direct SSH-over-TCP** hostname/port shown in Connect, not an SSH proxy that
   does not support file transfer.

Network storage is independent of Pod deletion, unlike the default volume disk.
It is still not your only backup. Container filesystem files disappear on restart;
all important paths below are under `/workspace`.
[Runpod storage](https://docs.runpod.io/pods/storage/types),
[network volumes](https://docs.runpod.io/storage/network-volumes),
[connection options](https://docs.runpod.io/pods/connect-to-a-pod).

## 5. Clone and install — Pod terminal

Replace `YOUR_PUSHED_BRANCH` and `YOUR_RECORDED_COMMIT` once. For a private repo,
authenticate through your normal GitHub mechanism or a short-lived read-only token
at the credential prompt. Do not put a token in the clone URL or shell history.

```bash
cd /workspace
git clone --depth 1 --branch YOUR_PUSHED_BRANCH \
  https://github.com/mattcarrollcode/listenarc.git listenarc
cd /workspace/listenarc
git rev-parse HEAD
test "$(git rev-parse HEAD)" = YOUR_RECORDED_COMMIT
python3 --version
nvidia-smi
findmnt /workspace
df -h /workspace
```

Do not proceed if the commit differs. If basic utilities are absent in the template,
install them in its terminal (as root, or with sudo):

```bash
apt-get update
apt-get install -y git tmux util-linux
```

Then:

```bash
cd /workspace/listenarc
bash ad-detection-model/scripts/setup-runpod.sh
```

Setup installs the official PyTorch 2.8.0 CUDA 12.8 wheel and pinned training
dependencies, verifies every backup part and combined archive hash, safely
restores into a fresh directory, downloads only the pinned public ModernBERT
revision, and checks data eligibility, CUDA/BF16, A100, disk space and mount path.
No GPU fitting starts during setup. An existing data directory is validated, never
overlaid. Partial/corrupt data causes failure; preserve it for diagnosis and restore
to a fresh location rather than bypassing verification.
[Official PyTorch wheel instructions](https://pytorch.org/get-started/previous-versions/).

If `python3` differs from the template's prebuilt interpreter, use `PYTHON_BIN=python`
before the setup command after checking `python --version`. Both supported versions
provide `venv`; if its ensurepip component is missing, install the matching distro
venv package, not a different Python version. Do not upgrade global template packages.

Expected data counts: frozen roles 800/100/100; eligible **793 train, 99 selection,
100 calibration**. Seven ASR/language exclusions and one historical review-binding
exclusion are intentional. Historical missing bindings are disclosed, not repaired
by changing labels. Human32 is not an additional training source.

Environment lives in `.venv-runpod`; Hugging Face and pip caches live in
`ad-detection-model/runs/runpod-cache`. Existing Mac `.venv` is not copied or used.
`runs/runpod-preflight.json` records hardware/runtime versions and backbone digest.
After setup, all model-loading commands use offline mode. Do not substitute a
floating backbone revision or silently upgrade packages to work around an error.

## 6. Mandatory tests, measured pilot, and smoke

```bash
cd /workspace/listenarc/ad-detection-model
.venv-runpod/bin/python -m unittest discover -s tests
bash scripts/train-runpod.sh benchmark
bash scripts/train-runpod.sh smoke
```

The benchmark uses actual training-role windows at 2,048 tokens, full backward,
BF16, AdamW, and accumulation 16. It warms up on 16 windows then times 32. Weights
are discarded. `runs/runpod-benchmark.json` reports seconds/window and training-only
hours per epoch and for 20 epochs. These exclude validation, checkpoint writes,
tokenization and Mac export/grading. Use the actual first full epoch for the real
ETA. Multiply estimated GPU hours by the console hourly price and add storage.
Do not assume an advertised A100 speed or promise a completion date before timing.

The smoke trains one development episode for one epoch and evaluates one selection
episode, with the SAME full 2,048-token context and BF16 policy. It writes only
`runs/runpod-smoke`, never a shipping candidate. Verify:

```bash
cat runs/runpod-benchmark.json
cat runs/runpod-smoke/training-result.json
cat runs/runpod-smoke/config.json
```

Proceed only with finite losses, a saved best checkpoint, completed validation,
plausible memory use, no CUDA/SDPA errors, and an acceptable estimated bill.
The campaign wrapper rejects a missing smoke or a pilot from different source code.
For a failed smoke, inspect the error first. Resume it with the SAME arguments plus
`--resume` only if a state checkpoint exists; otherwise rename the failed directory
to a unique diagnostic name before a fresh attempt. Never pretend smoke is final.

## 7. Run the complete campaign, detached from your laptop

```bash
cd /workspace/listenarc/ad-detection-model
tmux new-session -s modernbert
bash scripts/train-runpod.sh campaign
```

Detach with **Ctrl-B, then D**. Reconnect using `tmux attach -t modernbert`.
Closing SSH after detaching does not stop the process. A `flock` guard refuses a
second concurrent campaign writing to the same directory. There is no automatic
paid-Pod restart provisioner or secret background launcher.

The predeclared experiment runs sequentially on the one GPU:

1. Seed 20260924 at learning rate 1e-5.
2. Seed 20260924 at learning rate 2e-5.
3. The better development-selected rate at seed 20260925.
4. That same rate at seed 20260926.

Each is at most five epochs with existing patience-two stopping. Same pinned
ModernBERT-base backbone, three dense output heads, 2,048 tokens, 512 overlap,
microbatch 1, effective batch 16. BF16 autocast retains FP32 parameter/optimizer
storage. No FP16 GradScaler is needed for BF16. SDPA is used; no extra FlashAttention
build, adapters, quantization, context truncation, or new data is introduced.
Selection uses only the frozen development role with safety-constrained ranking.

Run directory is **`runs/runpod-a100-v1`**, separate from stopped Mac `runs/full-v1`.
Do not resume an old Mac checkpoint under this new numerical policy.

## 8. Monitor, interrupt, and resume

From another terminal:

```bash
cd /workspace/listenarc/ad-detection-model
tail -f runs/runpod-a100-v1/console.log
nvidia-smi
df -h /workspace
```

Logs identify initialization, model loading, epoch, windows, cumulative loss,
learning rate, elapsed time, validation episodes and saved checkpoints. Validation
is GPU work too; do not mistake it for a hang. Each epoch contains approximately
12,903 windows; `label-counts.json` is the authoritative count for that run.

State is saved every 512 training windows at optimizer boundaries and each epoch.
Checkpoints contain weights, optimizer, scheduler, RNG and deterministic data
position. A previous generation is retained. Immutable, hash-bound best-model
generations are also retained so fallback restores matching model weights, not
just an older optimizer. Keep these files with the state checkpoints for resume.
Resume verifies source/data/model/
precision identity and rejects changed experiments. Runtime host details are separate
receipts, allowing another matching Pod without falsifying the original environment.
Numerical identity across GPU/driver changes is not a claim of bitwise reproducibility.

To stop fitting, attach to tmux and press Ctrl-C. This does **not** force an immediate
checkpoint: work since the last save is lost. Wait for `checkpoint_saved` first if
you want minimal loss. Confirm the trainer exited; then stop the billable Pod in
the console if appropriate. A tmux exit alone does not stop GPU billing.

To resume on the same Pod/network volume:

```bash
cd /workspace/listenarc/ad-detection-model
bash scripts/train-runpod.sh campaign
```

For a replacement Pod, attach the SAME network volume, use the same image/Python,
check CUDA and the mount, and run setup again if needed, then the same command.
Do not reclone over the existing checkout. Do not `git pull` during an experiment.
The orchestrator skips completed runs and resumes the interrupted one. A corrupt
latest state can fall back to the retained previous generation with a warning;
identity mismatches are errors, not reasons to edit receipts. Before a first
checkpoint, an interrupted run must be preserved under a diagnostic name and the
same campaign run restarted fresh. The code refuses to overwrite partial receipts.

The network volume protects against Pod deletion, not all storage failures. Copy
important completed outputs elsewhere. There is no remote object-store backup
configured in this no-AWS/GCP/Azure workflow. Do not delete the volume until returned
outputs are independently verified on the Mac.

## 9. Completion, portable return, and checksum verification

Training is complete ONLY when `runs/runpod-a100-v1/campaign-result.json` lists all
four completed runs and a selected checkpoint. The wrapper exits nonzero on errors.
Export on the Pod:

```bash
cd /workspace/listenarc/ad-detection-model
bash scripts/train-runpod.sh export
```

This verifies all four checkpoint hashes and creates:

- `runs/runpod-a100-v1-return.tar.gz`
- `runs/runpod-a100-v1-return.tar.gz.sha256`

The archive contains each run's final best weights and JSON/log receipts, not multi-GB optimizer
states, raw audio, or data. It is for Mac export/grading, NOT resuming fitting.
Original resume states and historical best-weight generations remain on the network volume. Preserve the entire campaign
directory separately if you want off-Pod training recovery. Export refuses overwrite;
investigate a partial existing export and move it aside before retrying.

On the Mac, replace `POD_PORT` and `POD_HOST` from Runpod's direct SSH connection:

```bash
cd ad-detection-model
scp -P POD_PORT root@POD_HOST:/workspace/listenarc/ad-detection-model/runs/runpod-a100-v1-return.tar.gz runs/
scp -P POD_PORT root@POD_HOST:/workspace/listenarc/ad-detection-model/runs/runpod-a100-v1-return.tar.gz.sha256 runs/
cd runs
shasum -a 256 -c runpod-a100-v1-return.tar.gz.sha256
test ! -e runpod-a100-v1
tar -xzf runpod-a100-v1-return.tar.gz
cd ..
.venv/bin/python -m text_ads.runpod verify-return --campaign runs/runpod-a100-v1
```

Run each command only after the previous succeeds. Do not extract over an existing
campaign. If SSH transfer is unavailable, download the same two files via authenticated
Jupyter file browser and perform the same checksum verification. Never expose an
unauthenticated public file server. After successful independent verification, stop
or terminate paid compute in the console; retained network storage still bills.

## 10. Core ML export and final human32 grading — Mac only

Keep the Mac checkout at the same training implementation commit. Use the existing
Mac environment or create one with the pinned Mac requirements; do not install
the Linux CUDA requirements on the Mac. Verify the full local corpus including the
32 manual reviews, then finalize:

```bash
cd ad-detection-model
.venv/bin/python corpus.py
.venv/bin/python -m text_ads.finalize runs/runpod-a100-v1
```

The finalizer locates the returned selected child without following cloud absolute
paths and checks its checkpoint hash. It exports **FP32 Core ML**, calibrates only
on development roles, freezes all 32 benchmark predictions BEFORE opening manual
labels, grades once, and stages an **unqualified** candidate. Existing FP16 export
parity evidence failed the mean-logit tolerance; do not choose FP16 just for size.

Review `finalize-result.json`, `selected-export.json`, `human32-grade/metrics.json`,
per-ad/per-episode reports and `candidate/manifest.json`. Do not tune against the
32 results or choose a different candidate after seeing them. Frozen grade receipts
contain local paths: keep them in their Mac location; this handoff relocates training
outputs BEFORE grading, not already-frozen benchmark evidence.

Training completion is NOT app release. Use the existing Swift full-candidate
inference harness, shipping-path grader, and physical iPhone resource/latency tests
from the authoritative training plan. Preserve every existing coverage requirement.
The current 32 reviews lack explicit creative IDs, DAI flags and multi-ad-break
groupings, so known release coverage blockers remain regardless of numerical score.
Report those honestly. Do not install an unqualified model, alter the manifest to
claim qualification, publish the app, or replace the deployment mechanism here.

## 11. Failure decision table

| Symptom | Action |
| --- | --- |
| CUDA/A100/BF16 preflight fails | Fix Pod allocation/image/driver; never allow silent CPU fallback |
| Wrong Python | Select the template's Python 3.11/3.12 interpreter with `PYTHON_BIN`; retain it across resumes |
| Mount check fails | Move clone to attached `/workspace`; verify NETWORK volume in console |
| Wrong archive/model digest | Stop; restore exact committed backups/pinned revision, never alter inventories |
| Out of space | Expand network storage; do not delete corpus or current checkpoint generations |
| CUDA out of memory at microbatch one | Stop and inspect competing processes/VRAM; use full A100 80GB, do not shorten context |
| NaN/Inf or BF16 implementation error | Preserve logs; investigate before full run; changed precision requires a new named experiment and pilot |
| Low GPU utilization | Check tokenization, storage IO, validation and CPU load; use measured timing, not guessed ETA |
| Resume identity mismatch | Restore exact code/dependencies/data or start a new run; do not rewrite receipts |
| Missing first checkpoint | Preserve partial run under a diagnostic name, then restart from pinned backbone |
| tmux disconnect | Reattach; do not start a duplicate trainer |
| Training passes but coverage fails | Report model result and unmet release requirements; do not waive gates |

## 12. Definition of done

The cloud task is done when the declared four-run campaign completes, the selected
checkpoint is determined using development data only, the return archive passes
checksums on the Mac, and unnecessary paid compute is stopped. The subsequent
model task is done only after real Core ML parity, the frozen 32-review report,
shipping-path and physical-device checks are recorded. Deployment is a separate,
gated action through ListenArc's existing mechanism.
