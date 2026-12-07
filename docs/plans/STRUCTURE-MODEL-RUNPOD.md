# The structure model on RunPod: a two-hour comparison with TPU

Status: proposed, December 7, 2026. Owner time: a balance check and a go.

## 1. What this answers

We trained the structure model on Google Cloud TPUs (sweep-1, December 6;
[first-run report](../ad-model/2026-12-06-structure-model-first-run.md)).
This plan reruns **one** of those training runs on a rented RunPod GPU, with
the same code, data and settings. It answers four questions:

1. **Getting a machine.** How long from asking for a GPU to the first training
   step, and how much of that is our own setup?
2. **Speed and price.** Seconds per step, the cost of one full run, and the
   cost per 1,000 steps.
3. **Same result.** Does the GPU run reach the TPU run's selection loss?
4. **Operations.** How hard is it to get results back and clean up, and could
   we end up paying for something left behind?

It is a measurement, not a new model. Nothing it produces becomes a candidate.
Human32 is not touched, there is no export, and nothing goes into the app.

## 2. The run being repeated

The sweep's winner, `lr2e-06-t0.3-s1-e2-4k-seed0`:

- T5Gemma 2 270M-270M with the pruned vocabulary;
- 4K-token windows, batch 4, 3,155 steps (2 epochs);
- learning rate 2e-6, 100 warmup steps, title weight 0.3, start weight 1;
- selection evaluated every 500 steps.

The inputs are sweep-1's own archives, so both platforms run identical bytes.
They are in the git-ignored `ad-detection-model/runs/structure-model/sweep-1/bucket/jobs/sweep-1/input/`:

| Archive | Size |
| --- | --- |
| `code.tar` | 120 KB |
| `base.tar` | 429 MB |
| `corpus.tar` | 8 MB |
| `windows-4k.tar` | 136 MB |

`windows-2k.tar` and the overfit proof are not needed.

What the TPU run measured. It ran on an on-demand v6e-1 at $2.70/h.

| Measure | v6e-1 (sweep-1) |
| --- | --- |
| VM boot to first training command (copy inputs, install JAX) | 3.4 min |
| First steps, including XLA compilation | about 85 s |
| Steady speed | 0.53 s per step (steps 500 to 3,155) |
| Whole run (3,155 steps, selection every 500) | 1,750 s (29 min) |
| Training cost of the run | about $1.31 |
| Selection loss at step 500 | 0.539 |
| Selection loss at the end | 0.498 (three seeds: 0.498–0.503) |
| Interruptions | Spot v6e-1 preempted 3 times in the first hour; on-demand had none |

## 3. The machine

- **First choice:**
  - one H100 80GB SXM, on-demand, Secure Cloud;
  - its compute is the closest match to a v6e chip (about 990 dense BF16 TFLOPS, against 918);
  - spot is not used, so a preemption can't spoil the timing.
- **Fallback:** an H100 PCIe or an A100 80GB, if no SXM is free within 10
  minutes. The report names the card used.
- **Pod setup:**
  - an official RunPod image with CUDA 12 and Python 3.12;
  - a 40 GB container disk;
  - **no network volume**, so nothing billable outlives the pod;
  - SSH over direct TCP, as in the [ModernBERT pod campaign](archive/AD-DETECTION-MODERNBERT-RUNPOD.md).
- **Control:**
  - Claude drives it from the Mac with `runpodctl` and the API key in `.secrets/runpod-api-key.txt`;
  - the key is read from the file and never printed or committed.
- **Spend cap: $10.**
  - Record the hourly price shown when the pod is created.
  - At the price we expect (a few dollars an hour), two hours stay well under the cap.

## 4. The two hours

| Clock | Step | Done when |
| --- | --- | --- |
| 0:00–0:15 | **Local prep.** Pin GPU JAX: `structure_model/requirements-gpu.txt`, compiled with `uv pip compile` to `jax[cuda12]==0.12.1` and the rest of the TPU set. Write the input checksums. | The file is committed; `SHA256SUMS` covers the four archives |
| 0:15–0:30 | **Pod.** Create the pod and record the times from request to running and from running to SSH. Copy the archives over and check their hashes. | Hashes match on the pod |
| 0:30–0:40 | **Install and check.** Install the pinned requirements. `jax.devices()` must list a CUDA device. Unpack the archives as the TPU job did. Train 25 steps into a throwaway directory: the loss must be finite and falling. | A CUDA device is listed, and the loss falls over 25 steps |
| 0:40–1:15 | **The run.** Run `structure_model.train` with the arguments from sweep-1's `result.json`, under `setsid nohup` with the log on the pod. Watch the seconds at step 500. | `result.json` is written |
| 1:15–1:30 | **Back and clean.** Copy `result.json`, `log.jsonl` and the console log home, but not `params.npz`. Then terminate the pod. `runpodctl get pod` must list nothing, and the account must show no volume. | Files are local with hashes checked; no pod or volume is left |
| 1:30–2:00 | **Report.** Fill in §5. | The report is committed |

Results go to `ad-detection-model/runs/structure-model/runpod-1/`, which is
git-ignored.

**Cutting it short.** If step 500 shows the full run would end after 1:15,
stop at step 1,000. The comparison is then made at step 500 and step 1,000,
where the TPU log has both times and losses. The two-hour mark is a hard stop
for the pod whatever state the run is in: copy the logs, then terminate.

**On failure.** Keep the pod up to fix it in place, as with a TPU VM, but
only within the two hours. Each failure and its fix goes in the friction log.

## 5. The report

The report goes in `docs/ad-model/2026-12-0X-structure-model-runpod.md` and
contains:

- **A table filled in for both platforms:**
  - hourly price;
  - time from request to running, and from running to the first step;
  - compile time;
  - steady seconds per step;
  - time and cost of the whole run;
  - cost per 1,000 steps;
  - selection loss at step 500 and at the end;
  - interruptions;
  - cleanup steps and anything left billable.
- **Parity:**
  - the GPU run matches if its final selection loss is within 0.01 of 0.498, about twice the seed spread;
  - a bigger gap is reported, not fixed. Likely causes are matmul precision (TF32 on GPU against TPU's default) and run-to-run nondeterminism.
- **A friction log**, kept to the same standard as the TPU problems in the
  first-run report: what broke, what it cost, and the fix. The TPU entries to
  compare against:
  - capacity waits and zones that refused requests;
  - spot preemption;
  - the startup script being read only once;
  - deleting queued requests;
  - verifying the bucket before deleting it.
- **A recommendation:** which platform to use for the next training work,
  such as the lower learning rate run or retraining with the 139 long
  episodes, and why.

## 6. Not in this run

- **Gemma 4 labeling on GPU (vLLM).** This is the other half of the TPU
  experience, and the place where it failed: prose answers to prompts over
  31K tokens on v6e. Testing it needs Gemma 4 31B with a long context, which
  means at least two 80 GB GPUs and a model download. That doesn't fit in two
  hours. A worthwhile follow-up is to rerun the 139 long episodes with vLLM on
  GPU.
- **A sweep, other seeds, or a new learning rate.** One run is enough for
  this comparison.
- **Core ML export or grading of the GPU weights.** They are not a candidate.
