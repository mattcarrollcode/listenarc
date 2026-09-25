# ModernBERT + episode timing on a Runpod Pod — Phase 3: train on one A40 Pod

Status: plan, September 25, 2026. Requires [Phase 1](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md)
code at the frozen commit and the verified bundle from
[Phase 2](AD-DETECTION-MODERNBERT-POD-2-PREPARE.md). All state lives on the Pod's
volume disk, which is **deleted when the Pod is terminated**, so the Pod stays
running from setup until [Phase 4](AD-DETECTION-MODERNBERT-POD-4-RETURN.md) has
verified the downloads. A Pod bills every minute it runs, busy or idle.

## 1. GPU choice: A40 at $0.49/hour

Cost per epoch = hourly price × hours per epoch. The model is small (weights,
gradients and AdamW ≈ 2.4 GB plus activations), so any 20 GB+ GPU fits; the
question is throughput per dollar. Prices from the Runpod Pod console today;
relative speeds are estimates from BF16 tensor throughput and memory bandwidth,
**not measurements** — the pilot (§4) checks the choice.

| GPU | VRAM | $/h | Est. speed vs A100 | Est. cost per epoch vs A100 |
| --- | --- | --- | --- | --- |
| **A40** | 48 GB | **0.49** | 0.40–0.50× | **~0.65×** |
| RTX 6000 Ada | 48 GB | 0.84 | 0.70–0.90× | ~0.65× |
| L40 | 48 GB | 0.82 | 0.55–0.70× | ~0.8× |
| RTX 4000 Ada | 20 GB | 0.28 | 0.20–0.25× | ~0.8× (≈4–5× longer) |
| RTX 3090 | 24 GB | 0.50 | 0.30–0.40× | ~0.9× |
| A100 SXM | 80 GB | 1.59 | 1.0× | 1.0× |
| L4 | 24 GB | 0.49 | 0.25–0.30× | ~1.1× |
| H100 SXM | 80 GB | 3.49 | 2.0–2.5× | ~1.0× |
| RTX PRO 4000 / 4500 | 24 / 32 GB | 0.57 / 0.72 | unmeasured | unknown |
| B300 MIG 34GB, PRO 6000 MIG 24GB | 34 / 24 GB | 0.50 / 0.59 | unmeasured (slice share unknown) | unknown |

**Choose A40**: it ties RTX 6000 Ada for the lowest estimated cost per epoch at
the lowest hourly rate, with 48 GB for large microbatches, Ampere BF16 and
FlashAttention-2 support, and no dependence on a MIG slice.

- **Fallbacks, in order**, if no A40 is available anywhere:
  RTX 6000 Ada → L40 → A100 SXM. Record the actual type; all runs in a campaign
  use the same type.
- Not chosen: the MIG and new RTX PRO options might be cheaper per epoch, but
  their throughput is unknown and MIG slices share a physical GPU. Worth one
  15-minute benchmark (~$0.15) later if you want to explore; not needed for this
  campaign.
- Pod configuration: **on-demand**, single GPU, not MIG, **60 GB volume disk**
  at `/workspace` (no network volume), ~30 GB container disk, public IP / exposed
  TCP for SSH, "Runpod PyTorch 2.8.0 / CUDA 12.8" template (record image tag). The A40 listing shows 10 vCPU / 55 GB RAM, which
  is enough; the window cache removes per-epoch tokenization.
- Interruptible/spot Pods would be cheaper and the checkpoint/resume path
  tolerates preemption, but each preemption needs a manual restart. Use on-demand
  for this campaign.

## 2. Cost and time estimate

Work per run: 12,903 training windows per epoch (`label-counts.json`), ~1,600
validation windows per epoch, ≤5 epochs (patience 2 usually stops sooner). A40
throughput with the Phase 1 speed changes is assumed at 1.8 / 3.6 / 7 windows/s
(slow / mid / fast). Totals include +15% for setup, checkpoints and restarts and
+10% for retries; the Pod bills only while running.

| Scenario | Epoch | Per run (5 epochs) | Stage A (2 runs) + setup/pilot | Full campaign (5 runs) |
| --- | --- | --- | --- | --- |
| Fast | ~35 min | ~3 h | ~9 h ≈ **$4** | ~20 h ≈ **$10** |
| Mid | ~65 min | ~5.4 h | ~15 h ≈ **$7** | ~35 h ≈ **$17** |
| Slow | ~2.1 h | ~10.5 h | ~28 h ≈ **$14** | ~67 h ≈ **$33** |

Plus a small per-GB charge for the 60 GB volume disk while the Pod exists.
Because the Pod stays up between stages, add idle time while you decide on the
gate (~$0.49/hour). For comparison, the same campaign on A100 SXM
($1.59/h) is estimated at ~$25 mid but finishes in ~16 h instead of ~34 h. The
pilot replaces these scenarios with measured numbers before Stage A.

## 3. Start the Pod and set up

1. Deploy the Pod per §1 wherever a GPU is free. Connect via SSH (direct TCP,
   which also supports `scp`/`rsync`).
2. From the laptop, copy the Phase 2 bundle to the volume disk:
   ```bash
   scp -P <port> ad-detection-model/runs/bundle-b75f6f1/{source.tar.gz,SOURCE-RECEIPT.json} root@<ip>:/workspace/
   ```
