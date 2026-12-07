# TPU and GPU compared: the structure model on RunPod, December 7, 2026

This report covers the cut-down run of
[the RunPod comparison plan](../plans/STRUCTURE-MODEL-RUNPOD.md). It
repeated the TPU sweep's winning training run on one H100, and labeled
episodes with Gemma 4 31B on vLLM on 2× H200 for one hour. The TPU side is
from December 4–6: the [labeling run](2026-12-05-structure-labeling-run.md)
and the [first trained model](2026-12-06-structure-model-first-run.md).

Run data is in the git-ignored `ad-detection-model/runs/structure-model/runpod-1/`
(training) and `runs/structure/runpod-1/` (labeling). Each pod's results were
copied home and their SHA-256 sums checked before the pod was deleted.

## Headlines

- **Training runs anywhere.** The same JAX run on an H100 matched the TPU
  run at every checkpoint (final selection loss 0.501 against 0.498).
  - The H100 was 1.25× faster per step.
  - At list prices the TPU was 23% cheaper per step ($2.70/h against $4.39/h).
- **Labeling with long prompts needed GPUs.** Gemma 4 31B on vLLM on 2× H200 labeled
  all 172 queued requests in 36 minutes with no request failures.
  - 156 of the 162 episodes the TPU run couldn't label now have voted
    chapters.
  - Prompts of 31K–56K tokens, which came back as prose on v6e every time,
    were valid JSON on GPU: 137 of 138 greedy answers and 98.5% of samples.
- **Same labels on both platforms.** On 10 episodes labeled on both, GPU and
  TPU chapter boundaries agree with F1 0.95 at ±30 s, and chapter types agree
  on 97.9% of the time.
- **Capacity and operations were the biggest difference.**
  - Both RunPod pods could be logged into within 42 s of asking.
  - The TPU runs lost hours to preemption and to v5p being unavailable,
    and needed a guard script to clean up.
- **Cost.** The whole RunPod run cost $12.47: $2.62 of H100 and about $10
  of 2× H200. The TPU work cost about $43: $23 for labeling and $20 for the
  15-run sweep.

## Training: the same run on v6e-1 and H100

The run is `lr2e-06-t0.3-s1-e2-4k-seed0`, repeated exactly:

- the same `code.tar`, `base.tar`, `corpus.tar` and `windows-4k.tar` bytes;
- the same arguments;
- JAX 0.12.1 on both platforms, with `jax[cuda12]` in place of `libtpu`
  (`structure_model/requirements-gpu.txt`).

| | TPU v6e-1 (sweep-1, on-demand) | GPU H100 80GB SXM (RunPod Secure Cloud) |
| --- | --- | --- |
| List price | $2.70/h | $4.39/h |
| Request to a machine you can log into | Queued resource; three spot preemptions in the first hour before switching to on-demand | 42 s |
| Machine to first training command | 3.4 min (copy from bucket, install JAX) | about 9 min, mostly a copy retry (below); the JAX install took 19 s |
| First 25 steps, including compilation | about 92 s (its proof run used 2K windows, batch 8) | 70 s (4K windows, batch 4) |
| Steady speed | 0.53 s per step | 0.43 s per step (**1.25× faster**) |
| Whole run (3,155 steps, selection every 500) | 1,730 s | 1,381 s |
| Cost of the run at list price | $1.30 | $1.68 |
| Cost per 1,000 steps | $0.40 | $0.52 (TPU **23% cheaper**) |
| Machine lifetime and cost | Whole sweep: 15 runs, 6.2 h of training | 36 min, $2.63 |

Selection loss at each checkpoint. Lower is better. The three TPU seeds
spanned 0.498–0.503.

| Step | 0 | 500 | 1,000 | 1,500 | 2,000 | 2,500 | 3,000 | 3,155 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| TPU | 4.215 | 0.539 | 0.516 | 0.497 | 0.493 | 0.499 | 0.498 | **0.498** |
| GPU | 4.218 | 0.543 | 0.516 | 0.502 | 0.491 | 0.501 | 0.501 | **0.501** |

