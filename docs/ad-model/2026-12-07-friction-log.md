# Friction log: Gemma 4 on Cloud TPU, a JAX fine-tune, and an iPhone

| | |
| --- | --- |
| Logger | Matt Carroll |
| Dates | December 4–7, 2026 |
| Platform | MacBook with the gcloud CLI; Cloud TPU v5p-8, v6e-1, v6e-4 and v6e-8; Python 3.12; iPhone 18 Pro |
| Products | Cloud TPU (queued resources, spot, Flex-start), vLLM TPU (`vllm/vllm-tpu:gemma4`, vLLM 0.17.2, tpu-inference), Gemma 4 31B-it, T5Gemma 2 270M-270M, JAX 0.12.1, Cloud Storage. For the last mile: Core ML. For comparison: RunPod H100 and H200 |
| Budget | $100 of TPU time and a long weekend |

## Scenario

Label about 1,000 podcast episodes with Gemma 4 on Cloud TPU. Then fine-tune a
small Gemma model on those labels in JAX and run it on my iPhone.

The app is ListenArc, my podcast player. The small model splits an episode
into chapters, gives each one a type (ad, intro, content and so on) and a
title.

**Key:** 🟢 delightful · 🟡 frustrating · 🟠 serious, cost real time or money ·
🔴 I would have quit here if I didn't need this working

## Summary

**Highs**
- 🟢 Gemma 4 31B labels were good. On short prompts, 721 requests on a v6e-8
  gave one failure, and the eight samples per episode agreed on 88% of chapter
  boundaries.
- 🟢 JAX on a TPU VM was the easiest part of the weekend. A pinned `libtpu`,
  about 85 seconds to compile, then 0.53 s per step on one v6e-1. Each training
  run cost about $1.30.
- 🟢 The same JAX code ran on an H100 with one changed requirements file. The
  final losses were 0.498 on TPU and 0.501 on GPU.

