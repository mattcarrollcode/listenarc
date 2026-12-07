# One episode-structure model: typed, titled chapters

Status: labeling done (822 episodes; see the
[run report](../ad-model/2026-12-05-structure-labeling-run.md)), the model
trained ([first run](../ad-model/2026-12-06-structure-model-first-run.md)) and
built into the app ([STRUCTURE-MODEL-APP.md](STRUCTURE-MODEL-APP.md)). Proposed December 4, 2026. Budget: under $100 of TPU time and under
one hour of the owner's time. Supersedes the
[fork plan](archive/FORK-TRANSCRIPTS-AND-CHAPTERS.md) and the
[ad-model TPU plan](archive/TPU-MODEL-LIFECYCLE.md). Written for a Google
DevRel interview (AI Compute Enablement: Cloud TPU, JAX, vLLM).

## 0. The idea

ListenArc stays one app. **One model** splits every episode into **typed,
titled chapters** that cover it end to end.
- An ad is one chapter type, so ad skipping becomes "skip chapters of this
  type".
- The model replaces both the 290 MB ad model and the Foundation Models
  chapter path, and ships in 1.0.
- There is no release gate; evaluation (§6) measures, it does not decide.

The existing 1,000 episodes keep their ad labels. Gemma 4 adds the other
chapter types and titles.

**Quality comes from compute, not corrections.** With an hour of your time,
hand-correcting episodes is out. These replace it:
- prompt variants chosen by evidence;
- eight samples per episode with voting;
- a targeted second pass where the samples disagree;
- soft training targets;
- a short continued pre-training run;
- a 20-run training sweep.

| Job requirement | Where it is shown |
| --- | --- |
| Inference / serving | §2: Gemma 4 on vLLM TPU labels the corpus; §5 the model on the Neural Engine |
| Pre-training | §4: continued pre-training of the base on CC-BY spoken transcripts |
| Post-training (fine-tuning) | §4: fine-tuning T5Gemma 2 on three tasks in JAX on TPU |
| Hardware acceleration, compression | §4–§5: TPU training; vocabulary pruning and int4 palettization for the iPhone |
| Open source, User Zero | §7 |

## 1. Chapter types and data

Every word belongs to exactly one chapter. Taxonomy v1:

| Type | What it covers | Title |
| --- | --- | --- |
| `teaser` | Cold open or preview clip before the intro | Optional |
| `intro` | Theme, welcome, hosts and guests introduced, episode setup | Optional |
| `content` | The episode's substance, one chapter per topic | **Required**, 2–6 words |
| `ad` | Paid sponsor read or produced ad, including dynamically inserted | Sponsor name, from the corpus `sponsor` field |
| `promo` | The show's own or another show's promotion that the corpus did not label as an ad | Promoted show or product |
| `housekeeping` | Announcements, support asks (Patreon, ratings, newsletter), corrections | Optional |
| `outro` | Sign-off, credits, next-episode preview, theme out | Optional |

- **Ads**: corpus ads stay `ad` exactly as annotated, one chapter per
  creative. The app shows back-to-back ads as one break titled with their
  sponsors.
- **Optional titles**: when empty, the app shows the type's display name.
- **Derived corpus**: `structure-corpus-v1` keeps the v1 files untouched, the
  800/100/100 roles, and human32 for evaluation.
- **Per chapter**: `type`, `first_word_id`, `last_word_id`, `title`,
  `source`, and the vote fraction behind its start.

## 2. Chapter labels with Gemma 4

[Gemma 4](https://blog.google/innovation-and-ai/technology/developers-tools/gemma-4/)
is Apache-2.0, so its outputs can train a model shipped in the app with no
added obligations. We run it on our own Cloud TPU, so transcripts stay in our
project.

1. **Serve** Gemma 4 31B with vLLM TPU (`tpu-inference`) on a **v6e-4**
   (tensor parallel 4; the 62 GB of bf16 weights fit in 128 GB). The whole
   episode, about 30K tokens, goes in one prompt. Each session is a script
   that creates a bucket and the TPU VM, loads weights from Hugging Face,
   works through its queue and saves results to the bucket. **The VM deletes
   itself once all its work is done and saved.** If anything goes wrong
   before then, the VM is kept and the failure is fixed on it, then the
   queue is rerun there; that rerun deletes the VM when it succeeds.

   **Nothing is left in GCP after a run.** Once no VM is kept, the session
   copies everything in the bucket to the run's local folder, checks every
   object's hash, deletes the bucket (soft delete off, so nothing is retained
   and billed), and confirms the project has no TPU, queued request, VM,
   disk or bucket left. After a kept VM is fixed, `session --cleanup` does
   the same. This applies to every TPU session in this plan, training
   included.