- **Parity.** The final losses are 0.003 apart, well inside the 0.01 bar and
  inside the seed spread. The curves match at every checkpoint, so the code
  did not depend on the TPU.
- **A finding the comparison confirmed.** Both platforms reach their best
  selection loss at step 2,000, then get slightly worse. The second epoch
  overfits a little on both. This supports the planned 1-epoch, lower
  learning-rate run.

## Labeling: Gemma 4 31B on vLLM

Same recipe as the TPU run:
- `google/gemma-4-31B-it` in BF16, the `examples` prompt;
- eight samples at temperature 0.7, plus a greedy answer;
- plain JSON, with answers capped at 2,048 tokens;
- `structure_labels.serve_client` and `collect`, unchanged.

The queue had 172 requests:
- the 140 episodes the TPU run left without usable votes, longest first;
- 22 episodes that were too long for any TPU context;
- 10 episodes already labeled on TPU, as a cross-check.

Six episodes over 104K tokens were left out.

| | TPU (December 4–6) | GPU: 2× H200 141GB, tensor parallel 2 |
| --- | --- | --- |
| Software | `vllm/vllm-tpu:gemma4` (vLLM 0.17.2), the launch-day Gemma 4 image. It predates the June 2026 fix for the long-prompt bug ([below](#why-v6e-answered-in-prose)) | vLLM 0.34.0, PyTorch 2.14 with CUDA 13, native Gemma 4 |
| List price | v6e-8 spot $5.09/h, v5p-8 spot $3.32/h | $10.58/h |
| Request to logged in | Minutes, when capacity existed. v5p was unavailable for 5 hours | 15 s |
| Weights onto the machine | Part of the 11–13 min boot to serving | 59 GB in 58 s |
| Install | In the image | 11 min of `pip install vllm` |
| Start to serving | 11–13 min from boot | 4.8 min: load 8 s, profile and KV cache, compile 40 s, CUDA graphs 16 s |
| KV cache after the weights | v6e-4 60,672 tokens; v6e-8 176,768; v5p-8 337,152 | **1,000,041 tokens**: nine 110K-token requests at once |
| Longest prompt that fit | 73,728-token context | 110,592-token context; prompts up to 103,918 |
| Prompts over 31K tokens | Prose instead of JSON on v6e every time (139 of 139 in the retry); fine on v5p | Valid JSON |
| Throughput | v6e-8: about 8.4M prompt tokens/h on prompts under 31K | 11.8M prompt tokens/h on prompts of 31K–104K; 286 requests/h; up to 64 running at once |
| Cost per million prompt tokens | about $0.61 (v6e-8, short prompts) | about $0.90 (long prompts) |
| Cost per usable episode | v6e-8 about $0.01 on short prompts. The 139 long ones cost about $4 for nothing usable | about $0.04 for the long ones |

Valid answers by prompt length on GPU:

| Prompt tokens | Episodes | Greedy valid | Samples valid |
| --- | --- | --- | --- |
| under 31K | 12 | 11 | 88 of 96 |
| 31K–56K (prose on v6e) | 138 | 137 | 1,087 of 1,104 (98.5%) |
| 56K–82K | 12 | 7 | 71 of 96 |
| 82K–104K (too long for any TPU) | 10 | 6 | 42 of 80 |

**Why the longest prompts lost answers.** Every one of the 63 invalid answers
on prompts over 56K tokens is unterminated JSON: it hit our 2,048-token
answer cap mid-list. None are prose.
- Long episodes have long chapter lists, so this is a client setting, not a
  model or platform problem.
- The TPU runs used a 4,096-token cap at first.
- Six episodes got no vote: five long ones, and a 2.5K-token one.
- Rerunning those with a 4,096-token cap would cost a few minutes.

**Quality.**
- Sample agreement within episodes was 0.83 overall. On the cross-check
  episodes it was 0.86 on GPU against 0.91 on TPU.
- There were 14.8 chapters per hour, against 2–25 in the spec.
- Across platforms, boundary F1 was 0.95 and type agreement 97.9%.
- So the GPU labels can be pooled with the TPU labels. The cross-check
  answers are discarded; the TPU labels stand.

The 156 new voted records are in
`runs/structure/runpod-1/examples/records.jsonl`. Folding them into the
corpus and retraining are next (plan §7).

### Why v6e answered in prose

The most likely cause is a known bug in vLLM TPU's attention kernel,
ragged paged attention v3. It was reported as
[tpu-inference#2755](https://github.com/vllm-project/tpu-inference/issues/2755)
and fixed by [#2756](https://github.com/vllm-project/tpu-inference/pull/2756),
merged June 12, 2026.

**What the bug did.**
- On TPU v6 and newer, with BF16 queries, the kernel kept token positions in
  16-bit integers whenever `max_model_len` was over 32,768.
- Past position 32,767 they wrapped to negative numbers. That broke the
  causal and sliding-window masks.
- The result was a strong bias towards the end of the prompt. The issue
  measured it on Gemma 3 and Gemma 4.

**Why it matches what we saw.**

| The bug's conditions | Our TPU runs |
| --- | --- |
| TPU v6 and newer only | Every v6e run failed above about 31K tokens. v5p served prompts up to 68K |
| Models with sliding-window attention | Gemma 4 31B has sliding-window layers |
| `max_model_len` over 32,768 | The v6e runs used 57,344 and 73,728 |
| Recency bias: the end of the prompt dominates | Our instructions are at the start and the transcript fills the end. The model ignored the instructions and summarized the transcript in prose |
| Silent: no error | vLLM logged nothing wrong |
| Fixed June 12, 2026 | Our `gemma4` image is vLLM 0.17.2 from Gemma 4's launch, before the fix |

**What doesn't fit exactly.** Our cutoff was 31,046 to 31,130 prompt tokens,
counted without the chat template. That is about 1.6K below 32,768. Something
in chunking or bucketing may move the point where it breaks; we haven't
checked.

**Two other differences on v6e, now less likely to be the cause:**
- vLLM chose an FP8 (`fp8_e5m2`) KV cache automatically on v6e; v5p used
  BF16.
- Gemma 4's two head sizes (256 and 512) made vLLM ask for its Triton
  attention backend. TPU has no Triton, so it used the TPU kernel instead.

**The PyTorch fallback was not the cause.** The log line "not registered in
tpu-inference. Falling back to vLLM-native Pytorch definition" means
tpu-inference had no hand-written JAX version of Gemma 4. vLLM's own PyTorch
model code ran on TPU through torchax instead.
- This is the normal path for most models.
- The upstream release notes still describe Gemma 4 26B and 31B on it.
- It was the same on v5p, which worked.
- Both paths use the same attention kernel.

**What would have avoided it.** Each of these is a hypothesis; none was rerun.
- A current `vllm/vllm-tpu` image instead of the launch-day tag.
- Or `--max-model-len 32768` on v6e, with longer prompts sent to v5p.

## Operations

| | TPU (Google Cloud) | GPU (RunPod) |
| --- | --- | --- |
| Getting capacity | Spot preemptions within minutes to an hour. v5p unavailable for five hours across three zones. Several zones refused v5p-8 or v6e-8 | Both pods running within a minute of asking. H100 SXM was listed as high stock and H200 as medium |
| Unit of rent | A TPU slice (v6e-1, -4, -8; v5p-8) | Any number of GPUs on one machine, billed per millisecond |
| Starting work | A startup script, read once at VM creation | SSH into a running container; scripts can be fixed and rerun in place |
| Software | Container image `vllm/vllm-tpu:gemma4`, from Gemma 4's launch. Gemma 4 ran on vLLM's PyTorch model code through torchax, the standard path for models without a hand-written JAX version | `pip install vllm==0.34.0`, with native CUDA kernels. JAX for training was a plain pip install |
| Storage | A GCS bucket per job, synced every 2 minutes; archive and verify before deleting | The pod's volume disk, copied to the Mac every 5 minutes over SSH; final copy hash-checked before deleting |
| Cleanup | Queued requests, VMs, buckets and stray duplicates in several zones. Two cleanup bugs, and a guard script that made the final pass | One `runpodctl pod delete` per pod; `pod list` then shows nothing |
| Leftovers that could bill | Duplicate TPUs from dropped deletes; buckets | None. No network volume was created |

**Friction on RunPod:**

| Problem | Effect | Fix |
| --- | --- | --- |
| `scp` lost the connection at once | The image's SSH has no SFTP server, so OpenSSH's default `scp` mode fails | Stream a `tar` through `ssh` |
| `pip install uv` refused | Ubuntu 24.04 marks the system Python as externally managed (PEP 668) | `--break-system-packages` just for `uv`; everything else goes in a venv |
| `setsid nohup … &` over SSH kept the session open | The local command hung until timeout. The remote job ran fine | `ssh -f`, or treat the hang as harmless |
| vLLM's first start failed: `No such file or directory: 'ninja'` | About 5 minutes lost. vLLM compiles kernels with `ninja`, which is in the venv but was not on `PATH` | Put the venv's `bin` on `PATH` |
| vLLM install took 11 min | It downloads PyTorch 2.14 for CUDA 13 (several GB) | Use a vLLM image, or a pod template with vLLM preinstalled, next time |

## Cost

| Item | Time | Cost |
| --- | --- | --- |
| H100 SXM training pod (16:50–17:26 UTC) | 36 min | $2.62 |
| 2× H200 labeling pod (17:02–17:59 UTC) | 57 min, of which 36 were labeling | about $10.0 |
| **RunPod total** (balance $45.25 to $32.77) | | **$12.47** |
| For comparison, TPU: labeling run, December 4–6 | | about $23 |
| For comparison, TPU: 15-run sweep, December 6 | 6.2 h | about $20 |

The RunPod run left nothing billable: no pods and no network volumes,
checked with `runpodctl pod list` and `network-volume list`.

## For the interview: what this shows

- **Same code, both platforms.** JAX ran unchanged on TPU and GPU and
  matched to 0.003 in loss. Portability came from JAX and XLA, not from
  porting work. The only change was a requirements file.
- **Price and performance depend on what you measure.**
  - Per training step, the TPU was 23% cheaper and the H100 1.25× faster.
  - Per usable label, the GPU was far better on long prompts, because the
    TPU's long-prompt output was unusable.
- **Memory decided the labeling.** Gemma 4 31B plus a 100K-token context
  needs a big KV cache.
  - 2× H200 left 1M tokens of cache.
  - A v6e-4 left 61K tokens, so it could run barely one long request at a
    time.
  - Price per hour mattered less than whether the work fit.
- **Software maturity.** The long-prompt failure was a silent kernel bug on
  v6e and newer, not the hardware.
  - It was fixed upstream in June 2026, but we ran the launch-day image.
  - No error was raised. The output was fluent prose, so it was found only
    by validating answers.
  - Pinning an image tag named after a model froze us on its launch-day
    software.
- **Capacity is a product feature.**
  - On TPU: spot preemptions, five hours without v5p, zones refusing
    requests.
  - On RunPod: both pods could be logged into within 42 s.
  - TPU self-service needed queued resources, startup scripts read once,
    guard scripts and bucket archiving. RunPod needed SSH and one delete
    command.
- **Where TPUs win.**
  - Steady, long training jobs at lower cost per step.
  - Big slices for large models, if you can get them.
  - A JAX-first stack with no CUDA dependency to manage.
- **The developer experience gap is fixable.** These are the concrete fixes
  from this run:
  - model image tags that track fixes, or warn when stale;
  - kernel paths validated against GPU output past 32K tokens;
  - capacity you can see before you queue for it;
  - startup scripts you can fix and rerun;
  - cleanup that can't leave duplicates.
