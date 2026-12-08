# One model from TPU to iPhone: a summary, December 2026

The structure-model work on Cloud TPU, JAX and vLLM, end to end. This compiles December 4–7 from the reports, plans, run logs and
notes. Each point ends with **Dig in**: where to find the evidence. Paths are
relative to the repository root. `runs/` is git-ignored, so those files are
on this Mac only.

## The story in 60 seconds

> ListenArc is my iPhone podcast player, and I wanted one small on-device
> model to split every episode into typed, titled chapters, with ads as one
> of the types.
>
> I used Gemma 4 31B on vLLM on Cloud TPU to label 822 episodes, eight
> samples each with voting. I trained T5Gemma 2 270M in JAX on a v6e-1. I
> wrote the JAX model myself, because no JAX weights are published. Then I
> exported it to Core ML and shipped it to TestFlight.
>
> It beats my previous ad model on six of seven ad metrics. The TPU work cost
> about $43 of a $100 budget.
>
> Then I repeated the work on rented GPUs to compare. The same JAX run
> matched to 0.003 in loss. The H100 was 1.25× faster, and the TPU was 23%
> cheaper per step.
>
> The most interesting finding was a silent bug. Gemma 4 answered in prose
> instead of JSON on v6e for prompts over about 32K tokens. It was a known
> kernel bug, already fixed upstream, but I was on a stale launch-day image.

## Key numbers

| What | Number |
| --- | --- |
| Episodes labeled by Gemma 4 on TPU | 822 voted (of 992 queued); 139 failed on v6e, 28 too long for any TPU |
| Labeled on GPU afterwards | 156 of the 162 missing, in 36 min on 2× H200 |
| TPU spend | about $23 labeling + about $20 sweep = **$43 of $100** |
| RunPod spend | **$12.47** (H100 $2.62, 2× H200 about $10) |
| Model | T5Gemma 2 270M-270M, vocabulary pruned from 262K to 37,888 tokens, 4K-token windows |
| Sweep | 15 runs, 6.2 h on one on-demand v6e-1; winner lr 2e-6, 2 epochs, 4K windows |
| One training run | v6e-1: 29 min, $1.30, 0.53 s/step. H100: 23 min, $1.68, 0.43 s/step |
| Parity, TPU against GPU | final selection loss 0.498 against 0.501 (seed spread 0.498–0.503) |
| Ads on human32 against the old model | recall 0.912 vs 0.905; content wrongly skipped 0.21% vs 0.27%; start error p95 4.6 s vs 19.3 s; end error p95 1.6 s vs 12.7 s |
| KV cache after the weights, Gemma 4 31B | v6e-4 61K tokens; v6e-8 177K; v5p-8 337K; 2× H200 **1,000K** |
| vLLM startup | TPU 11–13 min from boot; GPU 4.8 min to serving (plus 11 min of pip install) |
| Previous model (ModernBERT, Sept) | 5 runs on one A40 in 6.5 h, about $3; 292 MB FP16 on the Neural Engine; ads only |
| On the iPhone | Core ML FP16 on the GPU: 554 ms per 4K window on the Mac; Neural Engine and int4 lose too much accuracy |

## 1. The whole lifecycle on Google's stack: label, train, ship

**Point.** I did one project end to end:
- inference at scale: Gemma 4 31B on vLLM TPU;
- post-training: a T5Gemma 2 fine-tune in JAX;
- compression and edge deployment: vocabulary pruning and FP16 Core ML.

That is the path a developer takes, and every step had friction worth
reporting.

- **Quality from compute, not hand corrections.** I had about one hour of my
  own time. So the quality came from:
  - prompt variants chosen by evidence;
  - eight samples per episode at temperature 0.7, plus a greedy answer;
  - voting, with soft targets weighted by vote fraction;
  - a 15-run sweep.
- **One model replaced two.** It replaced a 292 MB ModernBERT ad model and
  Apple's Foundation Models chapter path. Ads became "skip chapters of type
  ad".

**Dig in:**
- [docs/plans/EPISODE-STRUCTURE-MODEL.md](../plans/archive/EPISODE-STRUCTURE-MODEL.md):
  §0 the idea, with a table of what each part of the project shows;
  §2 labeling design; §3a model choice; §9 cost.