2. **Prompt**:
   - Numbered sentences with `[mm:ss]` times.
   - Corpus ads as locked blocks (`[LOCKED AD: Wayfair] s1–s9`).
   - The type definitions and worked examples.

   The model segments and titles only the unlocked text.
3. **Structured output** (JSON schema): `{start_sentence, type, title}`,
   with types limited to the taxonomy and titles to at most 60 characters.
4. **Validation**:
   - Full coverage, no overlaps, nothing crossing a locked ad.
   - Every `content` chapter has a title.
   - Content chapters at least 45 s long.
   - 2–25 chapters per hour.

   A failure gets one retry with the error appended.
5. **Choose the prompt by evidence**, not by reading transcripts. Label 50
   training-role episodes with three prompt variants (four samples each):
   - terse definitions;
   - definitions plus worked examples;
   - definitions plus a "think about where the topic changes" instruction.

   Pick the variant that wins on:
   - your quick review of 10 of these episodes (§3);
   - the 10 corpus episodes whose publishers ship chapters in their feeds
     (`podcast:chapters` or Podlove; checked against the live feeds on December 4),
     a free outside check on boundaries and titles;
   - validator pass rate and sample agreement.
6. **Label everything with eight samples** (`n=8`, one shared prefill): all
   1,000 plus human32.
   - A boundary is kept when at least five of eight samples agree on it
     within one sentence.
   - Each chapter's type is the majority vote.
   - The title is the sampled title closest to the others (the medoid).
   - Every start keeps its vote fraction.
7. **Second pass where it matters**: the quarter of episodes with the lowest
   agreement go back to Gemma 4. It sees the transcript, the voted chapters,
   and the places where the samples disagreed, and fixes only those spots.
8. **Ad audit**: sentences Gemma 4 thinks are ads go to
   `audit.suspected_ads`, never applied.
9. **Receipts**: model revision and license, vLLM versions, prompt and schema
   hashes, sampling settings, throughput and cost.

Left out on purpose:
- **Fine-tuning the labeler.** Without your corrections, it could only learn
  its own majority votes, which step 6 already uses.
- **More samples past eight.** Little gain.

## 3. Your hour

| Minutes | What you do |
| --- | --- |
| 10 | Approve the taxonomy and pick a title style from ten examples (one page) |
| 35 | Quick-review 10 pilot episodes in a review page. Each shows only the chapter list and the two sentences around each start. For each chapter: accept, change the type, fix the title, or nudge the start. About 3–4 minutes per episode. |
| 15 | Check the TestFlight build on your phone with 2–3 episodes, and flag anything wrong |

Nothing else needs you. Human32's chapters are Gemma 4's eight-sample labels,
not hand-corrected. §6 reports them as a proxy, not as ground truth.

## 3a. The model

