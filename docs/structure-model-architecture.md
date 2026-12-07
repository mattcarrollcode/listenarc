# Structure model architecture and fine-tuning

The inside of the model that [structure-model.md](structure-model.md)
describes from the app's side: the network, the tensors that go in and out,
the losses, and how it was fine-tuned. The JAX code is in
[the training package](../ad-detection-model/structure_model/).

## Shape of the network

T5Gemma 2 270M-270M, an encoder-decoder adapted from Gemma 3, with the vision
tower removed. I added three small heads.

```
input_ids [B, 4096] ──▶ embed × 25.25 ──┐
time      [B, 4096, 5] ─▶ time_proj ────┴─(+)─▶ encoder, 18 layers ─▶ states [B, 4096, 640]
                                                                          │
                     ┌──────────────────────────┬─────────────────────────┤
                     ▼                          ▼                         ▼
          type_head: logits [B, 4096, 7]   start_head: logit [B, 4096]   decoder, 18 layers
                                                                         (reads "<type>:", writes the title;
                                                                          cross-attention masked to the
                                                                          chapter's tokens)
                                                                          │
                                                                          ▼
                                                                  title logits [B, K, 24, 37,888]
```

| | Value |
| --- | --- |
| Layers | 18 encoder, 18 decoder |
| Hidden size | 640 |
| MLP | GeGLU (tanh GELU), 2,048 wide |
| Attention | 4 query heads, 1 key/value head (grouped-query), head dim 256 |
| Layer pattern | 5 sliding-window layers (window 512), then 1 global, repeated: 3 global layers per stack |
| Position | RoPE: θ = 10,000 on sliding layers; θ = 1,000,000 with linear scaling ×8 on global layers |
| Vocabulary | 37,888 (pruned from 262,144), embeddings tied across encoder, decoder and output |
| Parameters | about 224M: 100M per stack, 24M of embeddings |

Per layer, attention is 1.6M parameters and the MLP 3.9M. Grouped-query
attention with a single key/value head keeps attention small. The MLP is
70% of every layer.

## Inside a layer

Both stacks use Gemma 3's block:

```
h = RMSNorm_pre(x)
q, k, v = Wq h, Wk h, Wv h            # per head
q, k = RMSNorm_q(q), RMSNorm_k(k)     # QK-norm
q, k = RoPE(q), RoPE(k)
x = x + RMSNorm_post(Wo · softmax(q kᵀ / 16 + mask) v)
x = x + RMSNorm_post'(MLP(RMSNorm_pre'(x)))
```

- **Sandwich norms.** RMSNorm before and after each sublayer, with weights
  stored as offsets: the scale is `1 + w`.
- **QK-norm** replaces attention logit softcapping.
- **The attention scale** is `query_pre_attn_scalar^-½` = 1/16.
- **The embedding scale** is √640, rounded to BF16 the way the checkpoint's own
  code does: 25.25, where the exact value is 25.298. Using the exact value puts
  every activation slightly off.

**Encoder attention is bidirectional.** A sliding layer lets each token see
256 tokens on either side. Fifteen sliding layers give a receptive field well
past the 512 window, and the three global layers see the whole 4K window
directly. A token's type and "does a chapter start here" both depend on what
comes after it, which is why a decoder-only model was never in the running.

**Decoder attention is merged.** T5Gemma 2 has no separate cross-attention
block. In each decoder layer:
- the keys and values are the decoder's own causal ones followed by the
  encoder states;
- the encoder states go through the same `Wk`, `Wv` and k-norm, with no RoPE;
- one softmax runs over both.

For titles I mask the encoder part to the chapter's own tokens, so a title can
only read its chapter.

## What I added

| Parameter | Shape | Initialized | Why |
| --- | --- | --- | --- |
| `time_proj` | 640 × 5 | zeros | Adds timing to the token embeddings. Zero means step 0 is exactly the pretrained encoder |
| `type_head` | 7 × 640, bias 7 | N(0, 0.02), bias 0 | Per-token chapter type |
| `start_head` | 1 × 640, bias 1 | N(0, 0.02), bias −6 | Per-token chapter start. sigmoid(−6) ≈ 0.25%, about the rate of starts, so early steps don't spend themselves learning the prior |

**The timing features** are five values per word, each `log1p(seconds) /
log1p(86,400)`:
- elapsed time;
- episode runtime;
- relative position;
- time remaining;
- whether timing is available.

All five are zero when a word's timing can't be trusted. Every subword of a
word carries its word's features.

## Vocabulary pruning

Gemma's 262,144-token vocabulary is 168M of the original 370M text parameters.
It covers 140 languages, and this model reads English podcast transcripts.

1. Tokenize the training corpus with the unmodified Gemma tokenizer, and count
   the ids it uses. Held-out episodes aren't counted.
