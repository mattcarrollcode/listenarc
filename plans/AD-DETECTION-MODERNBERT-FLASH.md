# Runpod Flash: full-parameter ModernBERT-base with episode timing

Status: implementation plan, September 25, 2026. No Flash resources have been
created and no training has been started. The Flash runner and timing-aware model
described here are NOT implemented by this document. Existing Pod helpers are
reusable components, not a working Flash deployment.

## 1. Objective and interpretation

Fine-tune **every parameter of ModernBERT-base**, together with the adness/start/end
heads and a new timing feature projection. No frozen backbone layers, LoRA, QLoRA,
adapters-only fitting, quantized training or previous fine-tuned weights.

Interpret the user's requested timestamp/runtime data as:

- Current timestamp: the word's absolute position in the original episode audio.
- Total runtime: the duration of that same episode audio asset.
- Derived position: elapsed fraction and time remaining.

These are inference-available MODEL INPUTS, not just log metadata. They are not
the listener's playback cursor, the training machine's clock, publication date,
or a position relative to a transcript chunk. Separately log UTC timestamps and
elapsed training runtime for monitoring and billing estimates (section 9).

Retain the original [training plan](AD-DETECTION-MODERNBERT-TRAINING.md) for data,
decoding, safety and release requirements. This proposal adds timing inputs and
Flash execution; it does not waive those requirements. Local training remains
stopped. The [Pod workflow](AD-DETECTION-MODERNBERT-RUNPOD.md) remains available,
but is not the requested Flash implementation.

## 2. Fixed dataset and final grader

Use only the preserved 1,000 transcript/final-annotation pairs from 399 shows.
Keep frozen show-disjoint train/selection/calibration memberships. Revalidate the
expected eligible counts: 793/99/100. Keep excluded records and provenance intact.
No SponsorBlock, additional episodes, new labels or synthetic training examples.
Unit-test fixtures are allowed; they never enter fitting or reported metrics.

The 32 manually reviewed episodes are the final grader, NEVER training, selection,
normalization fitting, calibration, checkpoint ranking or feature-design feedback.
They are a historically exposed regression benchmark, not a pristine holdout.
Extract only their manifests/transcript inputs into the cloud working dataset.
Do not open compressed manual-review backups on the worker. For stronger isolation,
build a training-only transfer bundle that excludes those archives entirely.

Preserve existing byte hashes and source timestamps. Derived timing tensors go
into a versioned cache, not modified transcripts. Hash-bind caches to transcript,
duration, tokenizer, timing schema, window policy and source-code versions.

## 3. Timing contract: identical Python, Core ML and Swift semantics

For each original ASR word define `t = word.start` and `D = episode.duration_seconds`,
in seconds. Use the duration of the exact transcribed asset, not an RSS estimate
or a different DAI version. Audit what `duration_seconds` means in the preserved
ASR receipts. Do not silently use the last recognized word as total audio duration:
trailing silence and unrecognized speech make those different quantities.

Use this fixed, six-element float32 feature vector, in this order:

| Index | Feature | Definition |
| --- | --- | --- |
| 0 | elapsed time | `log1p(clamp(t, 0, 86400)) / log1p(86400)` |
| 1 | total runtime | `log1p(clamp(D, 0, 86400)) / log1p(86400)` |
| 2 | relative position | `clamp(t / D, 0, 1)` |
| 3 | time remaining | `log1p(clamp(D - t, 0, 86400)) / log1p(86400)` |
| 4 | timestamp available | 1 if finite, nonnegative source timestamp is usable; else 0 |
| 5 | duration available | 1 if finite, positive duration of this asset is usable; else 0 |

The 24-hour cap is a fixed numerical normalization constant, not an episode-length
exclusion rule. Report saturation counts. No statistics from human32 determine it.
When timestamp is unavailable, zero features 0/2/3 and flag 4. When duration is
unavailable, zero features 1/2/3 and flag 5; elapsed time can still be present.
If t exceeds a supposedly known D by more than 1 second, report the inconsistency
and mark duration unavailable for the episode. Clamp smaller rounding overshoots.
Audit nonfinite/negative timestamps and retain existing exclusion rules; do not
convert corrupted training episodes into apparently valid examples.

Repeat a word's features on all its aligned subword tokens. Special/padding tokens
receive six zeros. Preserve existing first-subword supervision and overlap fusion.
Overlapping windows MUST assign identical features to the same original word.
Whitespace token alignment follows the existing tokenizer offset mapping.