- [docs/plans/STRUCTURE-MODEL-FROM-822.md](../plans/archive/STRUCTURE-MODEL-FROM-822.md):
  the training plan.
- [docs/plans/STRUCTURE-MODEL-APP.md](../plans/STRUCTURE-MODEL-APP.md):
  shipping it.

## 2. Serving Gemma 4 on vLLM TPU: what it took

**Point.** It worked, but only after five fixes that a developer would hit on
day one.

| Problem | Effect | Fix |
| --- | --- | --- |
| The image's entrypoint needs `vllm serve`; the startup script passed only flags | The server never started; the VM reads its startup script once, so every queued request carried the bug | Name the subcommand; fail fast if the container dies |
| JSON-schema decoding (xgrammar) | Garbage on v5p ("Failed to advance FSM"); about 25 min of spot time lost | Schema decoding off; plain JSON, validated, one retry |
| Probe sent `n=2` at temperature 0 | vLLM refuses; the VM deleted itself after 11 min | One greedy probe |
| The VM deleted itself on any failure | Every fix cost another 11–13 min of image pull and compilation | Keep the VM up on failure; the labeling step is rerunnable |
| One context limit for every TPU | A v6e-4's KV cache holds only 60,672 tokens after the weights | `--max-model-len` per TPU type |

- **Memory shaped everything.**
  - Gemma 4 31B is about 62 GB of weights, and our prompts reach 104K tokens.
  - A v6e-4 runs barely one long request at a time.
  - A v6e-4 was about 5× slower than a v5p-8 for this job.