2. Keep those ids plus the specials: 37,784. Pad to 37,888, a multiple of 128,
   so the embedding matmuls tile cleanly on the TPU.
3. Gather those rows of the tied embedding table.
4. At run time the tokenizer still emits Gemma ids. A 262,144-entry lookup
   table maps each one to its pruned id, or to `<unk>`.

Because the embeddings are tied, this also shrinks the title decoder's output
softmax from 262,144 classes to 37,888, which is most of its per-step cost.
The embedding table falls from 336 MB to 48 MB in FP16, and it's shared by both
Core ML functions.

## Inputs for training

**Windows.**
- Episodes are tokenized whole, then cut into 4,096-token windows with overlap.
- Each word is supervised once: on its first subword, in the window where that
  subword sits most centrally. Other subwords, and the overlap copies, are
  ignored by the loss.
- The app uses the same rule to pick each word's prediction, so training and
  inference see a word with the same amount of context.
- The corpus makes 7,886 windows from 992 episodes, of which 6,310 are
  training windows.

**Per-token targets.**
- `type`: the chapter type, 0–6. It's −1 where the type is unknown (below), and
  −100 where the token isn't supervised.
- `start`: the vote fraction at a voted chapter start, 0 elsewhere, and −1
  where unknown.

**Title slots.** Up to 12 per window, one for each chapter that starts in the
window's supervised words.
- The decoder input is `<bos> <type>: <title>`, 24 tokens.
- The target is shifted by one and ends with `<eos>`.
- The `<type>:` prefix is input only and isn't scored, so the decoder learns
  titles conditioned on the type the encoder chose.
- A span mask marks the chapter's tokens in the window.

## Losses

```
L = L_type + L_start + 0.3 · L_title
```

**Type.** Cross-entropy over the 7 types, averaged over supervised tokens.
- 168 episodes are only partly labeled: one type's spans are known exactly from
  the hand annotation, and nothing else is.
- For a word outside those spans, the target is the event "any of the other six
  types". Its loss is `−log Σ_{c≠k} p(c)`, a `logsumexp` over six log-probabilities.
- Those episodes still sharpen that one type's boundary, without inventing
  types for the rest of their words. They're also the longest episodes in the
  corpus.

**Start.** Binary cross-entropy against the vote fraction, as a soft target.
- Positives are weighted 20×, since starts are about 0.2% of tokens.
- Starts are masked where unknown.
- A boundary that 5 of 8 labeling samples agreed on pulls toward 0.625. One
  that all 8 agreed on pulls toward 1. The labeler's uncertainty reaches the
  model without any extra machinery.

**Title.** Token cross-entropy on the scored title positions.
- To score all K title slots in one pass, the encoder states are repeated K
  times, and each copy attends only to its chapter span.
- The 0.3 weight keeps the title loss (about 1.2 nats per token at the end)
  from swamping the type and start losses (about 0.1 and 0.02).

**Selection loss** is the same sum with the default weights on the selection
role. Runs trained with other weights stay comparable.

## Fine-tuning

**A full fine-tune.** Every weight trains, the pretrained stacks included.
- The task changes what the encoder has to do: it now labels every token,
  where pretraining taught it to compress text for a decoder.
- The model is small enough that full fine-tuning fits one v6e-1, which has
  32 GB of HBM.
- With 822 labeled episodes, the risk was overfitting, and the learning rate
  handled that (below). There's no LoRA and no frozen layers.

**Optimizer.**
- AdamW, weight decay 0.01, global-norm clipping at 1.0.
- 100 warmup steps, then cosine decay to zero.
- Batch 4 windows (16K tokens), parameters in float32, saved as BF16.

**Memory.** Each layer's activations are recomputed in the backward pass
(`jax.checkpoint`). Without that, 4K × 4K attention scores in every layer don't
fit in 32 GB. The update step donates the old parameters and optimizer state,
so XLA reuses their buffers.

**Controls before any TPU time.** On the Mac's CPU, with a tiny random
T5Gemma 2 (2 layers, hidden 64):
- one batch has to overfit, and it went from 4.94 to 0.005;
- real labels have to beat a shuffled-label run on selection.

Shuffled labels still beat the untrained model, because the type base rates
are learnable. That's why the comparison is against shuffled labels.

**The sweep.** 15 runs on one on-demand v6e-1, about 0.53 s per step, 6.2
hours in all:

| Run | Selection loss |
| --- | --- |
| 4K windows, lr 2e-6, 2 epochs, seeds 0 / 2 / 1 | **0.498** / 0.502 / 0.503 |
| 2K windows, 1 epoch | 0.504 |
| 2K windows, lr 2e-6, 2 epochs | 0.513 |
| 2K, four loss-weight variants | 0.516–0.521 |
| 2K, lr 5e-6 / 1e-5 / 2e-5 | 0.535 / 0.587 / 0.669 |
| 2K, 4 epochs | 0.692 |
| 2K, lr 5e-5 / 1e-4 | 0.842 / 0.993 |
| Untrained, heads random | 4.17 |