**Base: [T5Gemma 2](https://blog.google/innovation-and-ai/technology/developers-tools/t5gemma-2/)
270M-270M** ([`google/t5gemma-2-270m-270m`](https://huggingface.co/google/t5gemma-2-270m-270m)).
- **Why this base**: the encoder reads in both directions to label every word,
  and the decoder writes titles. It is the only open Google model that does
  both at phone size.
- **Size**: drop the vision encoder, then prune the vocabulary from 262K to
  about 32K English tokens. That leaves about 220M parameters.

```
transcript window (2K tokens, word timing)
        │
   encoder (bidirectional) + timing features (today's time_features.py)
        │ per word                      │ encoder states
        ▼                               ▼
  type logits (7) + start logit    decoder, given the chapter's type,
        │                          cross-attention masked to its span
        ▼                               ▼
  typed semi-Markov decoder (Swift)  title, ≤ 10 tokens, greedy
```

- **Decoder**: today's ad decoder extended to typed chapters, with duration
  priors per type, transition priors (intro near the start, outro near the
  end), and coverage of the whole episode.
- **Titles**: no KV-cache state needed; the decoder recomputes its few
  tokens each step.

**License: Gemma Terms of Use** (last modified April 1, 2026). A fine-tuned
version is a "Model Derivative" and can ship in a free app if:
1. A `NOTICE` file is in the app and the repo.
2. The terms are in Settings → Acknowledgements.
3. Gemma's use restrictions are in a custom license agreement in App Store
   Connect.
4. Modified files are marked as modified.

Google keeps a right to "restrict (remotely or otherwise)" use that breaks the
terms. The Prohibited Use Policy does not cover chaptering or skipping.

**On an iPhone 15 Pro Max** (estimates until the export spike):
- **Size**: about 110–120 MB with int4 palettization.
- **Speed**: seconds per hour of audio for the encoder (about what today's
  ModernBERT costs), plus 1–2 s for titles.
- **Background**: runs if every layer stays on the Neural Engine. The app
  already compiles for the Neural Engine in the foreground and runs
  `.cpuAndNeuralEngine` in the background.
- **iPhone 18 Pro**: the A20 Pro's Neural Engine has about twice the A19
  Pro's AI throughput.

**Fallback** if the export spike fails: an encoder-decoder of about 150M
parameters pre-trained from scratch (Apache-2.0). That would need a longer
pre-training run than §4 budgets.

## 4. Training

JAX. Write and debug on the Mac's CPU with a tiny config, so development
uses no TPU time. Load T5Gemma 2 from the published safetensors, since no JAX
weights are published.

1. **Continued pre-training** (v6e-4, about 2B tokens of
   [YouTube-Commons](https://huggingface.co/datasets/PleIAs/YouTube-Commons)
   English, CC-BY):
   - span corruption and prefix-LM objectives, with timing inputs on, so the
     pruned model adapts to spoken English;
   - keep it only if the selection-role metrics beat the unadapted model by
     more than the seed spread.
2. **Proof first**: the overfit and shuffled-label controls, as
   `text_ads.proof` does today.
3. **Fine-tuning** on `structure-corpus-v1`, 20 runs on a v6e-1, back to back
   in sessions that delete their VM once the work is done (and keep it for
   a fix if something fails first). Checkpoints and logs are copied back and
   the bucket deleted after each session, as in §2.
   - The runs vary learning rate, loss weights and window size, plus three
     seeds for the winner.
   - **Loss**: type cross-entropy + start BCE + title cross-entropy.
   - **Targets**: corpus ads as hard labels. Gemma 4 chapter starts as soft
     targets, weighted by vote fraction. Titles from the medoid sample.
   - **Selection** on the selection role; decoder priors and thresholds fit on
     calibration. Same roles and seeds as timing-v1.

## 5. Core ML and the app

- **Export spike first**, on the pruned untrained model:
  - One `.mlpackage` with `encode` and `decode_title`.
  - Fixed 2K shapes, attention rewritten in an ANE-friendly layout.
  - On a real iPhone 15 Pro Max: Neural Engine placement, seconds per window,
    memory, one background run.
- **Then**: FP16, then int4 palettization of linear layers and int8
  embeddings.
- **App**:
  - A `StructureModel` runtime replaces `CoreMLModernBERTModelAdapter` and
    `ChapterGeneration`.
  - Chapters gain a `type` (an additive field in backup, sync and
    `WatchTransfer`). `PlaybackSkipPolicy` skips by type.
  - Detection and chapters become one preparation stage, and Foundation
    Models leaves the chapter path.
  - Publisher and embedded chapters still take precedence for boundaries and
    titles, and get types from the model.
- **Repositioning** (in 1.0):
  - The listing, site and screenshots lead with transcripts and typed
    chapters; "the arc" is the arc of an episode.
  - **Skip by chapter type** in Settings: sponsor segments, intros, outros,
    promos, teasers. All are off for new installs; existing installs keep
    sponsor skipping on.

## 6. Evaluation (reporting only, no owner time)

- **Ads, on human32** (real manual labels, graded once per frozen candidate):
  recall, content wrongly skipped and false skips per hour, next to timing-v1.
- **Chapters**:
  - Per-type F1 and boundary F1 at ±30 s against your 10 reviewed episodes
    and the 10 publisher-chaptered episodes: small, but real.
  - Against Gemma 4's labels on human32 and the selection role: a proxy, so
    labeled as one.
- **Titles**: Gemma 4 judges the model's titles against Foundation Models v4's
  on human32, pairwise and blind to which is which. Its bias is noted.
- **On the iPhone**: speed and memory.

## 7. Open source

- A public repo with fresh history; the recipe is in
  [archive/TPU-MODEL-LIFECYCLE.md §1](archive/TPU-MODEL-LIFECYCLE.md).
  Include `NOTICE` and the Gemma terms.
- The labeling pipeline as a reference implementation: Gemma 4 on vLLM TPU,
  structured outputs, eight-sample voting, a targeted second pass.
- One post: "Labeling chapters with Gemma 4 on TPU, shipping them on an
  iPhone".
- Friction logs filed upstream: vLLM TPU, T5Gemma 2 in JAX, JAX to Core ML.

## 8. Later (not in this budget)

- **Your corrections**: 50–100 corrected episodes, then a Tunix LoRA
  fine-tune of the labeler. That is the biggest remaining quality lever, but
  it costs about 20–30 hours of your time.
- **Labeler GRPO** (Tunix), publisher-chapter data from the Podcast Index,
  longer continued pre-training with a multi-host run, an open dataset and
  Hugging Face model cards.

## 9. Cost

On-demand Trillium (v6e), $2.70 per chip-hour ($10.80/hour for a v6e-4).
Every session deletes its VM once its work is done; a VM is kept only to fix a
failure, then deleted. After each run the bucket is copied locally and deleted,
so no VM, request or bucket is left to bill at the end of the month (§2).

| Work | Cost |
| --- | --- |
| Prompt selection: 3 variants × 50 episodes, four samples | about $2–4 |
| Full labeling: 1,000 + human32, eight samples | about $19–24 |
| Second pass on the lowest-agreement quarter | about $2–3 |
| Title judging on human32 | about $1 |
| Labeling session startups (about 4) | about $7–9 |
| Continued pre-training, about 2B tokens, plus data prep | about $11–15 |
| Fine-tuning: 20 runs on a v6e-1 | about $24 |
| Storage | about $2 |
| **Total** | **about $68–82** |
| Headroom: a rerun or slower decode than estimated | up to about $15 |

The decode speed of the 31B model on a v6e-4 is a guess. The first session's
receipt replaces these numbers.

## 10. Schedule

| Day | Work | Your time |
| --- | --- | --- |
| Fri Dec 4 | TPU quota; accept the T5Gemma 2 terms; pin Gemma 4; labeling pipeline; prompt-variant run on 50 episodes | |
| Sat Dec 5 | **You**: approve the taxonomy and review 10 episodes. Pick the prompt; full eight-sample labeling and the second pass; strip vision, prune the vocabulary; **Core ML export spike** on the iPhone | 45 min |
| Sun Dec 6 | Continued pre-training; JAX proof controls | |
| Mon Dec 7 | The 20 fine-tuning runs | |
| Tue Dec 8 | Core ML export, int4; `StructureModel` in the app; skip by type | |
| Wed Dec 9 | TestFlight. **You**: check it on your phone. Public repo | 15 min |
| Thu Dec 10 | Evaluation report, post, friction log upstream, talk outline | |
| After the interview | 1.0 to App Review with the custom license agreement, after background, upgrade and Watch-transfer checks | |

Interview demo: the TestFlight build with typed, titled chapters for a news
show Foundation Models refuses; the labeling pipeline's throughput and cost on
TPU; the continued pre-training curve; the iPhone timings; and "skip by
chapter type" in Settings.
