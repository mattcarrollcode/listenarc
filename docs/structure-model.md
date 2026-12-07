# The episode-structure model

ListenArc splits every episode into typed, titled chapters that cover it from
the first word to the last. An ad is one of the seven chapter types, so ad
skipping is "skip chapters of these types". One on-device model does all of
it: it reads the transcript and returns, for every word, a chapter type and the
chance that a chapter starts there, and writes a short title for each chapter.

This document covers how the model and the app fit together and why each
piece is the way it is. The run reports have the full numbers:
[labeling](ad-model/2026-12-05-structure-labeling-run.md),
[training and evaluation](ad-model/2026-12-06-structure-model-first-run.md),
[TPU against GPU](ad-model/2026-12-07-runpod-comparison.md).

## The pipeline

```
audio ─▶ SpeechTranscriber (on device): words with start times
       ─▶ Gemma tokenizer (Swift), pruned ids, 5 timing features per word
       ─▶ 4,096-token windows, 1,024 overlap
       ─▶ encode (Core ML, FP16)
             ├─ type probabilities (7) per word ─┐
             └─ start probability per word ──────┤
                                                 ├─▶ ad decoder (semi-Markov) ─▶ ad spans
                                                 └─▶ chapter decoder ─▶ chapters
       ─▶ decode_title (Core ML), once per chapter ─▶ titled chapters
       ─▶ player skips the chapter rows whose type the listener chose
```

Each word takes its evidence from the window where it sits most centrally.
Results are checkpointed after every window, so background work can stop and
resume. Results also record the model, config and tokenizer identity, so a new
model never silently rewrites old analyses.

## Framing the task

**Tag words, generate only titles.** Chapter boundaries and types are a
sequence-labeling problem: every word gets a type, and a few words are
starts. Framed that way, the output covers the whole episode by construction.
It can't invent a timestamp, and it's deterministic. The only generative part
is the title, a few tokens conditioned on the chapter's type and its own text.

**Ads are a chapter type.** One model gives one consistent outline, so an ad
break and the chapters around it never disagree. The ad edges also improved
over the previous ad-only model (below), probably because the model now learns
what the content around an ad looks like.

**Timing is an input.** Intros sit at the start, outros at the end, and ads
cluster at predictable points. Each word gets five log-scaled features: time
elapsed, episode runtime, relative position, time remaining, and whether timing
is available. They're projected into the encoder's embedding space. The
projection starts at zero, so at step 0 the encoder is exactly the pretrained
one. The previous ad model used the same five features, so the Swift side
already existed.

**English only.** That's a product decision. Non-English episodes keep
publisher and embedded chapters, and get no ad detection.

## The base model: T5Gemma 2 270M-270M

T5Gemma 2 adapts Gemma 3 into an encoder-decoder. The encoder reads the window
in both directions, which tagging needs: whether a word starts a new topic
depends on what follows it. The decoder writes titles from the encoder's
states. At 270M-270M it's the smallest size, and the only open Google model
that does both jobs at a size a phone can run.

The alternatives:
- *A decoder-only Gemma.* Each word would see only the past.
- *An encoder-only model* (the previous ad model was ModernBERT). There's
  nothing to write titles with.
- *A larger T5Gemma 2.* It doesn't fit the phone's memory and time budget.

| | Encoder | Decoder |
| --- | --- | --- |
| Layers | 18 | 18 |
| Hidden size, MLP | 640, 2,048 (gated) | same |
| Attention | 4 query heads, 1 key/value head, head dim 256 | same, self- and cross-attention merged into one softmax |
| Pattern | sliding window of 512, every sixth layer global | same |

**What I changed:**
- **Dropped the vision tower.**
- **Pruned the vocabulary from 262,144 tokens to 37,888.** That's the 37,784
  tokens the corpus uses, padded to a multiple of 128. The tied embedding table
  falls from 168M parameters to 24M (48 MB in FP16), and the model from about
  370M text parameters to about 224M. The tokenizer still emits Gemma's ids, and
  a lookup table maps them to the pruned ones.
- **Added three heads:**
  - the zero-initialized timing projection;
  - a 7-way type head;
  - a start head whose bias begins at −6, near the base rate of chapter starts.

No JAX weights are published for T5Gemma 2, so the model is written in JAX in
[`t5gemma2.py`](../ad-detection-model/structure_model/t5gemma2.py). It loads
the PyTorch safetensors directly and is tested for parity with Hugging Face.
Two details showed up only with the real checkpoint:
- linear RoPE scaling of 8 on the global layers;
- an embedding scale rounded to BF16.

