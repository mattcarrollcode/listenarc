# Run the ModernBERT campaign on Google Colab

Status: implementation plan. This document does not launch Colab, transfer data,
stop the current Mac run, or purchase compute. It is the execution companion to
[the model training plan](../../docs/ad-model/training-spec.md); that plan remains
authoritative for data, model, evaluation and release requirements.

Update: CUDA/BF16 training, input-only validation, and portable training receipts
are now implemented for the [Runpod A100 workflow](AD-DETECTION-MODERNBERT-RUNPOD.md).
The gap list below records the original Colab proposal; the Colab notebook and
Drive-specific synchronization remain unimplemented. Use Runpod for the current run.

## 1. Outcome and division of work

Run the existing text-only ModernBERT experiment on one NVIDIA GPU in Colab.
Keep code, data and checkpoints reproducible across Colab runtime replacements.
Return the selected checkpoint and complete receipts to the Mac, where Core ML
export, the 32-review benchmark, Swift parity and iPhone measurements run.

Use only the preserved 1,000 transcript/final-annotation pairs from 399 shows.
Preserve the frozen 800/100/100 roles and their current eligibility exclusions:
793 training, 99 selection and 100 calibration episodes. Recompute and compare
the audit rather than assuming those counts. No additional episodes, labels,
SponsorBlock data or earlier fine-tuned weights enter this campaign.

Use a fresh campaign ID, such as `colab-v1`. Start from the pinned public backbone
and the same declared seeds. Preserve the Mac run separately; its MPS checkpoint
is not an exact CUDA resume and must not be relabeled as one.

## 2. Colab resource choice

Prefer an A100 runtime if offered by the user's Colab account. Use L4 or T4 as
fallbacks after a measured feasibility run. These are preferences, not guaranteed
allocations. Select a GPU runtime in the notebook and fail preflight if CUDA is
unavailable; do not spend a session silently training on CPU.

