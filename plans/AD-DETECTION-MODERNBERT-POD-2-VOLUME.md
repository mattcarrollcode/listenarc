# ModernBERT + episode timing on a Runpod Pod — Phase 2: network volume, no Pod

Status: plan, September 25, 2026. Requires [Phase 1](AD-DETECTION-MODERNBERT-POD-1-LOCAL.md)
complete and its source commit frozen. This phase creates and fills a Runpod
network volume **without renting a Pod**. Only storage is billed ($0.07/GB/month
at today's price). [Phase 3](AD-DETECTION-MODERNBERT-POD-3-TRAIN.md) attaches the Pod.

## 1. Account and approvals

- The user creates or approves: an SSH public key on the Runpod account (for
  Phase 3), a **S3 API key** for network-volume access, and the storage spend.
- Keys stay on the laptop. Never in the bundle, logs or Git. No GitHub
  credentials go to Runpod: the Pod gets a `git archive`, not a clone.
- No AWS/GCP/Azure account is needed; the `aws` CLI (or boto3) is only a client
  for Runpod's S3-compatible endpoint.

## 2. Choose the data center

A network volume is pinned to one data center, and the Pod must run there. Pick a
data center that has, on the day:

1. **A40** Pods available (the chosen GPU; Phase 3 §1). The console listing shows
   A40 with "1 max", so availability is the main risk.
2. At least one fallback from Phase 3 §1 (RTX 6000 Ada or L40, then A100 SXM).
3. S3-compatible API support for network volumes.

If no data center has both A40 and S3 support, prefer A40 and copy the bundle
over SSH in Phase 3 instead of S3.

## 3. Create the volume

| Item | Size |
| --- | --- |
| Training checkpoint (fp32 weights + 2 AdamW moments, ~149M params) | ~1.8 GB |
| Per run: latest + previous checkpoint, ≤5 content-addressed best files, canonical best | ~7 GB |
| 5 runs | ~35 GB |
| Smoke, benchmark and scratch | ~3 GB |
| Source bundle (includes the 376 MB corpus archives) + extracted corpus + window cache | ~4 GB |
| `.venv-runpod` (torch CUDA wheels) + pip and HF caches | ~7 GB |

Create **60 GB** (≈ $4.20/month; it can grow later but not shrink). Record the
volume ID and data center.

**Estimated cost of this phase:** storage only, billed from creation until
teardown in Phase 4: ~$1 per week, ~$2 for a two-week campaign. Uploading the
~400 MB bundle is free.

## 4. Volume layout

The Pod mounts the volume at `/workspace` (what `runpod.preflight` checks).

```
/workspace/
  bundles/<commit>/source.tar.gz          # git archive <commit> ad-detection-model
  bundles/<commit>/SOURCE-RECEIPT.json    # commit + per-file sha256
  listenarc/                              # empty now; Phase 3 extracts the bundle here
  UPLOAD-RECEIPT.json
```

- `source.tar.gz` contains `ad-detection-model/` at the frozen commit, including
  `corpus-backups/` (the committed training archives and `human32-text.tar.gz`,
  from which `runpod.restore` extracts only manifest, SHA256SUMS and transcripts).
- Do **not** upload `data/` (4.5 GB, includes reference audio), `runs/`, `.git`,
  the Mac `.venv`, or anything under `human32/originals`.
- The pinned ModernBERT snapshot is downloaded on the Pod by the existing
  `runpod download` (exact revision, hashes recorded in the preflight report).

## 5. Upload and verify

1. From `ad-detection-model/`: `python -m text_ads.bundle create --commit <frozen-commit> --out <dir>`.
   It writes `source.tar.gz` (`git archive` of `ad-detection-model/`) and
   `SOURCE-RECEIPT.json` (commit, archive sha256, and sha256 of every file).
2. Upload both files with the S3 API (~400 MB), checksums enabled.
3. Verify without a Pod: list the volume, compare sizes, download both back and
   compare sha256.
4. Write `UPLOAD-RECEIPT.json` (object → sha256, size, UTC time) to the volume and
   keep a copy in the local run journal.

## 6. What cannot be done yet

No code runs in this phase: extraction, `Catalog` validation, dependency install,
CUDA checks and the backbone download all happen on the Pod in Phase 3.

**Phase 2 done:** the volume exists in a recorded data center with A40
availability, the bundle's round-trip hash matches, and the receipts exist locally
and on the volume.
