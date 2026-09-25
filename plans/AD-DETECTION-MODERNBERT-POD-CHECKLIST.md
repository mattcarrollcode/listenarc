# ModernBERT Pod training — your checklist

Things only you can do: accounts, payment, secrets, console clicks and
approvals. Claude does the code, uploads, training commands, downloads, grading
and PR. Plan: [Phase 1](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md) ·
[2](AD-DETECTION-MODERNBERT-POD-2-VOLUME.md) · [3](AD-DETECTION-MODERNBERT-POD-3-TRAIN.md) ·
[4](AD-DETECTION-MODERNBERT-POD-4-RETURN.md). Estimated total spend ~$20 (~$11–36).

Put non-secret values Claude needs (data center, volume ID, SSH host/port) in
`ad-detection-model/runs/pod-config.json` (ignored by git) or tell Claude
directly. **Never paste secret keys into the chat**; store them with the
commands below, run in the Claude prompt with a leading `!` so they stay on
this laptop.

## Phase 1 — before touching Runpod

- [ ] Review the plan and say go for the Phase 1 code changes.
- [ ] Review and approve the Phase 1 commit (the frozen source for training).
- [ ] Check that GitHub CLI is logged in for Phase 4: `! gh auth status`
      (if not: `! gh auth login`).
- [ ] Confirm the GitHub repo is **private** (weights and results go there in Phase 4).

## Phase 2 — account, keys, volume (no Pod yet)

- [ ] Sign in to Runpod and **add credit** (≥ $40 covers the high estimate plus
      margin). Turn on low-balance alerts/auto-pay limits if you want a hard cap.
- [ ] **SSH key:** Settings → SSH Public Keys → add your public key. If you
      don't have one: `! ssh-keygen -t ed25519 -f ~/.ssh/runpod_ed25519`, then
      paste the contents of `~/.ssh/runpod_ed25519.pub` (never the private key).
- [ ] **S3 API key:** Settings → S3 API Keys → create one. Store it locally with
      `! aws configure --profile runpod` (access key, secret, region = the data
      center ID, output `json`). You do not need an AWS account.
- [ ] **Pick the data center:** in Pods → Deploy, find a data center that shows
      **A40** available and is listed as supporting the S3 API for network
      volumes. Note which fallbacks it also has (RTX 6000 Ada, L40, A100 SXM).
      → tell Claude: data center ID and available fallbacks.
- [ ] **Create the network volume:** Storage → Network Volumes → New, that data
      center, **60 GB** (~$4.20/month, billed from now). → tell Claude: volume ID.
- [ ] Tell Claude to run the upload. Claude builds the source bundle, uploads it
      through the S3 API and verifies the hashes.

## Phase 3 — the Pod

- [ ] **Deploy the Pod:** Pods → Deploy, in the volume's data center:
  - GPU: **A40 ×1** (fallback order if unavailable: RTX 6000 Ada → L40 → A100 SXM;
    tell Claude which you got)
  - Pricing: **On-demand** (not spot/interruptible)
  - Template: **Runpod PyTorch 2.8.0** with CUDA 12.8
  - Network volume: the one from Phase 2, mounted at `/workspace`
  - Container disk: ~30 GB
  - SSH enabled, with **public IP / direct TCP port**
- [ ] → tell Claude: the "SSH over exposed TCP" command from Connect
      (`ssh root@<ip> -p <port> -i ~/.ssh/…`).
- [ ] Claude runs setup and the ~30-minute benchmark (~$0.25). **Approve the
      measured Stage A estimate** (expected ~$7).
- [ ] Claude starts Stage A (~14 h). Nothing to do; ask Claude for status anytime.
      If Runpod emails about host maintenance or the Pod shows *Exited*, start
      it again in the console and tell Claude.
- [ ] After Stage A: **Stop** the Pod in the console (Stop, not Terminate)
      while you review the gate result.
- [ ] **Decide Stage B:** Claude reports the gate and the updated estimate
      (expected ~$10, ~20 h). If yes, **Start** the Pod and tell Claude
      the new SSH port (it can change after a restart).
- [ ] After Stage B (or if the gate failed): leave the Pod running until Claude
      confirms the return archive is downloaded and verified.

## Phase 4 — bring it home and clean up

- [ ] Plug in / name the **second backup location** for the return archive
      (external drive or other folder). → tell Claude the path.
- [ ] After Claude confirms the verified download: **Terminate** the Pod in the
      console (a stopped Pod still bills for its disk).
- [ ] Approve the GitHub steps as Claude asks: push the results branch, create
      the draft release with the weights, open the PR.
- [ ] Review and **merge the PR**; publish or keep the release as a draft.
- [ ] Optional: ask for a physical iPhone memory/latency run (Claude only uses
      the simulator unless you ask).
- [ ] **Delete the network volume** (Storage → Network Volumes) once Claude
      confirms all copies verified. This ends the storage billing.
- [ ] Delete the S3 API key in Settings; remove the SSH key if you won't reuse it.
- [ ] Check Billing for the actual total. → tell Claude, for `RESULTS.md`.
