# ModernBERT Pod training — your checklist

Things only you can do: accounts, payment, secrets, console clicks and
approvals. Claude does the code, copying, training commands, downloads, grading
and PR. Plan: [Phase 1](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md) ·
[2](AD-DETECTION-MODERNBERT-POD-2-PREPARE.md) · [3](AD-DETECTION-MODERNBERT-POD-3-TRAIN.md) ·
[4](AD-DETECTION-MODERNBERT-POD-4-RETURN.md). Estimated total spend ~$19 (~$10–35).

**No network volume:** everything lives on the Pod's volume disk, which is
deleted when the Pod is **terminated**. Keep the Pod running until Claude says
the downloads are verified. **Never paste secret keys into the chat.**

## Phase 1 — before touching Runpod (done)

- [x] Approve the Phase 1 code; committed to `main` as `b75f6f1`.
- [ ] Before Phase 4: check GitHub CLI is logged in (`! gh auth status`; if not,
      `! gh auth login`) and that the repo is **private**.

## Phase 2 — accounts and bundle (done)

- [x] Runpod credit ($50).
- [x] SSH key `~/.ssh/id_ed25519.pub` registered on Runpod.
- [x] Source bundle built and verified (Claude).
- [ ] Optional: delete the S3 API key in Runpod Settings; it's no longer used.

## Phase 3 — the Pod

- [ ] **Deploy the Pod:** Pods → Deploy, in any data center with a free GPU:
  - GPU: **A40 ×1** (fallback order if none is free: RTX 6000 Ada → L40 → A100 SXM)
  - Pricing: **On-demand** (not spot/interruptible)
  - Template: **Runpod PyTorch 2.8.0** with CUDA 12.8
  - **Volume disk: 60 GB**, mounted at `/workspace` (no network volume)
  - Container disk: ~30 GB
  - SSH enabled, with **public IP / exposed TCP port**
- [ ] → tell Claude: the "SSH over exposed TCP" command from Connect, and the
      GPU you got if it isn't an A40.
- [ ] Claude copies the bundle, runs setup and the ~30-minute benchmark
      (~$0.25), then starts Stage A automatically if it projects ≤ $15
      (pre-approved); otherwise Claude asks you.
- [ ] Stage A runs ~14 h. Nothing to do; ask Claude for status anytime. Claude
      copies each finished run to the laptop as it completes.
- [ ] If Runpod emails about host maintenance or the Pod shows *Exited*, start
      it again in the console and tell Claude the SSH port (it can change).
- [ ] After Stage A: **leave the Pod running** (don't Stop or Terminate) while
      you review the gate result; idle costs ~$0.49/hour.
- [ ] **Decide Stage B:** Claude reports the gate and the updated estimate
      (expected ~$10, ~20 h). Say go or stop.

## Phase 4 — bring it home and clean up

- [ ] Name the **second backup location** for the return archive (external
      drive or other folder). → tell Claude the path.
- [ ] Only after Claude confirms both copies are verified: **Terminate** the Pod
      in the console. This deletes its volume disk; nothing remains on Runpod.
- [ ] Approve the GitHub steps as Claude asks: push the results branch, create
      the draft release with the weights, open the PR.
- [ ] Review and **merge the PR**; publish or keep the release as a draft.
- [ ] Optional: ask for a physical iPhone memory/latency run (Claude only uses
      the simulator unless you ask).
- [ ] Check Billing for the actual total. → tell Claude, for `RESULTS.md`.