At inference, obtain D from the downloaded asset metadata, use the same absolute
ASR timeline as training, and freeze it for the detection pass. An unfinished live
stream uses missing-duration mode, not an estimated final duration. Never recompute
positions on virtually cut audio: residual checking retains original coordinates.

## 4. Model architecture and full-parameter verification

Keep the pinned `answerdotai/ModernBERT-base` revision
`8949b909ec900327062f0ebf497f51aef5e6f0c8`, tokenizer, SDPA, 2,048-token windows,
512-token overlap and three dense output heads. Maintain the existing semi-Markov
decoder and development-only calibration protocol.

Add `time_features: float32[B,T,6]` as an explicit model input. Do not stringify
timestamps into transcript text or add tokenizer vocabulary in this version.
Compute `z = GELU(Linear(6,32)(time_features))`; concatenate z with each encoder
hidden state; change each head to `Linear(hidden_size+32,1)`. Initialize the text
columns with the existing head initialization and timing columns to zero. Initialize
the projection normally. This starts with text-only predictions; the timing branch
learns after its head weights move. All components are trainable.

Explicitly set and assert `requires_grad=True` for every model parameter. Build
AdamW groups covering every parameter exactly once, and record total/trainable
counts and parameter-name hashes. Do not assume that a model name proves full
fine-tuning. Smoke tests must demonstrate finite gradients and parameter changes
in embeddings, early/middle/final encoder blocks and all heads. Check the timing
projection after at least two optimizer updates because of zero-initialized timing
head columns. Flag unused trainable parameters rather than silently excluding them.

Use deterministic episode-level timing dropout on 10% of training examples per
epoch: zero the entire timing vector, including availability flags. Seed from
run seed/epoch/episode identity, and preserve decisions across windows/resumes.
This is feature masking of existing examples, not new labeled data. No timing
dropout during normal evaluation; explicitly test missing-duration mode separately.

Create a new artifact schema, e.g. `modernbert-time-v1`. Existing text-only weights
and two-input Core ML packages are not interchangeable with the new head shapes.
Fail on mismatches; do not silently discard timing or load weights non-strictly.

## 5. Flash deployment design

