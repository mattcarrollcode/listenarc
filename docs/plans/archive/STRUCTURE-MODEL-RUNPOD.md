# The structure model on RunPod: a two-hour comparison with TPU

Status: done December 7, 2026; results in
[the comparison report](../../ad-model/2026-12-07-runpod-comparison.md). It was cut down to fit a $45.25 RunPod balance
and a deadline: one full training run and **one hour** of labeling. What
changed from the draft below:
- **Labeling:**
  - 2× H200 instead of 4× H100;
  - one hour of labeling, then stop;
  - human32 dropped;
  - the queue is ordered so the hour answers the comparison first.
- **Labeling queue** (172 requests):
  - the 10 longest of the 140 prompts that came back as prose on TPU;
  - 10 episodes already labeled on TPU, as a cross-check;
  - the 22 episodes too long for TPU that now fit a 108K context;
  - the remaining 130.
  - Six episodes over 104K tokens still don't fit.
- **Spend:** expected about $25: H100 $4.39/h, and 2× H200 $10.58/h.


## 1. What this answers

We trained the structure model on Google Cloud TPUs and labeled its episodes
with Gemma 4 on vLLM TPU, December 4–6. The details are in the
[labeling-run report](../../ad-model/2026-12-05-structure-labeling-run.md) and the
[first-run report](../../ad-model/2026-12-06-structure-model-first-run.md).

This plan runs both kinds of work on rented RunPod GPUs, side by side, on two
pods:

- **Training pod:** reruns **one** of the TPU training runs with the same code,
  data and settings.
- **Labeling pod:** serves Gemma 4 31B with vLLM and labels the episodes the
  TPU run could not.

It answers five questions:

1. **Getting a machine.** How long from asking for a GPU to the first training
   step or the first served answer, and how much of that is our own setup?
2. **Speed and price.** Seconds per training step and episodes labeled per
   hour, and what each costs.
3. **Same result.** Does the GPU training run reach the TPU run's selection
   loss, and do GPU labels agree with TPU labels?
4. **The TPU failure.** Does vLLM on GPU answer prompts over 31K tokens in
   JSON, where v6e answered in prose?
5. **Operations.** How hard is it to get results back and clean up, and could
   we end up paying for something left behind?

The training run is a measurement only. Its weights are not a candidate: no
grading, no export, nothing goes into the app. The labels are real data, and
retraining with them comes after this plan (§7).

## 2. Keeping the data

Nothing is deleted before its results are safely on the Mac.

- **Where results are written.** Each pod writes its results to its volume
  disk (`/workspace`), not the container disk. The volume survives a pod stop
  and a restart; the container disk does not.
- **Copying home as the work runs.** Every 5 minutes, `rsync` copies results
  and logs to `ad-detection-model/runs/` on the Mac, like the TPU's 2-minute
  bucket sync. A local watcher keeps it running even if the Claude session
  ends.
- **Before deleting a pod:**
  - a final copy is made;
  - its SHA-256 sums are checked against the pod's;
  - the files are listed in the report.
- **At the two-hour mark, nothing is cut off.**
  - If a pod's work is unfinished, the report so far is written and you
    decide whether to let it finish.
  - The spend cap (§5) is the only automatic limit. Reaching it stops the
    work, not the pod. The pod is deleted only after the final copy.
- **A pod that fails stays up** so it can be fixed in place, as with a TPU VM.

## 3. Training pod: repeat the TPU winner

**The run.** The sweep's winner, `lr2e-06-t0.3-s1-e2-4k-seed0`:

- T5Gemma 2 270M-270M with the pruned vocabulary;
- 4K-token windows, batch 4, 3,155 steps (2 epochs);
- learning rate 2e-6, 100 warmup steps, title weight 0.3, start weight 1;
- selection evaluated every 500 steps.

**Inputs.** Sweep-1's own archives, so both platforms run identical bytes.
They are in `ad-detection-model/runs/structure-model/sweep-1/bucket/jobs/sweep-1/input/`:

| Archive | Size |
| --- | --- |
| `code.tar` | 120 KB |
| `base.tar` | 429 MB |
| `corpus.tar` | 8 MB |
| `windows-4k.tar` | 136 MB |

**What the TPU run measured.** It ran on an on-demand v6e-1 at $2.70/h.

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

**The machine.**
- One H100 80GB SXM, on-demand, Secure Cloud. Its compute is the closest match
  to a v6e chip (about 990 dense BF16 TFLOPS, against 918).
- If none is free within 10 minutes, an A100 80GB instead; the report names
  the card.
- A RunPod CUDA 12 and Python 3.12 image, with a 20 GB volume disk.

**Steps.**
1. Pin GPU JAX in `structure_model/requirements-gpu.txt`: `uv pip compile`
   to `jax[cuda12]==0.12.1` and the rest of the TPU set.
2. Copy the archives to the pod and check their hashes.
3. Install the pinned requirements. `jax.devices()` must list a CUDA device.
4. Train 25 steps into a throwaway directory. The loss must be finite and
   falling.
5. Run `structure_model.train` with the arguments from sweep-1's
   `result.json`, under `setsid nohup`.

**Parity.**
- The run matches if its final selection loss is within 0.01 of 0.498, about
  twice the seed spread.
- A bigger gap is reported, not fixed. Likely causes are TF32 matmuls and
  nondeterminism.
- `params.npz` stays on the pod and is deleted with it, because the weights
  are not a candidate. The logs and `result.json` come home.

## 4. Labeling pod: Gemma 4 on vLLM GPU

**What gets labeled: 200 episodes.**