3. On the Pod: `tmux new -s train`, then extract the bundle and place its receipt:
   ```bash
   mkdir -p /workspace/listenarc
   tar -xzf /workspace/source.tar.gz -C /workspace/listenarc
   cp /workspace/SOURCE-RECEIPT.json /workspace/listenarc/ad-detection-model/
   cd /workspace/listenarc/ad-detection-model
   ```
4. `bash scripts/setup-runpod.sh`: verifies every file against the receipt, installs pinned
   torch 2.8.0/CUDA 12.8 and dependencies into `.venv-runpod` on the volume disk,
   restores and validates the corpus (793/99/100), downloads the pinned
   backbone, and runs `preflight` (A40 or allowed fallback, BF16, mount, space).
5. **Move the corpus to the local container disk.** The Pod's `/workspace` is
   network storage (MooseFS over FUSE): large sequential files are fast
   (~450 MB/s, fine for checkpoints), but re-hashing the corpus's 11,043 small
   files took ~30 minutes there, and every run re-verifies the corpus at startup.
   Restoring to the local disk takes ~1.5 minutes, and validation then ~75 s:
   ```bash
   source .venv-runpod/bin/activate
   python -m text_ads.runpod restore --root /root/listenarc-data
   mv data data.workspace-copy && ln -s /root/listenarc-data data
   ```
   The container disk is wiped when the container restarts, so after any restart
   rerun the `restore` line (the `data` symlink stays; it just needs its target back).
6. `.venv-runpod/bin/python -m unittest discover -s tests` (the bundle test
   skips itself without a git checkout; tokenizer tests use the downloaded backbone).

## 4. Pilot (~30 minutes, ~$0.25)

- `bash scripts/train-runpod.sh benchmark --price 0.49`: microbatch sweep
  (1–16), SDPA vs FA2 if available, peak memory, one merged validation pass,
  checkpoint save/load time; prints projected cost per run and per stage.
  Pick the fastest microbatch/attention setting; record it in the recipe.
- `bash scripts/train-runpod.sh smoke`: both architectures, one training episode,
  one selection episode, full 2,048 context, BF16.
- `bash scripts/train-runpod.sh resume-check`: kills a timed run right after
  its first mid-epoch checkpoint and resumes it to completion. (The
  corrupt-latest → previous-generation fallback is covered by the unit tests.)
- If measured throughput makes a fallback GPU cheaper per epoch (e.g. the A40
  is far below estimate), report before switching; switching means a new Pod
  and a fresh setup, since the volume disk can't move.

Show the measured estimate to the user. **Pre-approved:** start Stage A
automatically if its projected cost is ≤ $15; above that, stop and ask.

## 5. Campaign

The stages, runs and gate are defined in
[Phase 1 §5.4](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md#54-campaign-campaignpy):

- **Stage A** (2 runs): `bash scripts/train-runpod.sh campaign A` —
  timed baseline and text ablation at seed 20260924, lr 1e-5. Gate: the baseline
  meets the safety constraint and the edge check.
- **Stage B** (≤3 runs, timed only): `bash scripts/train-runpod.sh campaign B` — lr 2e-5, then two more seeds
  at the better learning rate. Start only after the gate passes and the user
  approves the updated estimate.

Operation:

- Everything runs inside `tmux` under `flock`; an SSH disconnect doesn't stop it.
- Check from the laptop with `ssh … 'bash …/train-runpod.sh status'`.
- The **direct SSH port changes when the container restarts** (the Pod's API or
  Connect tab shows the new one; the `ssh.runpod.io` proxy address stays the same
  but only supports interactive sessions). First observed restart: ~45 minutes
  after deploy, cause not visible from inside the Pod.
- If a run crashes or the Pod restarts in place, reconnect, restore the local
  corpus (§3 step 5), and rerun the same `campaign A|B` command: completed runs are reused and the interrupted run
  resumes from its last checkpoint (at most ~2,048 windows lost).
- **Copy each finished run to the laptop right away**, so a host failure costs
  at most the run in progress (~$3):
  ```bash
  rsync -av --partial -e "ssh -p <port>" \
    --include='*/' --include='best-model.safetensors' --include='*.json' --exclude='*' \
    root@<ip>:/workspace/listenarc/ad-detection-model/runs/timing-v1/ \
    ad-detection-model/runs/timing-v1-pod/
  ```
  Check each run's `best-model.safetensors` against its `training-result.json`
  `checkpoint_sha256` after copying. Training checkpoints (`*.pt`) stay on the Pod.
- **Keep the Pod running** between Stage A and Stage B while you review the
  gate. Stopping keeps the volume disk, but a restart needs that same machine's
  GPU to be free; if it isn't, the checkpoints are stranded. Never terminate
  before Phase 4 §3 has verified the downloads.
- Never change code under an active campaign; resume identity checks
  (`config`, `inputs.json` source hashes) refuse a mismatch.

**Phase 3 done:** Stage A (and Stage B if the gate passed) completed on the
Pod's volume disk, each finished run already copied and verified on the laptop.
The Pod is still running; continue with Phase 4 before terminating it.