## Labels

**What existed.** 1,000 English episodes from 399 shows, transcribed by
SpeechTranscriber, each with an adjudicated ad annotation. There were no
chapters, and I had about an hour to give to labeling. Gemma 4 31B (Apache-2.0,
so its output can train a shipped model) labeled the chapters on Cloud TPU with
vLLM.

**The prompt.**
- The transcript is numbered by sentence, with `[mm:ss]` times.
- The corpus's ads are locked blocks the model must segment around, so the
  human ad labels stay exact.
- It ends with the type definitions.

**Choosing the prompt.** Three variants each labeled the same 59 pilot
episodes with four samples:

| Variant | Review boundary F1 | Review type agreement | Publisher chapters F1 |
| --- | --- | --- | --- |
| Definitions plus worked examples | **0.883** | 0.986 | **0.51** |
| Terse definitions | 0.874 | 0.867 | 0.46 |
| "Think about where the topic changes" | 0.805 | **0.990** | 0.48 |

The review columns come from my quick pass over 10 episodes. The publisher
column compares against chapters that publishers ship in their own feeds. The
worked-examples variant won and labeled everything.

**Sampling and voting.**
- Each episode got eight samples at temperature 0.7 and a greedy answer.
- A validator checks every answer, and a failure gets one retry with the error
  appended. The validator requires:
  - full coverage with no overlaps;
  - locked ads intact;
  - a title on every content chapter;
  - content chapters at least 45 s long, and other chapters at least 5 s;
  - at most 25 chapters per hour.
- A start survives when at least 5 of 8 samples put one within a sentence of
  it.
- Each chapter's type is the time-weighted majority of the samples.
- Its title is the medoid of the sampled titles (by word overlap).
- Every start keeps its vote fraction.

Self-consistency stands in for human correction. The vote fraction carries the
labeler's uncertainty into training as a soft target, so a boundary the samples
disagreed on teaches less.

**What came out.** 822 episodes with voted chapters, at 88% boundary agreement
between samples. 167 more have ads only: 139 hit a vLLM TPU bug on long
prompts, and 28 didn't fit the context. They still train the ad side (below).

**What I left out:**
- *Fine-tuning the labeler.* Without corrections it could only learn its own
  majority vote.
- *A second pass on low-agreement episodes.* Vote weighting already discounts
  them.

## Training

**Data and roles.**
- Episodes keep the corpus's fixed 800/100/100 split:
  - *train* fits the weights;
  - *selection* picks runs;
  - *calibration* fits thresholds and the ad decoder.
- 19 episodes with checked chapters are held out of training entirely: 10 I
  reviewed and 9 with publisher chapters.
- human32, 32 hand-labeled episodes, is graded once per frozen candidate and
  never used to fit, select or calibrate anything.

**Windows.** 4,096 tokens. Each word is supervised once, on its first subword.

**Loss.** Three parts:
- **Type:** 7-way cross-entropy per word. Ad-only episodes know a word is "not
  an ad" without knowing its type, so those words train −log P(not ad), the
  log-sum of the six non-ad types. That way the long ad-only episodes still
  teach ads without made-up chapter types.
- **Start:** binary cross-entropy against the vote fraction, with positives
  weighted 20×, since starts are about 0.2% of words.
- **Title:** teacher-forced cross-entropy, weight 0.3.
  - The decoder reads `<type>:` and then writes the title.
  - Its cross-attention is masked to the chapter's own words in the window.

**Optimizer.**
- AdamW with weight decay 0.01, gradient clipping at 1.0, and 100 warmup steps
  into a cosine decay.
- Batch 4, float32 weights, saved as BF16.
- Each layer is recomputed in the backward pass so 4K attention fits one
  v6e-1's 32 GB.

**Proof first.** On the Mac's CPU with a tiny config:
- one batch must overfit (loss 4.94 to 0.005);
- real labels must beat shuffled ones on selection.

**The sweep.** 15 runs on one v6e-1, 6.2 hours, about $20.
- **Learning rate:** lower kept winning. 2e-6 was best and sits at the edge of
  the grid.
- **Windows:** 4K beat 2K by more than the spread of three seeds (0.498–0.503
  selection loss). The gain was in the type and title losses.
- **Loss weights** barely mattered (0.513–0.521).
- **Epochs:** four overfit. Even the winner's selection loss bottomed out at
  about 1.3 of its 2 epochs.

The same run on an H100 reached 0.501, so the result doesn't depend on the
hardware.

## Decoding