| Set | Episodes | Why they have no labels | Use of the labels |
| --- | --- | --- | --- |
| Prose answers on v6e | 139 | Prompts of 31K–56K tokens answered in prose | Training (chapter targets) |
| Too long for any TPU | 28 | 82K–99K prompt tokens | Training |
| Greedy answer only | 1 | No vote fractions | Training |
| human32 | 32 | `prepare` has no loader for it | **Chapter evaluation only** |

**Human32 labels are kept apart.**
- They go to their own directory and never enter `structure-corpus`.
- They are used only to grade chapters on human32.
- They are never used for fitting, calibration or selection.
- The human32 ad labels stay the manual ones.

**The recipe is unchanged from the TPU run:**
- `google/gemma-4-31B-it`, BF16;
- the `examples` prompt;
- eight samples at temperature 0.7, plus a greedy answer;
- plain JSON, schema decoding off;
- answers capped at 2,048 tokens;
- `serve_client` and `collect` as they are.

The only code change is a human32 loader in `structure_labels.prepare` (its
transcripts, checked against the manifest's hashes). The queue is the full
set's, filtered to the 168 corpus episodes, plus human32.

**The machine.**
- The 99K-token prompts set the size. With a 102,400-token context, one
  request needs about 62 GB of weights plus a KV cache that the TPU runs
  measured at roughly 0.9 MB per token (about 90 GB). That is more than two
  H100s.
- Start with **4× H100 80GB SXM** (tensor parallel 4, about 320 GB), or
  **2× H200** if those are free.
- vLLM's startup log must report KV capacity of at least 102,400 tokens.
  If it doesn't, move to 8 GPUs; don't shorten the context.
- vLLM is pinned to a release that supports Gemma 4 natively on CUDA. On TPU,
  Gemma 4 fell back to a generic PyTorch path, which was the main suspect for
  the prose answers. The version, the serve command and the startup time go
  in the report.
- The weights (about 62 GB) are downloaded to the pod's volume disk. A
  Hugging Face token is needed only if the model is gated.

**Steps.**
1. Start vLLM with `--max-model-len 102400 --enable-prefix-caching
   --limit-mm-per-prompt '{"image": 0, "audio": 0}'`.
2. Send the startup probe.
3. **Check JSON on long prompts first.** Send the 10 longest prose-failure
   episodes first. Every greedy answer must be valid JSON. If they come back
   in prose, stop and report: that answers question 4.
4. **Cross-check on 10 episodes already labeled on TPU.** Pick short
   episodes across roles and measure boundary agreement between GPU and TPU
   votes. These answers are discarded afterwards; the TPU labels stand.
5. Run the rest of the queue with `serve_client --concurrency` set from the
   measured KV capacity. Record episodes per hour after the first 20 to
   project the finish.
6. On the Mac, run `collect` on the copied results into
   `runs/structure/runpod-1/`. Report the same quality numbers as the
   labeling run: valid rate, boundary agreement, and type shares by duration.

**TPU numbers to compare against:**
- 11–13 minutes from boot to serving;
- v6e-8 spot at $5.09/h for 1.48 h of the full run;
- the retry produced no usable answers (about $4);
- about $23 in all for 825 usable records.

## 5. Clock and budget

| Clock | Training pod | Labeling pod |
| --- | --- | --- |
| 0:00–0:15 | Local: GPU requirements, checksums | Local: human32 loader, the 200-episode queue, checksums |
| 0:15–0:30 | Create the pod, copy inputs, install | Create the pod, install vLLM, start the weight download |
| 0:30–0:40 | Device check, 25 proof steps | vLLM start, probe |
| 0:40–1:15 | The run (about 30 min at TPU speed) | The 10 longest, then the 10 cross-check episodes |
| 1:15–1:45 | Final copy, hashes checked, pod deleted | The rest of the queue |
| 1:45–2:00 | Report | Report so far; final copy, `collect` |

The labeling pod may need longer than two hours; the projection at 20
episodes says how much. If it goes past 2:00, the pod keeps running and the
report is finished when it is done (§2).

**Spend cap: $60.**
- About $10 for the training pod.
- About $50 for the labeling pod: four H100s for up to about three hours,
  at a few dollars per GPU-hour.
- The hourly prices shown at creation are recorded.

## 6. The report

The report goes in `docs/ad-model/2026-12-0X-runpod-comparison.md`.

**Training: a table with both platforms.**
- hourly price;
- time from request to running, and from running to the first step;
- compile time;
- seconds per step;
- time and cost of the whole run, and cost per 1,000 steps;
- selection loss at step 500 and at the end;
- interruptions;
- cleanup.

**Labeling: a table with both platforms.**
- hourly price;
- time from boot to serving;
- the context that fits;
- episodes per hour;
- valid JSON rate by prompt length (under 31K, 31K–56K, over 82K);
- boundary agreement within and across platforms;
- cost per usable episode.

**A friction log**, kept to the same standard as the TPU problems. The TPU
entries to compare against:
- capacity waits and zones that refused requests;
- spot preemption;
- the startup script being read only once;
- vLLM flags (the `serve` subcommand, the `n=2` probe, schema decoding);
- deleting queued requests;
- verifying the bucket before deleting it.

**A recommendation** for the next training and labeling work, with the
reasons.

## 7. After this plan

- **Corpus and retraining.** Fold the 168 new labels into
  `structure-corpus-v2`, then retrain the winner with them. The labeled set
  now skews short, so the new labels matter most for episodes over 2 hours.
  This retraining, and a frozen candidate graded once on human32, is its own
  step.
- **Chapter grading on human32.** Grade chapters with the new labels once a
  candidate is frozen, alongside the ad grade.
- **The vLLM TPU bug report.** If GPU vLLM answers the long prompts in JSON,
  that is the comparison point for a minimal upstream reproduction of the
  v6e failure.