**What the sweep says:**
- **The learning rate dominates.** Every part of the loss gets worse as the
  rate rises, and 2e-6 is the low edge of the grid. A 270M model that's
  already pretrained, fine-tuned on a few thousand windows, wants very small
  steps.
- **Context helps.** 4K windows beat 2K by more than the seed spread. The gain
  is in type (0.099 against 0.106) and title (1.255 against 1.286). Start loss
  is flat: a boundary is a local decision, and a chapter's type is less so.
- **The loss weights barely matter** (0.513–0.521).
- **The overfitting is in the titles.** Selection loss for the winner:

  | Step | 0 | 500 | 1,000 | 1,500 | 2,000 | 2,500 | 3,155 |
  | --- | --- | --- | --- | --- | --- | --- | --- |
  | Total | 4.215 | 0.539 | 0.516 | 0.497 | **0.492** | 0.499 | 0.498 |
  | Type | 1.830 | 0.129 | 0.121 | 0.098 | 0.103 | 0.102 | **0.099** |
  | Title | 5.654 | 1.282 | 1.238 | 1.236 | **1.222** | 1.247 | 1.255 |

  Type loss keeps improving to the end. Title loss turns at step 2,000, about
  1.3 epochs. That looks like the title decoder memorizing the labeler's
  phrasing before the encoder has finished learning types. Training type loss ends at 0.010,
  against 0.099 on selection.

The same run on an H100 reached 0.501 against 0.498, with the curve matching
at every checkpoint. The result doesn't depend on TPU numerics.

## Getting the weights into JAX

No JAX weights or JAX model code are published for T5Gemma 2, so
[`t5gemma2.py`](../ad-detection-model/structure_model/t5gemma2.py) implements
the text encoder and decoder from the Hugging Face source.

- **Loading.** Parameters are a flat dict keyed by the PyTorch names, loaded
  from the safetensors with the `[out, in]` layout kept. There's no conversion
  step, and the same dict feeds the PyTorch copy used for export.
- **A parity test** against Hugging Face on a tiny random model matches to 2e-5.
  It covers padding, both sliding windows, merged attention and the softcap.
- **Two details only showed up with the real weights:**
  - RoPE scaling of 8 on the global layers;
  - the BF16-rounded embedding scale.

  Either one alone left the encoder states off by orders of magnitude. With
  both fixed, the encoder states (magnitudes around 333) are within 0.02 of
  Hugging Face's, and the logits within 1e-4.

## The inference graph

Core ML gets a PyTorch copy of the model, traced with fixed shapes into one
ML Program with two functions that share the embedding table:

| Function | Inputs | Outputs |
| --- | --- | --- |
| `encode` | `input_ids [1, 4096]`, `attention_mask [1, 4096]`, `time [1, 4096, 5]` | `states [1, 4096, 640]` FP16, `type_logits`, `start_logits` |
| `decode_title` | `title_ids [1, 24]`, `states`, `span [1, 4096]` | `logits [1, 24, 37888]` |

**Titles have no KV cache.** Each greedy step reruns `decode_title` on the
whole 24-token prefix. Titles average a handful of tokens, so the repeated
work is small. The function stays stateless and has one fixed shape, which
Core ML compiles well.

**FP16 needs two changes.** Gemma's residual stream peaks around 101,000, over
FP16's maximum of 65,504, and RMSNorm squares it.
- RMSNorm divides each row by its largest magnitude before squaring. ε is
  divided by that peak twice, in two steps, so FP16 never forms peak².
- The residual stream is carried at 1/64 scale, with the norms' ε scaled to
  match.

Every block reads its input through a norm, and the output is normalized too,
so the scale cancels. In float32 the outputs are unchanged. In FP16 on the GPU,
type decisions agree with float32 on 99.8% of tokens. The masks use −10⁴, which
fits FP16, where the JAX code uses −10³⁰.

**On the Neural Engine** agreement falls to 96%, with the error growing in the
last six encoder layers, so the app uses the GPU in the foreground and the CPU
in the background.

## Open questions in the model itself

- **Stopping:** the shipped checkpoint is the last step. Keeping the best
  selection checkpoint, or training 1 epoch, would take the step-2,000 title
  loss for free.
- **A lower learning rate** than 2e-6, since the grid's edge won. Possibly
  separate rates for the pretrained stacks and the new heads.
- **Longer windows.** 4K beat 2K on type loss, and the global layers can see
  further. 8K quadruples the global layers' attention memory, but recomputing each layer
  makes that feasible on a v6e-1.
- **A separate title schedule.** Freeze or slow the decoder after about 1.3
  epochs while the encoder keeps learning types.
