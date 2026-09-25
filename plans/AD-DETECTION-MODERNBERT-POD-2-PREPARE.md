# ModernBERT + episode timing on a Runpod Pod — Phase 2: prepare the launch

Status: plan, September 25, 2026. Requires [Phase 1](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md)
committed (`b75f6f1`). Nothing here is billed. [Phase 3](AD-DETECTION-MODERNBERT-POD-3-TRAIN.md)
rents the Pod.

**No network volume.** Runpod network volumes weren't offered in the data centers
that had A40s, so all state lives on the **Pod's volume disk** at `/workspace`.
What that means:

| Pod action | Volume disk (`/workspace`) | Container disk |
| --- | --- | --- |
| Running | kept | kept |
| **Stop** | kept (small storage charge) — but restart needs that same machine's GPU to be free | wiped |
| **Terminate** | **deleted** | deleted |
| Host failure | lost | lost |

So the plan keeps the Pod **running** from setup through the last download,
copies each finished run to the laptop as it completes (Phase 3 §5), and
terminates only after Phase 4 has verified the downloads.

## 1. Accounts and keys (done)

- Runpod account with $50 credit (the high estimate is ~$36).
- SSH public key `~/.ssh/id_ed25519.pub` registered on the Runpod account.
- API key in `runpod-api-key.txt` (git-ignored), used only by the read-only
  availability sampler. The S3 key is no longer needed.
- No GitHub credentials go to Runpod: the Pod gets a `git archive`, not a clone.

## 2. Source bundle (done)

`ad-detection-model/runs/bundle-b75f6f1/` holds `source.tar.gz` (385 MB, 52 files,
sha256 `93217405…`) and `SOURCE-RECEIPT.json`, built with
`python -m text_ads.bundle create --commit b75f6f1 --out runs/bundle-b75f6f1`
and verified by extracting and re-hashing. It contains `ad-detection-model/` at
the frozen commit, including `corpus-backups/` (from which `runpod.restore`
extracts only human32's manifest, SHA256SUMS and transcripts — never its
annotations). Phase 3 copies it to the Pod over SSH.

## 3. Choosing where to deploy

With no network volume, the only data-center requirement is a free A40 (or a
fallback from Phase 3 §1) at the moment you deploy. Availability changes second
to second; the console's deploy page shows what's free right now. Optionally
`python3 ad-detection-model/scripts/runpod-availability.py --minutes 5 --interval 30`
lists Secure Cloud stock by data center (it only knows the S3-capable ones,
which no longer matters).

## 4. Volume disk size

| Item | Size |
| --- | --- |
| Training checkpoint (fp32 weights + 2 AdamW moments, ~149M params) | ~1.8 GB |
| Per run: latest + previous checkpoint, ≤5 content-addressed best files, canonical best | ~7 GB |
| 5 runs | ~35 GB |
| Smoke, benchmark and scratch | ~3 GB |
| Bundle + extracted corpus + window cache + return archive | ~8 GB |
| `.venv-runpod` (torch CUDA wheels) + pip and HF caches | ~7 GB |

Set the Pod's **volume disk to 60 GB** (plus ~30 GB container disk). Setup's
preflight requires 40 GiB free.

**Phase 2 done:** bundle built and verified (already true). Deploy per Phase 3.
