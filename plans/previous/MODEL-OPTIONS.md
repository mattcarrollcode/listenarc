# Replacing the LLM for ad detection

**Status:** Research, 2026-08-24 · Feeds decisions D10/D11 in `PLAN.md`

The benchmark showed Apple's `SystemLanguageModel` at 0.221 precision on ad detection — it would skip 41 minutes of real content per 3h19m. This document asks what should replace it.

---

## 1. Diagnosis first: we used the wrong kind of model

Before shopping for a better LLM, it's worth naming why this one failed, because it wasn't really a size problem.

**We asked a generative model to do zero-shot discrimination.** The specific failure — flagging hosts discussing their own AirPods or reacting to a Supreme drop as sponsorships — is a model that understands *this text is about a product* but has no learned decision boundary for *this text is a paid placement*. That distinction is subtle, domain-specific, and largely conventional: it lives in the surrounding structure (a topic break before, a "we'll be right back" after, the register shifting to second person) rather than in the words about the product. Prompting can describe that boundary; it can't teach it. We tried, and the model ignored the instruction.

Two implications:

1. **A bigger or better general-purpose LLM likely fails the same way**, because the problem isn't capability, it's the absence of a learned boundary. Swapping Gemma for Apple's model is not obviously progress.
2. **The right tool is a small encoder fine-tuned on labelled examples.** This is a sequence-labelling problem — classify each sentence or span as ad / not-ad — which is what encoders are for, and they are one to two orders of magnitude smaller than any generative model.

There's also a strong argument for splitting by task:

| Task | Nature | Right tool |
|---|---|---|
| **Ad detection** | Discrimination. No text generated. | Fine-tuned encoder classifier |
| **Chapters** | Generation. Needs to write titles. | A generative LLM — and Apple's already works |

Apple's model is *good* at chapters: grounded titles, no hallucinations, just poor granularity. There is no reason to replace it there. **This document is about ad detection only.**

---

## 2. Prior art: this exact thing has been done

Encouraging, because it means we're not inventing a technique.