Colab availability, GPU assignment and session limits vary. Google currently
documents general notebook limits of up to 12 hours and Pro+ execution of up to
24 hours with sufficient compute units. Design for earlier interruption too.
Paid access does not guarantee a particular GPU. Use the notebook normally;
do not implement keep-alive or quota-evasion workarounds.
[Google Colab FAQ](https://research.google.com/colaboratory/faq.html).

Do not promise a price or completion time before measuring the allocated GPU.
Record its model, VRAM, driver, CUDA runtime, Python and package versions. Verify
available VM disk and Drive capacity before starting. Budget for the extracted
corpus, token cache, four runs, checkpoint generations and export transfer. Measure
archive sizes and checkpoint sizes; require enough room for at least two complete
checkpoint generations plus temporary copies and a 20% margin.

Account authentication, Drive access and any paid compute purchase happen through
the user's Google account. Show the measured compute estimate and selected plan's
current consumption rate before committing a paid training budget. The notebook
must not purchase credits or create a separately billed cloud service itself.

## 3. Code gaps to fix first

The present code cannot simply be copied to Colab and run:

| Current behavior | Required change |
| --- | --- |
| `train._device()` and `proof.py` choose MPS or CPU | Shared explicit device selection supporting CUDA; require CUDA in the notebook |
| `grade.py` accepts CPU/MPS only | Make development inference device-neutral; keep final manual grading on the Mac |
| No CUDA AMP or CUDA RNG checkpointing | Add tested mixed precision and complete CUDA state capture |
| Resume compares machine-specific config and `inputs.json` exactly | Separate immutable experiment identity from each session's environment receipt |
| Checkpoints exist only in local `runs/` | Add verified, versioned copies to Drive and restoration |
| `Catalog` invokes a validator that opens the human32 package | Add a training validation scope that uses benchmark inputs without manual labels |
| Receipts and campaign results contain local absolute paths | Support verified relocation while preserving source receipts |
| Requirements include macOS export dependencies | Separate pinned Linux training dependencies from Mac export dependencies |
| Training is quiet between 512-window saves | Add frequent lightweight progress, timing, loss and checkpoint status |

Implement in an isolated checkout or source snapshot. The current Mac trainer
hashes its code for resume, so editing files underneath it would invalidate that
run's continuation. A checkout of the last commit alone is insufficient if the
new training implementation is still uncommitted: include the exact current source
files deliberately, hash them and record the base commit plus source inventory.

## 4. Build a compact transfer bundle

Produce one private bundle for the notebook to fetch or copy from Drive. The
notebook restores everything in one operation; no per-episode uploads or reviews.
The bundle contains:

- The new trainer, validator, required tests, dependency specifications and plan.
- The complete preserved `text-corpus-v1` package, its manifest and inventories.
  Include provenance needed by validation, but enumerate examples from the manifest.
- The original human32 manifest and the 32 benchmark transcripts for input-only
  leakage checks. Exclude manual annotations, source-record labels, review archives
  and reference audio from the cloud bundle.
- A transfer manifest with relative paths, byte sizes and SHA-256 hashes for every
  file, plus archive checksums and the approved experiment configuration.

Do not upload the whole repository or existing backup archive blindly: existing
human32 text backups include the manual labels, and the worktree has retired model
history and unrelated app files. Exclude credentials, `.git`, virtual environments,
model runs, raw audio and old datasets. Inventory the final archive and assert that
no human32 annotation or source-record file is present.

Preserve the original benchmark manifest bytes even though its label files are
absent from the cloud bundle. Add an explicit training-scope validator that checks
all training inputs and benchmark transcript bindings, and rejects attempted label
access. Keep the full original validator for local preservation and final grading.
Do not bypass validation with `verify=False` or rewrite the original inventories.

Store archives in Drive, copy them into `/content/listenarc/`, verify checksums and
extract locally. Train from the VM filesystem. Google recommends archive transfers
and local extraction to avoid many small Drive reads; Drive also has I/O and quota
limits. [Colab storage guidance](https://research.google.com/colaboratory/faq.html).

## 5. CUDA environment and numerical behavior

Use the existing tested versions as the initial compatibility target:
PyTorch 2.8.0, Transformers 4.56.2, tokenizers 0.22.2, safetensors 0.8.0 and NumPy
2.2.6. Resolve and test a CUDA-enabled PyTorch wheel against the actual Colab
driver. Pin the resulting Linux environment separately; do not blindly install
the Mac lockfile or silently upgrade to latest packages. Restart the runtime after
installation if imported package versions would otherwise remain stale.

Download only `answerdotai/ModernBERT-base` revision
`8949b909ec900327062f0ebf497f51aef5e6f0c8`. Verify backbone and tokenizer hashes against
the approved bundle, then use the local cache with offline model loading. Record
the upstream Apache-2.0 license and full dependency freeze.

Keep SDPA attention and full-backbone fine-tuning. Do not introduce FlashAttention,
quantized training, adapters or a different model as a setup shortcut.

Begin with microbatch 1 and effective batch 16. Probe microbatches 2 and 4 if memory
allows, maintaining the same effective batch. Preserve 2,048-token windows and
512-token overlap. OOM recovery reduces microbatch first; activation checkpointing
is a measured optional optimization. Never shorten context or drop episodes silently.

Prefer BF16 autocast when the GPU supports it and numerical checks pass; otherwise
test FP16 with `torch.amp.GradScaler`, with FP32 as the fallback. Keep master weights
and optimizer state in FP32. Unscale before clipping, save scaler state, advance the
scheduler only when an optimizer update occurs, and correctly normalize partial
accumulation groups. Check every loss and gradient norm for finiteness. Match AMP
inference numerics to a declared FP32 reference before adopting it.
[PyTorch 2.8 AMP examples](https://docs.pytorch.org/docs/2.8/notes/amp_examples.html).

Checkpoint Python, NumPy, CPU torch and all CUDA RNG states, optimizer, scheduler,
scaler, best-checkpoint identity, epoch and deterministic episode/window position.
Verify CPU serialization and optimizer restoration on CUDA; never move optimizer
state tensors indiscriminately if the optimizer expects some state on CPU.

Pre-tokenize eligible development data to a local cache if profiling shows repeated
tokenization matters. Key it by transcript, annotation, tokenizer and window-policy
hashes. It must reproduce existing labels, ownership masks and overlap weights
exactly. Benchmark transcripts cannot contribute training windows or label counts.

## 6. Resume and durable saves

Define an immutable experiment identity containing data and eligibility hashes,
source hashes, backbone/tokenizer, numerical policy, optimizer settings, seeds,
context, batch and role membership. Store GPU, driver, host paths and timestamps
in separate append-only session receipts.

Allow restoration to another Colab VM with matching experiment identity. Record
GPU/environment changes; do not claim bitwise equivalence across hardware. Reject
changed data, model, precision policy or training code rather than editing an old
receipt to make it pass. Treat a material numerical change as a new experiment.

At optimizer boundaries, save locally by atomic replacement. Trigger checkpoint
requests about every five minutes and at every epoch boundary; settle the exact
interval using observed copy time. Write progress every 10–30 seconds independently
of heavy saves. Print epoch/windows, updates, losses, GPU memory, throughput,
estimated remaining time and the age of the latest durable save.

Copy each completed save to a new generation in Drive. Verify all copied hashes,
then write a completion receipt last. Keep at least two verified generations and
every selected best-model checkpoint. Restore the newest valid generation; fall
back to the previous one if the latest copy is incomplete. Do not assume rename
on mounted Drive has local-filesystem atomicity. Never copy a checkpoint while
the trainer is writing it, or delete the last verified generation.

Limit the acceptable interval since the last durable save to 15 minutes during
normal training. If Drive copying repeatedly fails, finish the next safe boundary,
retain local state and stop with an actionable error. A hard VM termination may
lose work since the previous verified copy; recovery must not depend on a shutdown
hook running. On normal completion, verify the final upload before ending compute.

## 7. Notebook flow and pilot

Deliver one notebook, `ad-detection-model/colab/ModernBERT-Training.ipynb`, with
clearly ordered cells and a small configuration section for the Drive folder,
campaign ID and available compute budget. Keep implementation in versioned modules,
not large duplicated notebook cells.

1. Select GPU; authenticate Drive; inspect GPU, memory, disk and credits available.
2. Restore and hash-check the source/data bundle on VM-local disk.
3. Install the Linux environment and fetch the exact backbone revision.
4. Run input-only leakage checks, role audits, CUDA smoke and loss-mapping tests.
5. Restore a verified campaign generation, or explicitly initialize the fresh ID.
6. Run a representative 100–200-window pilot using training-role episodes only.
   Include ad-free and ad-containing examples without selecting on human32.
7. Test a save, interrupt the worker, restore from Drive into a fresh local directory,
   and verify optimizer step, data position, RNG/scaler and resulting continuation.
8. Show measured throughput and budget, then execute/resume the fixed campaign.
9. Verify and download the completed result bundle; provide one local handoff path.

The pilot is a separate debug run. It must pass tiny-overfit/shuffled-label checks,
finite-gradient checks and CUDA inference comparison. Its weights are not promoted
into the full experiment. Use identical-step continuation as a numerical resume
test on matching hardware; separately test restoration on a replacement VM.

## 8. Full campaign and measured budget

Preserve the existing four-run experiment: learning rates 1e-5 and 2e-5 at seed
20260924, then the winning rate at seeds 20260925 and 20260926. Each run has at most
five epochs, patience two, AdamW weight decay 0.01, 5% warmup, clipping 1.0 and
effective batch 16. Use the unchanged selection ranking and report seed variance.
Run sequentially on one allocated GPU; parallelize preparation, not four competing
training jobs on the same GPU.

The present audit counts 12,903 windows per epoch. Reconfirm this after porting.
For measured throughput `w` windows/second, training-only time is approximately
`12,903 / w` seconds per epoch, and the maximum four-run budget is
`258,060 / w` seconds. Add measured selection inference, checkpoint transfer and
startup overhead, and show an interruption margin. For illustration only, 5
windows/second would mean about 14.3 training hours for twenty epochs; 1 window/
second means about 71.7 hours. These are arithmetic scenarios, not GPU forecasts.

Use measured compute-unit consumption from the selected Colab account to estimate
cost. Show an upper bound before the full campaign. If it exceeds the available
budget, save and report the gap; do not silently reduce seeds, epochs or coverage.
Persist campaign progress so later sessions continue the next unfinished run.

## 9. Return to the Mac and finish evaluation

The output bundle contains all experiment/session receipts, split audit, dependency
lock, histories and per-seed metrics, checkpoint checksums, completed campaign
result and the selected safetensors weights. Preserve full resume state in Drive
until the local restore has been verified. Include source and input inventories;
no new transcript or annotation edits are returned.

Fix path portability before this transfer: use logical relative artifact names
with a root resolver, or create a separately hashed relocation receipt mapping
original paths to verified local files. Never edit the original Colab receipts to
make Mac paths appear original. Update campaign/finalizer/grade and the Swift
receipt reader together, with a cross-root restore test.

On the Mac, verify hashes and run identities, then export and evaluate through the
existing finalization workflow. Keep Core ML execution and Swift/iPhone checks on
Apple hardware. Start the final export with the documented FP32 path because the
earlier 2,048-token FP16 smoke failed the mean-logit tolerance; test the actual
trained checkpoint again. CUDA training precision does not determine Core ML
export precision.

Fit decoder/calibration from the fixed development roles, freeze the candidate,
then predict and grade all 32 original manual episodes. Run the same frozen model
through the Swift harness and shipping grader, followed by real-iPhone performance,
cancellation and background checks. Use the existing app deployment mechanism.

The existing coverage blockers still apply: the 32 reviews lack creative IDs,
explicit DAI flags and grouped multi-ad breaks. Report available metrics and those
missing requirements. Moving compute to Colab does not change release criteria.

## 10. Cutover and completion criteria

During implementation, leave the current Mac campaign and its receipts intact.
Once the Colab pilot, fresh-VM restore and durable save pass, cut over deliberately:
remove the Mac continuity/wakefulness jobs before stopping its exact trainer and
controller, so they cannot relaunch it. Preserve its last checkpoint as a separate
Mac experiment. Do not retire local data or backups as part of this cutover.

Required deliverables: CUDA/device and AMP changes; Linux lockfile; scoped data
validator and transfer-bundle builder; notebook; checkpoint sync/restore support;
portable receipts; pilot/resume evidence; all four training results; selected
checkpoint; local export, both benchmark paths and device results.

Acceptance requires: exact allowed data membership; no manual benchmark labels in
the cloud; verified GPU use and finite updates; successful interrupted restore;
complete campaign comparison and seed variance; a byte-verified Mac handoff; and
honest reporting of model metrics, missing coverage and device qualification.
Creating the notebook or completing a pilot alone is not completion of training.
