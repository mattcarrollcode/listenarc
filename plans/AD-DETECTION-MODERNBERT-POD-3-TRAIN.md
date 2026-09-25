# ModernBERT + episode timing on a Runpod Pod — Phase 3: train on one A40 Pod

Status: plan, September 25, 2026. Requires [Phase 1](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md)
code at the frozen commit and the [Phase 2](AD-DETECTION-MODERNBERT-POD-2-VOLUME.md)
volume with a verified bundle. A Pod bills every minute it runs, busy or idle:
stop it whenever training isn't running. Results leave Runpod in
[Phase 4](AD-DETECTION-MODERNBERT-POD-4-RETURN.md).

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

- **Fallbacks, in order**, if no A40 is available in the volume's data center:
  RTX 6000 Ada → L40 → A100 SXM. Record the actual type; all runs in a campaign
  use the same type.
- Not chosen: the MIG and new RTX PRO options might be cheaper per epoch, but
  their throughput is unknown and MIG slices share a physical GPU. Worth one
  15-minute benchmark (~$0.15) later if you want to explore; not needed for this
  campaign.
- Pod configuration: **on-demand**, single GPU, not MIG, the network volume at
  `/workspace`, ~30 GB container disk, "Runpod PyTorch 2.8.0 / CUDA 12.8"
  template (record image tag). The A40 listing shows 10 vCPU / 55 GB RAM, which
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

Plus the volume, ~$4.20/month. For comparison, the same campaign on A100 SXM
($1.59/h) is estimated at ~$25 mid but finishes in ~16 h instead of ~34 h. The
pilot replaces these scenarios with measured numbers before Stage A.

## 3. Start the Pod and set up

1. Create the Pod per §1 with the Phase 2 volume attached. Connect via SSH
   (direct TCP, which also supports `scp`/`rsync` for Phase 4).
2. `tmux new -s train`.
3. Extract the bundle and place its receipt:
   ```bash
   mkdir -p /workspace/listenarc
   tar -xzf /workspace/bundles/<commit>/source.tar.gz -C /workspace/listenarc
   cp /workspace/bundles/<commit>/SOURCE-RECEIPT.json /workspace/listenarc/ad-detection-model/
   cd /workspace/listenarc/ad-detection-model
   ```
4. `bash scripts/setup-runpod.sh`: verifies every file against the receipt, installs pinned
   torch 2.8.0/CUDA 12.8 and dependencies into `.venv-runpod` on the volume,
   restores and validates the corpus (793/99/100), downloads the pinned
   backbone, and runs `preflight` (A40 or allowed fallback, BF16, mount, space).
5. `.venv-runpod/bin/python -m unittest discover -s tests` (the bundle test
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
  is far below estimate), stop the Pod and report before switching.

Show the measured estimate to the user and get approval before Stage A.

## 5. Campaign

The stages, runs and gate are defined in
[Phase 1 §5.4](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md#54-campaign-campaignpy):

- **Stage A** (2 runs): `bash scripts/train-runpod.sh campaign --stage A` —
  timed baseline and text ablation at seed 20260924, lr 1e-5. Gate: the baseline
  meets the safety constraint and the edge check.
- **Stage B** (≤3 runs, timed only): `--stage B` — lr 2e-5, then two more seeds
  at the better learning rate. Start only after the gate passes and the user
  approves the updated estimate.

Operation:

- Everything runs inside `tmux` under `flock`; an SSH disconnect doesn't stop it.
- Check from the laptop with `ssh … 'bash …/train-runpod.sh status'`.
- If the Pod restarts (host maintenance) or a run crashes, reconnect and rerun the
  same `campaign --stage` command: completed runs are reused and the interrupted
  run resumes from its last checkpoint (at most ~2,048 windows lost).
- **Stop the Pod** (not terminate) after Stage A while waiting for the gate
  decision, and after Stage B once Phase 4 §2 has built the return archive. A
  stopped Pod doesn't bill GPU time; the network volume keeps all data.
- Never change code under an active campaign; resume identity checks
  (`config`, `inputs.json` source hashes) refuse a mismatch.

**Phase 3 done:** Stage A (and Stage B if the gate passed) completed on the
volume with verified best-model files and receipts. Continue with Phase 4 before
terminating the Pod or deleting anything.