**Lows**
- 🔴 Getting a TPU and keeping it burned the better part of a day. It took
  far more effort than renting a GPU on RunPod. This is the main point of
  this log, so it has [its own section](#the-biggest-problem-getting-and-holding-a-tpu).
- 🟠 On v6e, every prompt over about 31K tokens came back as fluent prose. I
  asked for JSON. No error, no warning. 139 episodes and about $9 went to it. It
  matches a kernel bug that was fixed in June 2026, but the image named after
  Gemma 4 still had it.
- 🟠 T5Gemma 2 has no JAX checkpoint or JAX model code. I had to port the model
  from the Hugging Face source to train it in JAX.
- 🟡 Getting vLLM TPU to serve took five fixes, at 11–13 minutes per try
  before the server answered.

**Top asks** are in [What I'd change](#what-id-change) at the end.

## The biggest problem: getting and holding a TPU

The worst part of the weekend was getting a TPU and keeping it. It burned the
better part of a day. On Monday I did the GPU half of my comparison on
RunPod, and the difference was stark.

**On RunPod** the console shows what's in stock for each GPU. H100 SXM was
listed as high stock and H200 as medium. I picked one, and since it was
available, it was mine until I deleted it. My H100 pod accepted SSH 42
seconds after I asked for it, and the 2× H200 pod 15 seconds after. If what I
want isn't there, I can take something else or wait for it. Either way I
know where I stand.

**On Cloud TPU** I couldn't see any of that. Here's what I had to do:

- **Choose blind.** There are slice types (v5p-8, v6e-1, v6e-4, v6e-8), each
  with its own runtime version and memory. There are provisioning modes (spot,
  Flex-start, on-demand), and none of them is offered in every zone.
  Flex-start v5p is only in us-east5-a.
- **Queue a pile of requests.** I couldn't tell which zone would come
  through, so my script queued up to a dozen requests across seven zones. Five
  zones refused v5p-8 or v6e-8 outright. The rest just sat there.
- **Delete the extras.** When more than one request was filled, I had to
  delete the extras. A delete sent while a request was still provisioning
  sometimes didn't take, and that TPU went ACTIVE and billed anyway. It
  happened three times. I ended up writing code that resends deletes every
  minute, plus an overnight guard script to catch strays in any zone.
- **Settle for spot.** Most of the time I couldn't get an on-demand TPU at
  all. My queue asked for on-demand v6e-4 in three zones alongside the spot
  requests, and spot was what came through. For the labeling run, spot was
  the only way to get a machine. The one on-demand TPU I got all weekend was a
  single v6e-1 for training.
- **Get preempted, over and over.** This was the most annoying part. Spot
  meant any TPU I did get could be taken back mid-run, and they were:
  - a v5p-8 after about 50 minutes;
  - another v5p-8 within a minute;
  - a v6e-8 after two minutes;
  - a v6e-1 three times in the first hour of training.

  Every preemption meant requeueing and waiting for capacity again. Then came
  another 11–13 minutes of startup before vLLM was serving, or about 3.5
  minutes before training restarted. I had to build resume logic just so a
  preemption wouldn't throw away finished work.
- **Wait with no signal.** v5p was gone for five hours on Saturday in all
  three zones I tried, for spot and Flex-start alike. Nothing told me whether
  it was coming back.
- **Start over after every error.** A TPU VM reads its startup script once,
  so a bug in it went out with every queued request. My VMs also deleted
  themselves on any error, because I didn't want an idle TPU billing
  overnight. So an error meant the machine was gone, and the next one took
  11–13 minutes before vLLM answered again.

None of these is hard on its own. Together they made the TPU side a fight
with the scheduler. RunPod felt like renting a computer: here's what we have,
grab it or wait.

## The log

### Friday: getting Gemma 4 to serve on a TPU

I wanted Gemma 4 31B behind an OpenAI-style endpoint on a TPU VM, with a
script on my Mac that creates the VM, waits for it, sends the work and
cleans up. The image tag `vllm/vllm-tpu:gemma4` looked like exactly what I
needed.

I used queued resources so I could ask several zones at once, spot to keep
it cheap, and a startup script to pull the image and start the server:

```sh
gcloud compute tpus queued-resources create $QR --zone=$ZONE \
  --node-id=$QR --accelerator-type=v5p-8 \
  --runtime-version=v2-alpha-tpuv5 --spot --async
```

- 🟡 The server never started. The image's entrypoint wants `vllm serve
  <model>`, and my script passed only the flags. Fine, my mistake, but the
  real cost came next.
- 🟡 A TPU VM reads its startup script once, when it's created. Every request
  already in the queue carried the broken script, including two that had just
  won capacity. I had to cancel them and start over. Each new try is another
  11–13 minutes of image pull, weight download and compilation before I learn
  anything.
- 🟡 My startup probe asked for two greedy answers (`n=2` at temperature 0).
  vLLM refuses that with "n must be 1 when using greedy sampling". Clear
  message. But my VM was set to delete itself on any failure, so it took the
  11 minutes of startup with it. I changed it to stay up on failure and made
  the labeling step a separate script I could fix and rerun over SSH. That
  should have been the design from the start, and nothing in the getting-started
  path pushed me toward it.
- 🟡 I turned on JSON-schema decoding (`response_format: json_schema`, the
  xgrammar backend). On v5p it produced garbage: repeated `ttitle` and `"",""`
  fragments up to the token cap, with "Failed to advance FSM" in the server
  log. About 25 minutes of spot time went to that. I turned schema decoding
  off and asked for plain JSON, then validated it and retried once. That worked
  fine. I haven't filed this one yet.
- 🟡 I had to boot each TPU shape to find out how much KV cache Gemma 4 31B
  leaves:

  | Slice | KV cache after the weights |
  | --- | --- |
  | v6e-4 | 60,672 tokens |
  | v6e-8 | 176,768 tokens |
  | v5p-8 | 337,152 tokens |

  My longest prompts are about 100K tokens. A v6e-4 could run barely one long
  request at a time, which made it about 5× slower than a v5p-8 for this job. A
  table like this in the docs would have saved me several boot cycles.
- 🟡 Some startup log lines sent me the wrong way later:
  - "Model architectures ['Gemma4ForConditionalGeneration'] not registered
    in tpu-inference. Falling back to vLLM-native Pytorch definition". To me,
    "falling back" reads like a degraded mode. It's the normal path for most
    models, through torchax.
  - vLLM asked for Triton attention because Gemma 4 has two head sizes (256 and
    512). TPU has no Triton, so it quietly used the TPU kernel.
  - On v6e only, it picked an FP8 (`fp8_e5m2`) KV cache on its own. On v5p it
    used BF16. I only noticed this when I diffed the logs on Monday.

The final command that worked:

```sh
vllm serve google/gemma-4-31B-it --tensor-parallel-size $N \
  --max-model-len $LEN --enable-prefix-caching \
  --limit-mm-per-prompt '{"image": 0, "audio": 0}'
```

- 🟢 The pilot on a v5p-8 went well once it was up. 177 requests, prompts up to
  42.6K tokens, no failures, about $2.

### Saturday: the full run

992 episodes to label, eight samples each plus a greedy answer.

- 🟡 Spot preemptions. The v5p-8 in us-central1-a lasted about 50 minutes, long
  enough for 88 episodes. One in europe-west4-b was taken back within a minute
  of starting. The first v6e-8 in us-east1-d lasted about two minutes.
- 🔴 Then v5p was gone for five hours, in us-east5-a, us-central1-a and
  europe-west4-b. Spot and Flex-start were both unavailable. Flex-start for v5p
  is only offered in us-east5-a. Other zones refused v5p-8 or v6e-8 outright:
  us-east5-b, us-east5-c, us-east1-d, us-south1-a and us-east4-a. I had no way
  to see any of this before queuing. I found out by waiting.
- 🟢 v6e-8 spot was easy to get. Two to four zones started setting one up
  within 4–9 minutes.
- 🟡 Queued resources count against quota in every state, including `FAILED`.
  They cost nothing, but I had to delete them to free the quota.
- 🔴 Sometimes a delete sent to a request that was still provisioning was
  dropped. The TPU went ACTIVE and started billing anyway. It happened once in
  us-central1-b and twice more during the retry. I ended up writing code that
  resends the delete every minute until the request is really gone.
- 🟠 The prose answers. A v6e-4 in europe-west4-a took 155 of the longer
  prompts, and 137 came back as prose. One started "This episode features
  astronomer Chris Lintott…". I asked for JSON. Every sample and every greedy
  retry for those episodes was prose. vLLM logged nothing wrong.

  At first I blamed v5p, because its results came in first. When I split the
  results by VM, the pattern was clear:

  | VM | Prompt tokens | Failed |
  | --- | --- | --- |
  | v5p-8 pilot, context 73,728 | 900–42.6K | 0 of 177 |
  | v5p-8 full, context 73,728 | 44.7K–68.3K | 1 of 88 |
  | v6e-4, context 57,344 | 30.1K–45.2K | 137 of 155 |
  | v6e-8, context 57,344 | 0.9K–30.5K | 1 of 721 |
  | v6e-8 retry, context 73,728 | 31.1K–55.6K | 139 of 139 |

  Every v6e prompt above 31,130 tokens failed and every one up to 31,046
  passed. v5p was fine up to 68K. The retry on a v6e-8 cost about $4 and
  produced nothing usable. I should have checked the first ten answers before
  letting it run. I've added that check.

- 🟡 Cleanup became a project of its own.
  - My cleanup crashed on `FAILED` request records.
  - It only looked in my default zones, so a request in us-south1-c was never
    deleted.
  - `gcloud … --format=value(name)` printed only the base name. My first fix
    assumed the full path, so the retry's cleanup crashed with an `IndexError`.
  - A `SIGINT` to my session at 23:34 didn't stop the VM before it finished at
    00:07.

  In the end, an overnight guard script with a hard stop at 04:00 deleted
  duplicate TPUs, archived and deleted the bucket, and checked the project
  was empty. The Mac had to stay awake with the lid open the whole time.

Labeling came to about $23 for 822 voted episodes. 139 episodes were lost to
the prose answers, and 28 had prompts too long for any TPU context I could
fit.

### Sunday: fine-tuning T5Gemma 2 in JAX

T5Gemma 2 270M-270M fits what I need: a bidirectional encoder to label every
word, a decoder to write titles, and it's small enough for a phone.

- 🟠 There's no JAX checkpoint and no JAX model code for it. Gemma has Flax
  checkpoints on Kaggle and the `gemma` JAX library. T5Gemma 2 ships only as
  PyTorch safetensors for Hugging Face Transformers. My options were PyTorch on
  TPU or porting the model. I ported it.

  The port is about 250 lines. It loads the safetensors directly, keyed by the
  PyTorch parameter names. I had to match a lot of details:
  - norms before and after attention and the MLP;
  - query and key norms;
  - grouped-query attention;
  - layers that alternate between sliding-window and full attention, each with
    its own RoPE settings;
  - the encoder's two-sided sliding window;
  - the decoder's merged self- and cross-attention in one softmax;
  - a tied output layer and a logit softcap of 30.

  A parity test against Hugging Face on a tiny random model matched to 2e-5.

- 🟡 Then I loaded the real weights, and the encoder outputs were off by orders
  of magnitude. Two details only show up in the released checkpoint:
  - the full-attention layers scale RoPE positions by a factor of 8;
  - the embedding scale is rounded to BF16.

  Both are in the Hugging Face code and its config. After fixing them, the encoder outputs (magnitudes around
  333) were within 0.02 and the logits within 1e-4.

- 🟢 Training on TPU was smooth. Three and a half minutes from VM boot to the
  first training command, a pinned `libtpu`, and about 85 seconds for the first
  steps including XLA compilation.
- 🟡 Spot v6e-1 was preempted three times in the first hour of the sweep. I
  moved to on-demand at $2.70/h, which never stopped. Fifteen runs took 6.2
  hours and about $20.
- 🟡 I stopped the sweep over SSH to lower the learning-rate grid. `pkill -f
  structure_model.sweep` matched its own SSH command line and killed my
  session. The bracket trick (`structure_model[.]sweep`) fixed it. This one's
  plain Linux, so no ask here.
- 🟡 My cleanup copies the bucket home and checks every hash before deleting
  anything. It refused to delete, because large uploads like `base.tar` become
  composite objects with a CRC32C and no MD5. `gcloud storage hash --skip-md5`
  fixed the check. The behavior is documented, but I only found that out after
  it bit me.

### Sunday night: getting it onto the phone

This part is Apple's stack, but the path from JAX to the phone matters for
anyone fine-tuning Gemma for a device.

- 🟡 JAX has no route to Core ML. I wrote the model a third time, as a PyTorch
  mirror for `coremltools`, and checked it against the JAX weights. I didn't
  try LiteRT.
- 🟡 Gemma's residual stream peaks around 101K, above FP16's maximum of 65,504.
  The mirror rescales it by 1/64. With that, FP16 on the GPU agreed with float32
  on 99.8% of chapter types, at 554 ms per 4K window on a Mac.
- 🟡 On the Neural Engine, agreement dropped to 96%. With Core ML's "all units"
  setting it dropped to 57%. GPU only.
- 🟡 On my iPhone 18 Pro the TestFlight build crashed. Core ML raised an
  Objective-C exception from a GPU prediction, which Swift can't catch, and the
  simulator can't run the GPU path at all. A small Objective-C wrapper now
  catches it and falls back to the CPU.

### Monday: why v6e answered in prose

I reran the long episodes on rented GPUs to compare.
- On 2× H200, vLLM 0.34.0 had a million tokens of KV cache.
- It labeled 172 episodes in 36 minutes with no failures.
- 137 of the 138 prompts in the 31K–56K range that failed on v6e came back as
  valid JSON.

So the prompts were fine. Something on v6e was wrong.

At first I blamed the "Falling back to vLLM-native Pytorch definition" line.
That was wrong:
- v5p logged the same line and worked.
- Both paths use the same attention kernel.
- The tpu-inference v0.28 release notes still list Gemma 4 31B on the torchax
  path.

The match turned out to be in the tpu-inference issue tracker.
[Issue #2755](https://github.com/vllm-project/tpu-inference/issues/2755)
describes ragged paged attention v3 keeping token positions in int16 on v6
and newer when `max_model_len` is over 32,768. Past position 32,767 the
positions wrap negative, the causal and sliding-window masks break, and the
model leans on the end of the prompt.

That fits everything I saw:
- it happens only on v6e;
- Gemma 4 has sliding-window layers;
- my contexts were 57,344 and 73,728;
- my instructions are at the start of the prompt and the transcript fills the
  end, so the model ignored the instructions and summarized the transcript;
- there's no error.

[PR #2756](https://github.com/vllm-project/tpu-inference/pull/2756) fixed it
on June 12, 2026. The `gemma4` tag is vLLM 0.17.2 from Gemma 4's launch.

- 🟢 The issue was well written. It named the conditions, measured the effect on
  Gemma 3 and Gemma 4, and linked the fix.
- 🟠 I pinned an image tag named after the model I was serving, and it froze me
  on launch-day bugs. Nothing told me a newer image existed or that this one had
  a known correctness bug.

Two caveats. I haven't rerun the v6e prompts on a current image, so this is
the most likely cause and still unconfirmed. And my cutoff was about 1.6K
tokens below 32,768, which I can't explain yet.

For reference, the same JAX training run on an H100 was 1.25× faster per step.
The v6e-1 was 23% cheaper per step. A RunPod pod accepted SSH 42 seconds after
I asked for it. The whole GPU comparison cost $12.47.

## What I'd change

Nothing here is filed upstream yet. That's my next step, and I'll add the
links to this table.

| Area | Ask | Why |
| --- | --- | --- |
| **Cloud TPU capacity (top ask)** | Show what's available by slice, zone and provisioning mode before I ask, the way RunPod shows stock. Let me request a slice in any zone, get exactly one, and keep it until I let it go | Getting and holding a TPU burned the better part of a day. RunPod gave me a GPU in under a minute |
| vLLM TPU images | Retire or move model-named tags like `gemma4`, or log a warning when the image is behind a known correctness fix | The tag I used was six months behind a fix for a silent bug |
| tpu-inference | Add an output-quality check past 32K tokens on each TPU generation, compared against GPU output | The int16 bug produced plausible text with no error |
| vLLM TPU logs | Say plainly when the torchax path is the normal one, and log the KV cache dtype and attention backend in one line at startup | "Falling back" sent me the wrong way while debugging |
| vLLM TPU structured output | Look at JSON-schema decoding on v5p ("Failed to advance FSM", garbage output) | I had to turn it off and validate by hand |
| Cloud TPU docs | A table of KV cache capacity per slice for popular models (Gemma 4 31B at least) | I had to boot each shape to learn whether my prompts fit |
| Queued resources | Make a delete during provisioning reliable, or reject it with an error | Three duplicate TPUs billed before I caught them |
| Flex-start | Offer v5p Flex-start in more than one zone | I waited five hours on Saturday |
| TPU VM workflow | A documented pattern for an SSH-first or re-runnable startup, so a bad script doesn't poison every queued request | Each mistake cost 11–13 minutes per try |
| Gemma / T5Gemma 2 | Publish JAX checkpoints and model code in the `gemma` library and on Kaggle, like Gemma | I had to port it, and two checkpoint details only showed up with the real weights |
| Gemma on device | A documented path from a JAX fine-tune to an iPhone, including the FP16 range problem | I wrote the model three times to get it there |

## Where the details are

Every run's data and logs are in the repo or on my Mac.
- [The labeling run](2026-12-05-structure-labeling-run.md)
- [Training, evaluation and Core ML](2026-12-06-structure-model-first-run.md)
- [TPU against GPU, and the v6e diagnosis](2026-12-07-runpod-comparison.md)
- [The whole project in one page, with its numbers](2026-12-07-tpu-to-iphone-summary.md)
- Code:
  - TPU sessions: `ad-detection-model/structure_labels/session.py`;
  - VM startup: `ad-detection-model/structure_labels/vm_job.sh`;
  - the JAX port: `ad-detection-model/structure_model/t5gemma2.py`;
  - the Core ML mirror: `ad-detection-model/structure_model/torch_mirror.py`.