- **[Reddy et al., "Detecting Extraneous Content in Podcasts"](https://arxiv.org/abs/2103.02585) (Spotify, EACL 2021).** Fine-tuned BERT to classify sentences of podcast transcripts as extraneous — advertisements and promotional material. Two-stage: first domain-adapt BERT on a large corpus of podcast descriptions and transcripts, then fine-tune for classification on annotated data. That two-stage recipe is directly copyable.
- **[AI-powered detection and categorisation of sponsored segments in YouTube videos](https://www.sciencedirect.com/science/article/pii/S2665963825000193) (2026).** Same task, adjacent medium.
- Broader sequence-labelling work on podcast structure reports fine-tuned BERT pipelines over 400+ ASR transcripts, using TF-IDF word replacement and random token alteration to generalise to noisy ASR output — relevant to us, since our own transcripts have 58.7% named-entity accuracy.

The literature consistently uses **fine-tuned encoders, not generative models**, for this.

---

## 3. Candidate models

Sizes are approximate: fp16 ≈ 2 bytes/param, int8 ≈ 1 byte/param.

### Encoders (recommended class)

| Model | Params | int8 size | Context | Notes |
|---|---:|---:|---:|---|
| **MiniLM-L6-H384** | 22M | **~22 MB** | 512 | Smallest credible option. 3–5× faster than BERT-base. |
| **MiniLM-L12-H384** | 33M | **~33 MB** | 512 | Best size/quality trade-off at the small end. |
| DistilBERT | 66M | ~66 MB | 512 | Well-trodden; 71% faster than BERT on mobile. |
| **[ModernBERT-base](https://huggingface.co/blog/modernbert)** | 149M | **~149 MB** | **8192** | 2× faster than DeBERTa. The long context is the interesting part — see below. |
| ModernBERT-large | 395M | ~395 MB | 8192 | Probably more than we need. |

**ModernBERT's 8192-token context is the standout feature for our specific failure mode.** Apple's model has 4096 and we had to chunk aggressively. Distinguishing a mention from a sponsorship depends on surrounding structure, and more context is exactly the lever. A 30-minute stretch of transcript fits in one pass.

For reference: **the speech model we already download is 139 MB**, so a ~150 MB ModernBERT is a proportionate ask, and a 33 MB MiniLM is negligible.

### Generative models (for comparison, not recommended for ads)

| Model | int4/int8 size | Notes |
|---|---:|---|
| [Gemma 3 270M](https://huggingface.co/ggml-org/gemma-3-270m-GGUF) | ~536 MB | Smallest Gemma. Has quantisation-aware-training variants that beat post-training quantisation at the same bit width. |
| Qwen3 0.6B | ~350 MB (q4) | ~30–40 tok/s on current iPhones. |
| Qwen3 1.7B | ~1 GB (q4) | ~20–30 tok/s. Too large for our download budget. |

**These are 10–20× larger than an encoder and would still need fine-tuning to fix the actual problem.** They earn their place only if we want a single model doing both chapters and ads, and Apple's free built-in model already handles chapters.

---

## 4. How we'd ship it: two deployment paths

**Core ML — recommended.** Mature, converts BERT-family encoders routinely, runs on the ANE, and works on iOS 26 and considerably older. Doesn't constrain our minimum OS.

**Core AI (`.aimodel`) — new at WWDC 2026, and worth watching.** Apple now supports bringing your own model: PyTorch conversion via Core AI PyTorch Extensions, compression via Core AI Optimization, an [export-recipe repository](https://github.com/apple/coreai-models), and a `CoreAILanguageModel` that drops into the same `LanguageModelSession` API as Apple's own model. It's a genuinely nice path — **but it requires iOS 27.0+ and Xcode 27.0+**, which would gate our install base hard. Not for v1; revisit when iOS 27 adoption is high.

---

## 5. The blocker, and why it's the same blocker we already have

**None of this can be evaluated without labelled training data.** A fine-tuned encoder needs examples; we have 13 hand-verified ad blocks across 4 episodes.

This is not a new dependency — it's C1, already the highest-priority item in the plan. But it does sharpen the requirement: a corpus that was going to be an *evaluation* set now needs to be large enough to also be a *training* set. Hundreds of episodes, ideally thousands of labelled segments, spanning genres, networks, and ad formats.

**One high-leverage shortcut, with a catch.** SponsorBlock's public database contains millions of human-labelled sponsor segments, and a large share of YouTube's catalogue is podcasts. Pulling transcripts plus segment labels would produce a very large training corpus almost free. The catch: that database is **CC BY-NC-SA 4.0 — non-commercial**, which collides with our monetisation direction. Worth asking the maintainer about a licence, since he grants commercial permission case-by-case. Don't ingest it on a hopeful reading of the licence.

---

## 6. Recommendation

1. **Ship the lexical detector.** It's already at perfect precision and zero content loss. Nothing here changes that decision, and nothing should block on model work.
2. **Build the corpus (C1).** It gates evaluation, training, and any claim we make about recall. It is the critical path.
3. **Then fine-tune ModernBERT-base as the recall layer**, converted to Core ML. Start with MiniLM-L12 as a size-conscious baseline to see how much the extra parameters actually buy. Follow the Spotify two-stage recipe: domain-adapt on podcast text, then fine-tune on our labels.
4. **Frame the model's job narrowly.** It isn't "find the ads" — patterns already find 71.3% of ad time with perfect precision. Its job is **only to close the recall gap on host reads that don't announce themselves.** That's a much better-defined task, and it means we can run it at a high threshold and only accept confident predictions. Patterns stay the guaranteed-safe floor; the model adds recall on top and is never permitted to override a pattern-clean span.
5. **Leave chapters alone.** Apple's model works there and costs us nothing.

**Expected outcome:** ~33–150 MB of additional download, ANE-resident, no dependency on Apple Intelligence, and a decision boundary that's *learned* rather than *described in a prompt* — which is the thing that actually failed.