Use one queue-based Flash endpoint and one A100 80GB GPU per worker. Configure
`workers=(0,1)`, `gpu_count=1`, a fixed data center and a persistent network volume.
Select `GpuType.NVIDIA_A100_80GB_PCIe`; verify actual GPU/VRAM at startup. Set an
explicit job execution timeout, not an unlimited default. Proposed initial policy:
30-minute worker slices with a 40-minute endpoint timeout, adjusted only after
measuring initialization and checkpoint overhead. These are application choices,
not asserted Runpod hard limits. Pin/test the exact `runpod-flash` SDK release
during implementation. [Flash endpoint parameters](https://docs.runpod.io/flash/configuration/parameters).

Flash persistent storage mounts at **`/runpod-volume`**, not the Pod workflow's
`/workspace`. Use `/runpod-volume/listenarc/<experiment-id>/` for checkpoints,
receipts, immutable source/data bundles and model cache. Container disk is only
scratch/cache. Start with 150GB persistent capacity for the comparison campaign,
verify measured headroom, and retain independent local backups.
[Flash storage](https://docs.runpod.io/flash/configuration/storage).

Target the same numerical stack as requested earlier: PyTorch 2.8.0, CUDA 12.8,
BF16, current pinned Transformers/tokenizer dependencies and Python 3.12. Flash
managed workers and the user's prebuilt PyTorch Pod template are different delivery
mechanisms. First try a managed Flash function with explicit pinned dependencies
and a packaged, hash-verified copy of `text_ads`/`corpus.py`; validate its torch/CUDA
build before fitting. Do not assume imported local project files exist remotely.

If that cannot reproduce the stack, build a Flash-compatible queue worker image
from the chosen PyTorch 2.8/CUDA 12.8 base, add the pinned code/dependencies and
Serverless handler entrypoint, and deploy its immutable digest via Flash. A plain
Pod image with a Jupyter entrypoint is NOT a finished queue worker. Do not configure
both a managed decorator and custom-image invocation as if they were equivalent.
[Flash custom-container guidance](https://docs.runpod.io/flash/custom-docker-images).

Provisioning requires the user's Runpod credentials and paid-resource approval;
the future launcher must offer a no-provision dry run and display resource/cost
configuration before creating anything. Keep API keys local, out of bundles,
request logs and Git. Do not forward GitHub credentials to the training worker.
Upload a private checksummed training bundle using authenticated Runpod storage
access; no AWS/GCP/Azure account is needed. Bundle upload/resume verification is
a required implementation deliverable, not a manual per-episode operation.

## 6. Bounded jobs, durable progress, idempotent resume

Do NOT send the entire multi-run campaign as a blocking synchronous request.
Submit asynchronously using `/run`, persist the returned job ID, and poll `/status`.
Return only run IDs, progress and artifact hashes, not weights or transcripts in
the response. A local disconnect must not create duplicate jobs or lose knowledge
of an active one. [Flash request API](https://docs.runpod.io/flash/apps/requests).

Define a slice request by experiment ID, run ID, expected checkpoint generation,
source/data/config hashes, slice budget and unique request ID. Allow only declared
IDs under the experiment root; never accept arbitrary shell commands or paths.
Persist submission intent before calling the API. On ambiguous network failure,
reconcile remote job/volume state before retrying.

Worker procedure:

1. Validate GPU, stack, mount, input hashes and architecture. Acquire a tested
   cross-process exclusive run lock on shared storage. Prove locking semantics on
   the actual mounted volume; do not assume local `flock` behavior transfers.
2. Check the request journal. A completed request returns its saved receipt; a
   stale expected generation never starts a second optimizer writer.
3. Resume model, optimizer, scheduler, Python/torch/CUDA RNG, timing-mask policy,
   epoch/order/window position, validation phase and best-checkpoint binding.
4. Train until the slice budget approaches its checkpoint reserve. Save only after
   completed accumulation groups. Never mark a sliced epoch as fully evaluated.
5. Write a new checkpoint generation, flush and hash-verify it; publish a completion
   marker last. Keep at least two verified generations and referenced best weights.
6. Return `needs_resume` or `run_complete` with the durable generation. Release lock.

Checkpoint every five minutes or 512 windows, whichever comes first, at optimizer
boundaries. Reserve at least max(120 seconds, twice observed save time) before the
job deadline. If one update cannot fit the reserve, stop safely before starting it.
Handle epoch-end validation as resumable phases (loss and span metrics), so a long
validation pass does not cause repeated timeout/retraining. Save its accumulators
and episode cursor, or budget a separately checkpointed validation job.

A local orchestrator submits the next slice only after confirming the prior one
finished. If it exits, the current remote slice finishes safely; no further slices
are submitted until the orchestrator resumes. This is intentional cost containment.
Do not rely on worker-local process memory or promise that a laptop-off campaign
continues without a running controller. Progress recovery comes from the volume,
not the API result-retention window.

Bound retries to three per slice, with backoff and status reconciliation. Identity,
nonfinite-loss and repeated corruption errors stop the campaign. Support a durable
stop flag checked between updates, plus documented remote job cancellation for an
immediate stop. Cancellation may lose work since the last completed checkpoint.

## 7. Training recipe and comparison

Use BF16 autocast, FP32 master weights/AdamW state, effective batch 16, initial
microbatch 1, existing positive weighting/auxiliary losses, weight decay 0.01,
5% warmup, gradient clip 1.0, at most five epochs, patience two. Preserve exact
partial-accumulation normalization. Keep SDPA; Flash the platform does not imply
the FlashAttention library. Fail on nonfinite losses/gradients.

Predeclare two architectures: text-only control and text+timing. For EACH:

- Compare learning rates 1e-5 and 2e-5 at seed 20260924.
- Repeat its selected rate at seeds 20260925 and 20260926.
- Rank checkpoints using the existing safety-constrained development metrics.

This is **eight runs maximum**, up to forty epochs total, roughly twice the prior
four-run campaign's fitting budget. All runs start from the same pinned public
backbone; no reuse of trained control weights as the timed initialization.
Do not launch eight GPUs: the default runs sequentially on one Flash worker.

Choose the timed candidate using development results only. Report matched-seed
deltas against the control, especially content loss, ad recall, full-ad completion,
boundary errors, ad-free false skips and duration/episode-position strata. Test
masked timing and mismatched/missing-duration robustness on development data.
Timing may learn misleading positional shortcuts; do not claim improvement merely
because training loss decreases. If it regresses safety, stop promotion and report
that finding; do not inspect human32 to redesign the features.

Freeze one final timed candidate and its calibration/decoder before final human32
grading. No repeated benchmark-guided candidate selection. Existing release
coverage requirements remain even if they prevent deployment.

## 8. Core ML and ListenArc changes before costly training

Export an untrained/tiny diagnostic timed model first to prove the new three-input
interface is convertible. Use FP32 Core ML initially because existing FP16 export
did not meet the parity tolerance. This diagnostic is not a production model.

Update Swift tokenizer/window mapping to emit `[1,T,6]` features from ASR word
timestamps and exact asset duration. Mirror Python float32 normalization, masks,
clamps and missing-value rules. Pin the feature schema/digest in the package
manifest and cache key. Pass it through initial detection, boundary/refinement
and residual verification paths; retain original timeline mapping after cuts.

Require Python/Swift golden timing-vector tests, PyTorch/Core ML logit parity at
full context, identical decoded spans under tolerance, and malformed/missing
duration tests. Extend the real Swift human32 harness to include timing-input
hashes, asset-duration provenance and schema version in its receipts.

After cloud fitting, download/hash-verify selected weights and receipts, calibrate
on development data, freeze all 32 predictions before labels, and grade on the Mac.
Perform shipping-path evaluation and physical iPhone memory/latency checks. The
32 reviews still lack some required creative/DAI/multi-ad-break coverage; report
those blockers without inventing annotations or restoring a two-reviewer gate.
Deployment uses ListenArc's existing mechanism only after release qualification.

## 9. Runtime telemetry and budget

Every event includes `event_time_utc`, experiment/run/job/request IDs, epoch,
window/update counts, loss, learning rate, GPU memory, last durable generation,
and checkpoint age. Use monotonic clocks for elapsed durations, UTC only for dates.
Persist accumulated active-training and validation seconds across worker restarts.
Also record queue wait, worker initialization, data restore, checkpoint IO and
total campaign wall time separately. Avoid double-counting retries as successful
optimizer progress; billable work may exceed useful training time.

Run a real A100 pilot: 16 warmup + at least 32 measured full-context training windows,
then measured validation and checkpoint write/read. Compare the timed and control
paths. Estimate campaign time from measured work counts plus validation, IO and
cold-start overhead, not Mac multipliers. Record the current Flash rate rather
than reusing Pod hourly pricing. Display estimate/range before full submission.

Require an explicit maximum spend or GPU-time budget in the launcher configuration;
there is no safe inferred unlimited budget. Enforce it conservatively before each
slice, including retry/initialization allowance. Track actual charges where available
and describe local estimates as estimates, not a provider billing guarantee. Use
minimum workers zero and verify endpoint scale-down after completion. Persistent
storage may continue billing; preserve backups before any user-approved deletion.

## 10. Implementation order and acceptance tests

1. **Feature contract**: add `text_ads/time_features.py`; update `data.py` and
   `windows.py`. Tests cover origin offsets, overlapping windows, subwords, padding,
   unknown duration, nonfinite values, end-of-episode, >24h cap and DAI identity.
2. **Model**: update `model.py`, `train.py`, `predict.py`; add versioned checkpoint
   loading, full-parameter audit and deterministic timing dropout. Tiny controlled
   tests prove gradients/updates and reject old head shapes.
3. **App feasibility**: update `export_coreml.py`, `package.py`, Swift model adapter,
   tokenizer/window builder and harness. Prove feature/logit parity BEFORE full fit.
4. **Sliced training**: refactor trainer into resumable phases without changing
   ordering/loss. Save architecture, dependencies, feature hashes and partial-phase
   state. Test interrupted vs uninterrupted CPU runs; then repeat on A100.
5. **Flash plumbing**: add `flash/worker.py`, `flash/launch.py`, pinned SDK requirements,
   source/data bundle builder and authenticated transfer helper. Parameterize storage
   root; do not run the Pod-only mount check against `/runpod-volume`.
6. **Orchestration**: persistent journal, async submission/status, idempotency,
   cross-worker lock, stop flag, budget and bounded retries. Mock API tests cover
   duplicate delivery, lost submission response, stale state and controller restart.
7. **Remote pilot**: validate stack, full-context steps, timing schema, parameter
   updates, save/reload, corrupted-latest fallback, worker replacement and timeout
   during validation. Run without human labels available to the worker.
8. **Campaign**: freeze eight-run recipe and implementation/source pins, obtain
   budget approval, run and export. Never change code underneath an active run.
9. **Grade/handoff**: select using development only, immutable return receipts,
   Mac export/grade, Swift/iPhone checks and honest qualification report.

The future launcher must provide `dry-run`, `prepare`, `pilot`, `submit`, `status`,
`resume`, `stop` and `download` commands, with examples and clear exit codes. These
are REQUIRED DELIVERABLES, not commands available in the repository today. Setup
should require only Runpod credentials, region/volume and spending limit—not
individual episode uploads or user edits to training code.

Done means: a resumable Flash campaign has trained the entire backbone with timing
inputs, development evidence compares it fairly with text-only fitting, returned
artifacts verify, and the fixed manual benchmark plus app-path checks are reported.
Writing this plan or completing a serverless job alone is not model qualification.