**Ads.**
- A semi-Markov decoder turns the per-word ad evidence into spans. It scores
  whole segments:
  - the ad logits inside the segment;
  - the start logit at its first word and the next word's start logit at its
    end;
  - a log-normal duration prior fit on 5,008 corpus ads (median about 34 s).
- Per-word thresholding would leave ragged, flickering spans. Ads have
  characteristic lengths, and the prior uses that.
- Its settings were chosen on the selection role. The temperature and
  threshold were calibrated on the calibration role.

**Chapters.**
- A chapter starts at a word whose start probability is at least 0.8 and is the
  highest within 30 s.
- Its type is the argmax of the mean type probability over its words.
- The threshold was chosen on calibration (boundary F1 0.718 at 0.8).
- The app then merges back-to-back non-content chapters of the same type. It
  keeps content chapters at least 4 minutes long, or a twelfth of the episode
  if that's longer. It shows consecutive ads as one break named by their
  sponsors.

**Titles.**
- Greedy decoding, up to 24 tokens.
- Each title uses the window where its chapter starts most centrally.
- There's no KV cache: each step reruns the decoder. Titles are short, so
  that's cheap, and the Core ML function stays stateless.

## On the iPhone

**The package.** One Core ML package with two functions, `encode` and
`decode_title`, sharing the 48 MB embedding table. About 540 MB in FP16.

**FP16 range.** Gemma's residual stream peaks around 101,000, above FP16's
maximum of 65,504, and RMSNorm squares it. The Core ML copy of the model
handles this in two ways:
- RMSNorm divides each row by its largest value before squaring;
- the residual stream is carried at 1/64 scale.

Every block reads its input through a norm, so the scale cancels, and in
float32 the outputs are unchanged.

**Compute units.** Measured on a Mac, one 4K window, against float32:

| Units | Time | Type agreement | Used |
| --- | --- | --- | --- |
| CPU and GPU | 554 ms | 0.998 | Foreground |
| CPU only | 1,148 ms | 0.992 | Background, where iOS allows no GPU |
| CPU and Neural Engine | 999 ms | 0.960 | No: drifts in the last six layers |
| All units | 1,907 ms | 0.570 | Never |

An hour of audio is about four windows, so a few seconds on the GPU. If Core ML
throws on the GPU, the app falls back to the CPU.

**Parity.**
- The Swift tokenizer must produce exactly Python's ids.
- The app's own Swift path is graded on human32 against the Python path, and
  matches it: content wrongly skipped 0.208% against 0.205%.
- One train/serve skew got through anyway. The corpus keeps SpeechTranscriber's
  leading space on each word, and the app had trimmed it, so the model saw
  different text and found no ads. The app now restores the space.

## Results

Ads on human32, against the previous ModernBERT model (timing-v1):

| | timing-v1 | Structure model |
| --- | --- | --- |
| Ad time recall | 0.905 | 0.912 |
| Ad time precision | 0.965 | 0.974 |
| Content wrongly skipped | 0.27% | 0.21% |
| False skips per hour | 0.29 | 0.24 |
| Start error, p95 | 19.3 s | 4.6 s |
| End error, p95 | 12.7 s | 1.6 s |
| Complete breaks | 7.3% | 0% |

The structure model's predicted ads end 0.06 s before the label, and a
"complete" break allows no gap. That's an end-rule issue in the decoder.

**Chapters on the 19 held-out episodes:**
- boundary F1 at ±30 s is 0.69;
- time-weighted F1 is 0.97 for content and 0.94 for ads;
- the small types (teaser, housekeeping, promo) are weak, and a single miss
  decides their score.

## What to explore next

- **End rule:** end an ad at the next word's start. Choose it on calibration
  and grade it as a new candidate.
- **Long episodes:** retrain with the 156 long episodes since labeled on GPU.
  The chapter labels skew short (median 0.78 h), and boundary F1 drops past an
  hour.
- **Episode-level context:** each 4K window sees about 20 minutes. Summary
  states passed between windows, or a light second pass over them, could help
  long topics and the episode-shape types.
- **Continued pre-training** on spoken English (YouTube-Commons) before
  fine-tuning. It was planned and skipped for time.
- **Size:** int8 halves the package to about 270 MB for about 1% of type
  decisions. An attention layout the Neural Engine handles would allow
  background inference on it.
- **Label quality:** a LoRA fine-tune of the labeler on a few dozen corrected
  episodes is the biggest remaining lever. The small types need more examples,
  or merging.
- **Serve-time grading:** grade on transcripts made by the app's own
  transcriber as well as on corpus transcripts, to catch skew like the spacing
  bug.