**Dig in:**
- [the first-run report, "vLLM serving of Gemma 4"](2026-12-06-structure-model-first-run.md#vllm-serving-of-gemma-4-the-labeling-runs-december-46)
- [the labeling-run report](2026-12-05-structure-labeling-run.md): Issue 2
  (capacity) and the KV numbers.
- Server logs: `ad-detection-model/runs/structure/{pilot,full,full-retry}/vllm.log`.
- Code:
  - `ad-detection-model/structure_labels/vm_job.sh`, the startup script;
  - `serve_client.py`, which holds the JSON-schema note;
  - `session.py`, which pins the image at line 62.

## 3. The v6e long-prompt failure: a debugging story

**Point.** It was silent: fluent prose instead of JSON, and no error. I first
blamed the wrong thing (the PyTorch fallback). The real cause was a known
kernel bug, fixed upstream months before. I was on a stale model-named image.

**Symptom.**
- 139 episodes answered in prose on every sample, for example "This episode
  features astronomer Chris Lintott…".
- On v6e, every prompt above 31,130 tokens failed and every one up to 31,046
  passed. That held on both v6e-4 and v6e-8, at both context limits.
- On v5p, prompts from 32.9K to 68.3K worked.

**How I found the pattern.**
- At first I called it a v5p problem, because those results came first.
- Splitting the results by VM showed the opposite: v6e failed and v5p
  worked.

**Cause (most likely; not rerun).**
- The bug is [tpu-inference#2755](https://github.com/vllm-project/tpu-inference/issues/2755),
  fixed by [#2756](https://github.com/vllm-project/tpu-inference/pull/2756)
  and merged June 12, 2026.
- The ragged paged attention v3 kernel kept token positions in int16 on TPU
  v6 and newer, with BF16 queries, whenever `max_model_len` > 32,768.
- Past position 32,767 they wrapped negative and broke the causal and
  sliding-window masks. The result was recency bias.
- Our prompts put the instructions first and the transcript last. So the
  model ignored the instructions and summarized the transcript.
- Every condition matches:

| The bug needs | We had |
| --- | --- |
| TPU v6 or newer | v6e |
| A sliding-window model | Gemma 4 |
| A context over 32K | 57,344 and 73,728 |
| A build from before June | `vllm/vllm-tpu:gemma4`, vLLM 0.17.2, from Gemma 4's launch |

- **Open point.** Our cutoff was about 1.6K tokens below 32,768. I haven't
  checked why.

**The fallback was a red herring.**
- The log line "not registered in tpu-inference. Falling back to vLLM-native
  Pytorch definition" only means there is no hand-written JAX Gemma 4.
- vLLM's PyTorch model code then runs on TPU through torchax. That is the
  normal path for most models.
- It appeared identically on v5p, which worked.
- Both paths use the same attention kernel.

**Other v6e-only differences I noticed.**
- vLLM chose an FP8 (`fp8_e5m2`) KV cache automatically on v6e; v5p used
  BF16.
- Gemma 4's two head sizes (256 and 512) made vLLM request Triton attention.
  TPU has no Triton, so it used the TPU kernel instead.

**Lessons for developers.**
- Validate every structured answer.
- Check the first 10 answers before letting a run continue. That would have
  stopped the retry after 12 answers and saved about $4.
- Don't pin model-named launch tags.

**Asks for the platform.**
- Image tags that track fixes, or warn when stale.
- Kernel paths validated against GPU output past 32K tokens.
- A model support matrix that resolves. The current docs URL returned 404.

**Dig in:**
- [the comparison report, "Why v6e answered in prose"](2026-12-07-runpod-comparison.md#why-v6e-answered-in-prose)
- [the labeling-run report, Issue 1](2026-12-05-structure-labeling-run.md#issue-1-gemma-4-answers-in-prose-on-v6e-for-prompts-over-about-31k-tokens)
- Log evidence, all in `ad-detection-model/runs/structure/*/vllm.log`:
  - `fp8_e5m2` appears only in the v6e logs;
  - the line "Falling back to vLLM-native Pytorch definition. JAX-native
    architectures: [...]" lists 10 architectures and no Gemma.
- Upstream:
  - [tpu-inference releases](https://github.com/vllm-project/tpu-inference/releases):
    v0.28.0 says "gemma-4 on the torchax path… 26B/31B benchmarks pass";
  - [vLLM TPU unified backend](https://vllm.ai/blog/2025-10-16-vllm-tpu),
    which explains the fallback design.

## 4. JAX portability: the same run on TPU and GPU

**Point.** The training code moved from TPU to GPU with one requirements
file (`jax[cuda12]==0.12.1` in place of `libtpu`). The loss curves match at
every checkpoint.

| | v6e-1 | H100 SXM |
| --- | --- | --- |
| Price | $2.70/h | $4.39/h |
| Speed | 0.53 s/step | 0.43 s/step (**1.25× faster**) |
| Run (3,155 steps) | 1,730 s, $1.30 | 1,381 s, $1.68 |
| Per 1,000 steps | **$0.40** (23% cheaper) | $0.52 |
| Final selection loss | 0.498 | 0.501 |

- Both are at their best at step 2,000 (0.493 and 0.491) and overfit a
  little after it. The comparison confirmed a modeling finding.
- **How to frame it.** XLA and JAX make the hardware choice a pricing and
  availability decision, not a porting project.

**Dig in:**
- [the comparison report, "Training"](2026-12-07-runpod-comparison.md#training-the-same-run-on-v6e-1-and-h100)
- Step logs:
  - TPU: `ad-detection-model/runs/structure-model/sweep-1/bucket/jobs/sweep-1/runs/lr2e-06-t0.3-s1-e2-4k-seed0/log.jsonl`;
  - GPU: `ad-detection-model/runs/structure-model/runpod-1/pod-copy/runs/lr2e-06-t0.3-s1-e2-4k-seed0/log.jsonl`.
- `ad-detection-model/structure_model/requirements-gpu.txt` and `requirements-tpu.txt`.

## 5. Inference economics: memory decides, not price per hour

**Point.**
- For long-context serving, the question was whether the work fit in memory.
- 2× H200 ($10.58/h) left 1M tokens of KV cache and ran 64 requests at once.
- A v6e-4 left 61K tokens.

**GPU labeling run.**
- 172 requests in 36 min, at 286 per hour and 11.8M prompt tokens per hour,
  with no request failures.
- Of the 31K–56K prompts that were prose on v6e, 137 of 138 greedy answers
  were valid JSON, and 98.5% of samples.

**Cost.**
- About $0.90 per million prompt tokens on GPU, with long prompts.
- About $0.61 on a v6e-8, with short prompts.
- On short prompts the TPU is cheaper. On long prompts, the TPU output we got
  was unusable.

**Cross-platform agreement.** On 10 episodes labeled on both, boundary F1 was
0.95 and type agreement 97.9%. So the labels can be pooled.

**My own mistake.** Every invalid long answer on GPU (63 samples) was cut off
by the client's 2,048-token answer cap. Long episodes have long chapter
lists.

**Dig in:**
- [the comparison report, "Labeling"](2026-12-07-runpod-comparison.md#labeling-gemma-4-31b-on-vllm)
- `ad-detection-model/runs/structure/runpod-1/pod-copy/vllm.log`: the KV
  cache size line, and the engine-init time of 238 s.
- `runs/structure/runpod-1/examples/records.jsonl`: the 156 new labels.

## 6. Capacity and operations are product features

**On TPU.**
- Spot v5p-8 and v6e were preempted within minutes to an hour.
- **v5p was unavailable for five hours** across three zones, for spot and
  Flex-start alike.
- Several zones refused v5p-8 or v6e-8.
- Spot v6e-1 was preempted three times in the sweep's first hour, and I moved
  it to on-demand.

**On RunPod.** Both pods could be logged into within 42 s.

**Self-service friction on TPU.**
- Queued resources use quota in any state.
- A delete sent to a request still being set up can be dropped. Duplicate
  TPUs went ACTIVE and billed.
- The startup script is read once.
- Cleanup bugs.
- Composite bucket objects have no MD5, so archive verification failed.
- An overnight guard script was needed to clean up.

**On RunPod.**
- SSH into a running container, fix scripts in place.
- One `pod delete`.
- Its friction: no SFTP for `scp`, PEP 668 on the system Python, `ninja`
  not on `PATH`, and an 11-minute vLLM install.

**How to frame it.** The hardware was competitive. The day-to-day experience
around it decided the time spent.

**Dig in:**
- [the labeling-run report](2026-12-05-structure-labeling-run.md): Issue 2
  (capacity), Issue 3 (cleanup bugs), Issue 4 (operations).
- [the first-run report](2026-12-06-structure-model-first-run.md): spot
  preemption, changing the grid on a running VM, the bucket archive.
- [the comparison report, "Operations"](2026-12-07-runpod-comparison.md#operations)
- Code:
  - `ad-detection-model/structure_labels/session.py`;
  - `structure_model/session.py`;
  - `runs/structure/full-retry/guard.sh`.

## 7. The model work: T5Gemma 2 in JAX

**Why T5Gemma 2 270M-270M.**
- The bidirectional encoder labels every word.
- The decoder writes titles.
- It is the only open Google model that does both at phone size.

**No JAX weights are published.**
- T5Gemma 2 is released only as PyTorch safetensors for Hugging Face
  Transformers.
- Gemma itself has JAX/Flax checkpoints on Kaggle and the `gemma` JAX
  library. T5Gemma 2 has no JAX checkpoint and no JAX model code.
- The options:
  - PyTorch on TPU (PyTorch/XLA or torchax), which gives up JAX;
  - a converter, which doesn't exist for this architecture;
  - writing the forward pass in JAX and loading the published weights. I chose
    this.

**What the JAX model is.** `t5gemma2.py`, 252 lines, text encoder and decoder
only.
- **No conversion step.**
  - Parameters are a flat dict keyed by the PyTorch names, and linear weights
    keep PyTorch's `[out, in]` layout.
  - Loading is two renames: the file's `encoder.*` becomes
    `encoder.text_model.*`, and the decoder reuses the encoder's embeddings.
- **What had to match Hugging Face exactly:**
  - norms before and after attention and the MLP, plus a norm on queries and
    keys;
  - grouped-query attention;
  - layers that alternate sliding-window and full attention, each with its own
    rotary settings;
  - the encoder's two-sided sliding window;
  - the decoder's merged attention: self and cross attention in one softmax,
    with shared key/value projections and no rotary positions on encoder keys;
  - the tied output layer, and a softcap of 30 on the final logits.
- **Memory.** Each layer is recomputed in the backward pass
  (`jax.checkpoint`). Otherwise the attention scores don't fit a v6e-1's 32 GB.

**How it was checked.**
1. *A tiny random model.* Encoder outputs and logits match Hugging Face to
   2e-5, with padding, sliding windows, merged attention and the softcap.
2. *The real weights.* Two details the tiny model couldn't expose made the
   encoder outputs wrong by orders of magnitude:
   - the full-attention layers scale rotary positions by a factor of 8;
   - the checkpoint's embedding scale is rounded to BF16.

   After fixing both, the encoder outputs (magnitudes around 333) were within
   0.02, and the logits within 1e-4.
3. *Training checks on the Mac's CPU.* One batch overfits (loss 4.94 to
   0.005), and real labels beat shuffled ones.

**Why it matters.**
- **Developer friction.** A Google model on Google's own framework and
  hardware had no first-party path. The details live only in the Hugging Face
  source.
- **The bugs are silent.** Both real-weight bugs gave plausible numbers with no
  error. Only a parity check against a reference caught them, the same lesson
  as the v6e prose answers (§3).
- **The payoff.** The same code then ran unchanged on TPU and an H100, with
  selection losses 0.003 apart (§4).
- **Not the last copy.** The Core ML export needed a PyTorch version
  (`torch_mirror.py`), so the model exists three times: Hugging Face, JAX for
  training, and PyTorch for export.
- **The ask.** Release T5Gemma 2 in the `gemma` JAX library and on Kaggle next
  to Hugging Face, as Gemma is.

**Be ready for.**
- A search on December 7 found no JAX T5Gemma 2 checkpoint, but check the
  Kaggle T5Gemma page before saying none exists.
- How it was written: with Claude Code against the Hugging Face source,
  checked by the parity tests.

**Compression.**
- Dropped the vision tower.
- Pruned the vocabulary from 262K to 37,888 tokens, using the tokens in the
  corpus plus an English sample.

**Sweep findings.**
- 4K windows beat 2K by more than the seed spread.
- Lower learning rates won, and 2e-6 was the edge of the grid.
- The loss weights barely mattered.
- 4 epochs overfit.

**Dig in:**
- [the first-run report, "Sweep"](2026-12-06-structure-model-first-run.md#sweep)
- Code: `ad-detection-model/structure_model/t5gemma2.py` (its docstring says
  "No JAX weights are published"), `prune.py`, `train.py`, `sweep.py`.
- Parity test: `ad-detection-model/tests/test_structure_t5gemma2.py`.
- Commits:
  - `87a6fb5`: the JAX model, the tiny-model parity test and the CPU checks;
  - `e6a1d21`: the real weights, with the rotary-scaling and embedding-scale
    fixes.
- The plan's reasoning:
  [EPISODE-STRUCTURE-MODEL.md §4](../plans/archive/EPISODE-STRUCTURE-MODEL.md#4-training).
- Upstream:
  - [T5Gemma 2 announcement](https://blog.google/innovation-and-ai/technology/developers-tools/t5gemma-2/)
    and [paper](https://arxiv.org/html/2512.14856v1);
  - [google/t5gemma-2-270m-270m](https://huggingface.co/google/t5gemma-2-270m-270m);
  - Gemma's own JAX path, for contrast: [fine-tuning Gemma with JAX and
    Flax](https://ai.google.dev/gemma/docs/jax_finetune).

## 8. Getting to the phone: Core ML lessons

**FP16 overflow.**
- Gemma's residual stream peaks around 100K, above FP16's 65,504, and
  RMSNorm squares it.
- The PyTorch mirror rescales the stream by 1/64 and normalizes by each row's
  largest value. The scale cancels, so float32 results are unchanged.

**Compute units.**

| Setting | Type agreement | Note |
| --- | --- | --- |
| FP16 on the GPU | 0.998 | 554 ms per 4K window; used |
| Neural Engine | 0.960 | Drifts in the last six layers |
| `.all` | 0.57 | Core ML splits the model across units and the result is wrong |
| int4 | 0.896 | |
| int8 on the GPU | 0.989 | Deferred to the backlog |

**Shipping path graded on its own.** The app's Swift code ran on the
simulator on all of human32 and matched the PyTorch grade, with 2 s more
content cut in 21 hours.

**Two problems only real devices showed.**
- *GPU crash.* On an iPhone 18 Pro, Core ML threw an Objective-C exception
  from a GPU prediction, which Swift can't catch. The simulator can't run the
  GPU function at all. I added a small Objective-C wrapper so the app falls
  back to the CPU.
- *Spacing bug.* The corpus kept the speech recognizer's leading space on
  each word, and the app trimmed it.
  - On real episodes the model found no ads.
  - The grade missed it, because its transcripts came from the corpus.
  - The lesson: also grade on transcripts made by the app's own
    transcriber.

**Dig in:**
- [the first-run report, "Core ML"](2026-12-06-structure-model-first-run.md#core-ml)
- [STRUCTURE-MODEL-APP.md, "Where it stands"](../plans/STRUCTURE-MODEL-APP.md#where-it-stands)
- Code:
  - `ad-detection-model/structure_model/torch_mirror.py`: the FP16
    rescaling;
  - `app/ListenArc/Sources/StructureModel/StructureModel.swift` and
    `ObjCExceptions.m`: the GPU fallback;
  - `ModelTranscript.swift`.
- The int8 deferral: [BACKLOG.md](../plans/BACKLOG.md).

## 9. Evaluation discipline

**The held-out set.** Human32 has 32 hand-labeled episodes.
- It is graded once per frozen candidate.
- It is never used for fitting, calibration or selection.
- The decoder is chosen on the selection role and calibrated on the
  calibration role.

**Honest misses.**
- *Complete ad breaks: 0%, against 7.3% for the old model.* Ads end 0.06 s
  before the label, and "complete" allows no gap. The fix is a decoder
  change, chosen on calibration and graded as a new candidate.
- *Small chapter types are weak:* outro 0.40 and housekeeping 0.00 on the
  held-out set.
- *A vocabulary leak, found in review:* the pruning counted held-out
  episodes' tokens. No labels leaked, but it was a small advantage, and it is
  now fixed.

**Dig in:**
- [docs/ad-model/training-spec.md](training-spec.md)
- [the first-run report, "Ads on human32" and "Chapters"](2026-12-06-structure-model-first-run.md#ads-on-human32)
- Run data: `ad-detection-model/runs/structure-model/eval-1/`.

## 10. Where TPUs win, said fairly

- **Cost per training step.** The v6e-1 was 23% cheaper per step for this
  JAX run.
- **Big memory slices.** A v5p-8 held 337K tokens of KV cache and served
  prompts up to 68K fine.
- **JAX-first.** There was no CUDA stack to manage. The TPU training install
  was a pinned `libtpu` and nothing else.
- **Where the time went.** Capacity, a stale serving image for a new model,
  and self-service operations. Not the chips.

## 11. Against the previous model: ModernBERT, September

**Point.** The ad model before this one was ModernBERT-base, fine-tuned in
PyTorch on a rented RunPod GPU. It shipped in every build from October 1 to
December. Comparing the two shows what the LLM-labeling and TPU route bought,
and what it cost.

| | ModernBERT (timing-v1), September | Structure model, December |
| --- | --- | --- |
| Task | Ads only: three token heads (ad, ad start, ad end) | Every chapter, with a type (ad is one) and a title |
| Chapters | A separate path: Apple's Foundation Models on the phone | Same model, same pass |
| Training data | A fixed corpus: 1,000 episodes from 399 shows, each with two reviews and an adjudicated ad annotation. No new labels allowed | 822 episodes labeled for this model by Gemma 4 31B (eight samples plus greedy, voted), plus 156 more on GPU |
| Cost of labels | Already paid for; nothing new | About $23 on TPU, about $10 on GPU |
| Framework and hardware | PyTorch, CUDA BF16, one A40 at $0.49/h | JAX on one v6e-1 at $2.70/h; the same code on an H100 |
| Training campaign | 5 runs (one ablation, two learning rates, three seeds), 2,048-token windows: 6.5 h, about $3 | 15-run sweep, 4K windows: 6.2 h, about $20 |
| Throughput measured | 0.068 s per window at batch 16, 26 GB peak | 0.53 s per step at batch 4 (4K windows) |
| Selection | Its safety gate failed for every run, including the text-only ablation; I overrode it on the record and moved the gates later | The winner chosen on the selection role; no gate override |
| Core ML size | 575 MB FP32, then 292 MB FP16 | About 540 MB FP16; int8 (about 270 MB) is deferred |
| Where it runs on the phone | GPU in the foreground; **Neural Engine** in the background (847 of 857 ops placed there). FP16 matched FP32 on 199 development episodes | GPU in the foreground (FP16 needed the 1/64 rescale); CPU in the background. The Neural Engine drifts (agreement 0.960) |
| Ads on human32 | Recall 0.905; content wrongly skipped 0.27%; false skips 0.29/h; start p95 19.3 s; end p95 12.7 s; complete breaks 7.3% | Recall 0.912; 0.21%; 0.24/h; start p95 4.6 s; end p95 1.6 s; complete breaks 0% |

**Training experience.**
- *ModernBERT.* The model was small and the GPU cheap, so the money was
  trivial. The time went to planning and process:
  - a Colab plan, then a four-phase pod plan with a checklist;
  - network volumes not offered where A40s were, so state lived on the pod's
    disk;
  - about 5 CPU minutes per run of corpus checks before the GPU started.
- *Structure model.* The model was bigger, and the labels had to be made first
  on a 31B LLM. That is where the TPU capacity and vLLM friction came in. The
  JAX training itself was the smoothest part of both projects.

**Integration experience.**
- *ModernBERT.*
  - Installing the 598 MB model crashed on memory. File hashing kept every
    1 MB chunk alive until the task ended, reaching 5.27 GB. With an
    autorelease pool per chunk it peaked at 54 MB.
  - Detection "seemed to stop", because install, check and compile ran with no
    progress shown.
  - The GPU in the foreground took a window from 0.95 s to 0.25 s on a Mac.
  - The Neural Engine compile took 72 s or more on a Mac, so it ran once,
    away from detection.
- *Structure model.* The problems were numerical and device-specific instead:
  - FP16 overflow in Gemma's residual stream;
  - Neural Engine drift;
  - the Objective-C GPU exception on an iPhone 18 Pro;
  - the leading-space train/serve skew.
- *In both cases*, real-iPhone timing was the gap every review named. It was
  never measured for ModernBERT, and is still owed for the structure model.

**Using it.**
- ModernBERT found ads; chapters came from another model, so the two could
  disagree.
- The structure model gives one outline, with ads, intros and topics as
  chapters. It is more accurate at the edges of ads: start p95 4.6 s against
  19.3 s, end p95 1.6 s against 12.7 s. That is what a listener notices when a
  skip lands mid-sentence.
- What it gave up: complete ad breaks (7.3% → 0%), and the Neural Engine in
  the background.

**How to frame it.**
- The September route was "fixed human-reviewed data, a small encoder, a cheap
  GPU".
- The December route was "generate richer labels with a large model, then
  distil into a small one".
- The second route cost more than ten times as much in TPU compute (about
  $43 against about $3), plus $12 for the GPU comparison. In return it did a harder task and got better ad edges, with the
  same grading rules.
- Most of that extra spend was LLM inference, which is exactly the workload
  Cloud TPU and vLLM target.

**Dig in:**
- [archive/AD-MODEL-NEXT.md](../plans/archive/AD-MODEL-NEXT.md): the shipped
  ModernBERT, its human32 grade and FP16 on the Neural Engine.
- [archive/AD-DETECTION-MODERNBERT-POD-3-TRAIN.md](../plans/archive/AD-DETECTION-MODERNBERT-POD-3-TRAIN.md):
  why A40, with cost estimates. See also POD-1, 2 and 4, the checklist,
  [the RunPod handoff](../plans/archive/AD-DETECTION-MODERNBERT-RUNPOD.md)
  and [the Colab plan](../plans/archive/AD-DETECTION-MODERNBERT-COLAB.md).
- [training-spec.md](training-spec.md): the data boundary and grading rules
  both models share.
- Run records:
  - `ad-detection-model/results/timing-v1/runpod-benchmark.json`: A40 trials
    and projected cost;
  - `campaign-console.log`: Sept 25, 21:53 to Sept 26, 04:22 UTC;
  - `stage-a-override.json`: the gate override and its reason;
  - `ad-detection-model/results/timing-v1-final/fp16-export.json` and
    `fp16-development-comparison.json`.
- Commits:
  - `56c65cf`: the memory crash at install;
  - `bb1b3b5`: GPU in the foreground and the progress fix;
  - `7371c47`: FP16 on the Neural Engine;
  - `a0cbaa4`: ModernBERT in every build, with gates set at its grade.
- Code: the git tag `archive/modernbert-and-fm-chapters`.

## Questions and short answers

- **"Why TPU for this?"**
  - Google's stack end to end (Gemma 4, vLLM TPU, JAX, T5Gemma 2) was the
    point, plus a $100 budget.
  - The training sweep cost about $20.
- **"Would you use TPUs again?"**
  - For JAX training, yes: cheaper per step, identical results.
  - For serving a new model at long context, only on a current image, after
    checking the first answers. I'd also keep a GPU fallback for capacity.
- **"What would you tell the TPU team?"** The asks in §3 and §6:
  - fresh image tags;
  - validated long-context kernels;
  - a support matrix that resolves;
  - capacity you can see before you queue;
  - startup scripts you can rerun;
  - cleanup that can't leave duplicates.
- **"How do you know GPU and TPU labels are comparable?"**
  - 10 episodes were labeled on both: boundary F1 0.95, type agreement
    97.9%.
  - Within-platform sample agreement was 0.86 on GPU and 0.91 on TPU.
- **"Was the big-model labeling worth it, compared with your old model?"**
  - ModernBERT trained for about $3 on an A40, but it only found ads, from a
    fixed corpus.
  - Labeling with Gemma 4 cost about $33. It made chapter labels that didn't
    exist, and the distilled model places ad edges 4–8× more precisely.
  - The extra cost was inference, not training.
- **"What's still unproven?"**
  - The int16 explanation is the most likely cause but was not rerun.
  - The iPhone 15 Pro Max timing, memory and heat run is still owed.
  - Complete ad breaks fail.
  - The 2,048-token answer cap cost 6 long episodes.

## What I'd do next

- Fold the 156 GPU labels into `structure-corpus-v2` and retrain with 1
  epoch at a lower learning rate. The long episodes matter most, because the
  current labels skew short.
- Rerun the six unlabeled episodes with a 4,096-token answer cap.
- Confirm the v6e cause: a current `vllm/vllm-tpu` image, or `--max-model-len
  32768` on the old one, on five failing prompts. Then file the
  reproduction.
- The iPhone 15 Pro Max device run.

## Reference index

| Topic | File |
| --- | --- |
| Plan and rationale | [EPISODE-STRUCTURE-MODEL.md](../plans/archive/EPISODE-STRUCTURE-MODEL.md) |
| Training plan | [STRUCTURE-MODEL-FROM-822.md](../plans/archive/STRUCTURE-MODEL-FROM-822.md) |
| App integration and status | [STRUCTURE-MODEL-APP.md](../plans/STRUCTURE-MODEL-APP.md) |
| RunPod plan | [STRUCTURE-MODEL-RUNPOD.md](../plans/archive/STRUCTURE-MODEL-RUNPOD.md) |
| Labeling run (TPU) | [2026-12-05-structure-labeling-run.md](2026-12-05-structure-labeling-run.md) |
| Training, evaluation, Core ML, vLLM problems | [2026-12-06-structure-model-first-run.md](2026-12-06-structure-model-first-run.md) |
| TPU against GPU | [2026-12-07-runpod-comparison.md](2026-12-07-runpod-comparison.md) |
| Grading rules | [training-spec.md](training-spec.md) |
| Previous model (ModernBERT on a RunPod A40, September) | [archive/AD-MODEL-NEXT.md](../plans/archive/AD-MODEL-NEXT.md), [archive/AD-DETECTION-MODERNBERT-POD-3-TRAIN.md](../plans/archive/AD-DETECTION-MODERNBERT-POD-3-TRAIN.md), `ad-detection-model/results/timing-v1*/` |
| Labeling code | `ad-detection-model/structure_labels/` (`prepare`, `serve_client`, `vote`, `collect`, `session`, `vm_job.sh`) |
| Model code | `ad-detection-model/structure_model/` (`t5gemma2`, `prune`, `train`, `sweep`, `torch_mirror`, `export_spike`, `swift_grade`) |
| App runtime | `app/ListenArc/Sources/StructureModel/` |
| Run data (local) | `ad-detection-model/runs/structure/` (labeling), `runs/structure-model/` (training, evaluation, RunPod) |
| Upstream: the int16 bug | [issue #2755](https://github.com/vllm-project/tpu-inference/issues/2755), [PR #2756](https://github.com/vllm-project/tpu-inference/pull/2756) |
| Upstream: Gemma 4 status on TPU | [tpu-inference releases](https://github.com/vllm-project/tpu-inference/releases) |
| Upstream: how vLLM TPU picks a model path | [vLLM TPU blog](https://vllm.ai/blog/2025-10-16-vllm-tpu) |
| Outside study: Gemma 4 31B on TPU against GPU | [arXiv 2605.25645](https://arxiv.org/html/2605.25645v3) (v6e-8, `vllm/vllm-tpu:gemma4`, FP8 KV, contexts only up to 16K) |