- **Neural Engine drift.** Find which ops in the last six layers lose
  precision, and rewrite them in the Neural Engine's preferred layout
  (channels-first tensors, split-einsum attention). That would allow background inference on it.
- **Continued pre-training** on spoken English before fine-tuning. It was
  planned and skipped for time.

## Compared with the previous model

Before this model, the app used a fine-tuned ModernBERT-base that marked the
spans of a single skippable type. Chapters came from a separate path. Both
models read the same transcripts with the same five timing features, and both
are full fine-tunes. Almost everything else is different.

| | ModernBERT (previous) | T5Gemma 2 structure model |
| --- | --- | --- |
| Shape | Encoder only | Encoder-decoder |
| Parameters | 149M | about 224M (after pruning) |
| Layers, hidden size | 22, 768 | 18 + 18, 640 |
| MLP | GeGLU, 1,152 wide | GeGLU, 2,048 wide |
| Attention | 12 heads, full multi-head | 4 query heads, 1 key/value head |
| Layer pattern | Local window 128, global every 3rd layer | Window 512, global every 6th layer |
| RoPE θ, local / global | 10,000 / 160,000 | 10,000 / 1,000,000 with ×8 scaling |
| Vocabulary | 50,368, used as is | 262,144 pruned to 37,888 |
| Window, overlap | 2,048, 512 | 4,096, 1,024 |
| Timing input | Two-layer MLP (5 → 64 → 768), last layer zero-initialized, 10% timing dropout | One zero-initialized linear layer (5 → 640), no dropout |
| Output | Three per-token logits: inside the span, span start, span end | Per-token type (7) and start, plus a generated title per chapter |
| Targets | Hard 0/1 labels from human-adjudicated spans | Vote fractions from eight Gemma 4 samples (soft), plus the hand-labeled spans exactly |
| Loss | BCE on all three logits, positives weighted about 12.5×, start and end at 0.25 | 7-way cross-entropy, soft-target BCE on starts with positives at 20×, title cross-entropy at 0.3 |
| Training data | 1,000 episodes, 12,903 windows per epoch | 992 episodes, 6,310 training windows per epoch |
| Optimizer | AdamW, lr 2e-5, 5% warmup, batch 16 | AdamW, lr 2e-6, 100 warmup steps, batch 4 |
| Framework, hardware | PyTorch with BF16 autocast on one A40, 0.068 s per window | JAX on one v6e-1, 0.13 s per window (0.53 s per 4-window step) |
| Campaign | 5 runs, 6.5 hours, about $3 | 15 runs, 6.2 hours, about $20 |
| Checkpoint kept | Best epoch on selection, early stop after 2 epochs without improvement | Last step |
| Core ML package | 292 MB FP16, one function | About 540 MB FP16, two functions |
| On device | GPU in the foreground; Neural Engine in the background (847 of 857 ops placed there) | GPU in the foreground; CPU in the background. The Neural Engine drifts |
| Time per window (Mac) | 0.25 s per 2K window on the GPU | 0.55 s per 4K window on the GPU |

**What changed, and why.**
- **A decoder.** Titles needed a generative half, and ModernBERT has none. An
  encoder-decoder keeps word-level tagging bidirectional and adds titles at
  the cost of a second 100M-parameter stack.
- **Fewer, wider attention windows.** ModernBERT's 128-token local window
  suits span edges, which are local. Chapter types depend on topic, which runs
  for minutes. T5Gemma 2's 512 window and 4K context gave the encoder room for
  that, and the sweep showed 4K beating 2K on type loss.
- **A ten times lower learning rate.** ModernBERT was trained from a
  general-purpose encoder at 2e-5 on hard labels. T5Gemma 2 started from a
  larger Gemma 3 base, on soft labels from fewer episodes, and every rate
  above 2e-6 made every part of the loss worse.
- **Soft targets.** The old labels were adjudicated by people, so 0/1 was
  right. The new chapter labels are a model's votes, and the vote fraction
  tells training how sure the labeler was.
- **A bigger package on slower units.** The structure model's package is
  about twice the size, at about the same GPU time per token. Gemma's residual
  stream needed the FP16 rescaling to run at all. ModernBERT ran on the Neural
  Engine without it, which the structure model can't do yet.

**What it bought.** On the same 32 hand-labeled episodes:
- the 95th-percentile error at the start of a skipped span fell from 19.3 s to
  4.6 s, and at the end from 12.7 s to 1.6 s;
- content wrongly skipped fell from 0.27% to 0.21% of listening time.

Every chapter type and its title now come from the same pass.

**Two things the old recipe did better**, both worth bringing back:
- it kept the best epoch on selection, where the new run keeps the last step;
- its 10% timing dropout trained the model for episodes without trustworthy
  timing.
