# A ListenArc fork for transcripts and chapters, with models trained on TPUs

Status: superseded the same day by [EPISODE-STRUCTURE-MODEL](../EPISODE-STRUCTURE-MODEL.md) (keep ListenArc; one model for chapters and sponsor segments). Never started.
Originally proposed December 4, 2026. Superseded the ad-model TPU plan
([TPU-MODEL-LIFECYCLE.md](TPU-MODEL-LIFECYCLE.md)) as the
interview showcase (Google DevRel, AI Compute Enablement: Cloud TPU, JAX,
PyTorch, MaxText, Tunix, vLLM). ListenArc itself is unchanged by this plan.

## 0. Why this, and the story

Ad skipping is awkward to show at Google, and ListenArc's ad corpus can't be
published (copyrighted transcripts, labels from OpenAI). Chapters are a better
showcase. Everyone understands them, the training data can be partly open, and
the current approach visibly fails:

- **Apple Foundation Models (about 3B parameters, 4,096-token context)**
  reads about 6 minutes of transcript per call. That is 7 to 8 calls per hour
  of audio, each blind to the rest of the episode, so chapters are local
  guesses.
- **Guardrails refuse news, crime, health and politics shows**, and guided
  output cannot relax them
  ([archive/CHAPTERS-AND-CODEBASE-FIXES.md](CHAPTERS-AND-CODEBASE-FIXES.md)).
- **Slow**: the slowest preparation stage. It stops in short background windows.
- **Only on Apple Intelligence iPhones.** Elsewhere chapters say "Unavailable".

The fork replaces the LLM prompting with trained models: a boundary model that
reads the whole episode at once, and a small title model. Both are trained on
Cloud TPU across the full lifecycle and run on the Neural Engine with no
refusals.

| Job requirement | Where it is shown |
| --- | --- |
| Pre-training | §4: a small spoken-language model pre-trained from scratch with MaxText on openly licensed transcripts |
| Post-training | §5: Tunix SFT of the title model; Tunix SFT + GRPO of a Gemma 4 teacher with a segmentation reward |
| Inference / serving | §6: vLLM TPU for teacher labeling, Whisper in JAX for batch transcription, Core ML on device |
| JAX / PyTorch, distributed training | §4–§7 in JAX with `jax.sharding` across TPU slices; PyTorch only where a tool needs it |
| Open source, content | §9–§10: public repo, open dataset subset, model cards, posts, notebooks, talk |
| User Zero, friction logs | One per tool, filed upstream |

## 1. Fork the app (strip ad detection)

A **copy, not a GitHub fork**: a new repository with fresh history, so none of
ListenArc's corpus history comes along. Record the source commit in the
README.

- **New identity**: name (TBD), bundle ID, App Group, CloudKit container,
  icon, website, App Store record.
- **Remove**: `Sources/AdModel/`, `AdDetector`, `AdEngine`, `AdEnginePolicy`,
  `AdRules`, `Packages/AdDetectionCore` (and its golden fixtures, which are
  real transcripts), `ad-detection-model/`, the bundled 290 MB model, the Ads
  preparation stage, skip policy and Undo, ad marks on the timeline, per-show
  and per-episode skip switches, Watch skipping and the ad fields in
  `WatchTransfer`, backup/sync schema and diagnostics. About 35 source files
  reference ad types today.
- **Start the portable schema at version 1**: no users, so no migrations.
- **Sync**: ship backup only. Device sync returns later, behind a flag, after
  its own qualification.
- **Keep**: feeds, playback, CarPlay, Watch, widgets, transcription,
  transcript view, publisher and embedded chapters, backup, diagnostics.
- **Done when**: `verify.sh` tiers pass in the new repo, there are no ad
  symbols left (`grep`), and the app is about 10 MB before chapter models.

## 2. Data

Open where possible, private where not, and every source written in a data
card.

| Source | What it gives | Can we publish it? |
| --- | --- | --- |
| [YouTube-Commons](https://huggingface.co/datasets/PleIAs/YouTube-Commons) | 30–45B words of CC-BY spoken transcripts (mostly automatic) | Yes, with attribution: pre-training text (§4) |
| [VidChapters-7M](https://github.com/antoyang/VidChapters) | 817K videos, 7M creator-written chapters (MIT annotations, YouTube terms) | Annotations yes; video and audio no |
| YouTube-Commons joined with VidChapters | CC-BY transcripts with creator chapters | Yes: the **open chapter dataset** (size unknown until joined) |
| Podcast feeds with `podcast:chapters`, Podlove or ID3 chapters | About 1.3M episodes from about 60K shows with publisher chapters | No (copyrighted). Train and evaluate privately; publish IDs and code only |
| Feeds with `podcast:transcript` | Publisher transcripts for 5–7M episodes; intersect with the row above | No |
| Whisper on TPU (§6) | Transcripts for chaptered episodes without a publisher transcript | No |
| Apple SpeechTranscriber on a Mac | **Evaluation transcripts** in the app's own ASR | No |

Steps:

1. Crawler using the Podcast Index API (free key). Reuse the app's
   `RSSFeedParser` and `PublisherChapters` logic in Python, or port the
   tests. Keep English only for v1.
2. Clean the chapters. Drop `toc: false` entries, sponsor/ad chapters,
   "Intro"/"Outro"-only lists, chapters under 30 s, and lists that don't cover
   the episode. Keep the raw lists so these rules can be audited.
3. **Show-disjoint splits**: train, selection, calibration and test. The
   **review set** is 50 test episodes whose chapters you check by hand. Like
   human32, it is graded once per frozen candidate.
4. Transcribe the selection and test episodes with Apple SpeechTranscriber
   (about 40× realtime on a Mac). The model must be judged on the transcripts
   it will see in the app, not on Whisper's or the publisher's.
5. Store audio only as long as needed and keep deletion receipts, as ListenArc
   did.

## 3. Evaluation harness and baselines (before any model)

Metrics for a predicted chapter list against the reference:

- **Boundaries**: F1 within ±15 s and ±30 s (one-to-one matching), Pk and
  WindowDiff, chapters per hour against the reference.
- **Titles**: similarity to the reference (embedding cosine, ROUGE-L); a
  pairwise judge (Gemma 4, with its bias noted); and on the review set,
  your own 1–3 rating.
- **Runtime** (on iPhone): seconds per hour of audio, peak memory, Neural
  Engine compile, and refusals (zero by construction for the new models).

Baselines on the same split:

1. **Today's generator**: `ChapterService` v4 with Foundation Models, run in
   the simulator or on a Mac over the Apple-ASR test transcripts. This is the
   number to beat.
2. **TextTiling / embedding similarity**: no training, an honest floor.
3. **Gemma 4 zero-shot** with the whole episode in context. This tests whether
   a global view alone fixes it.

## 4. Pre-training: a small spoken-language model with MaxText

Train a decoder of about 150M to 300M parameters from scratch on
YouTube-Commons English with MaxText on a TPU v5e or v6e slice. It is the base
for the title model, small enough for the Neural Engine, and Apache-licensed
end to end. MaxText is built for exactly this, and pre-training is the part of
the lifecycle that hobby projects rarely show.

- Tokenizer: train a 32K vocabulary on the corpus. Gemma's 256K vocabulary
  would make the embedding table most of a small model.
- Data: dedupe, filter by language and transcript quality, hold out a
  validation slice, and record token counts and the attribution manifest.
- Budget: about Chinchilla-optimal (around 3–6B tokens for 150–300M
  parameters), so hours on a v5e-8 or v6e-8 slice, not weeks. Scale to a
  bigger slice for one run to show multi-host data and FSDP sharding, and
  report MFU and cost.
- **Kill criterion**: after SFT (§5), if it does not match Gemma 3 270M
  fine-tuned the same way on title quality, ship the Gemma one and write
  up the comparison.

## 5. Post-training with Tunix

**Title model.** SFT of the §4 model to write a 2–6-word title from a
chapter's transcript text. Data: cleaned publisher and creator chapter titles
(§2). Decode greedy, with a length cap.

**Teacher.** Gemma 4 (31B dense or 26B-A4B; Apache-2.0) reads a whole
episode (up to 256K context) as numbered, timestamped sentences. It writes
`start_sentence | title` lines.

1. SFT with LoRA on the training split.
2. **GRPO** with a verifiable reward computed by the §3 harness: boundary F1
   at ±30 s, plus a chapters-per-hour penalty, plus a small title-similarity
   term. This is the RL demo: the reward is the evaluation metric. Report it
   against SFT alone, on the selection split.

The teacher is selected on the selection split only and never sees the
review set before a frozen candidate.

## 6. Inference at scale

- **vLLM TPU** (`tpu-inference`) runs the teacher over training episodes that
  have transcripts but poor or no publisher chapters. These silver chapters
  are training data for the student, with a receipt per run. Measure
  throughput with long prompts and prefix caching, and the cost per 10,000
  episodes.
- **Whisper in JAX on TPU** (batched, `whisper-jax`/Distil-Whisper code
  lineage) transcribes chaptered episodes that lack publisher transcripts.
- **On device**: Core ML for both student models (§7).

## 7. The on-device chapter models

**Boundary model (new, small).**
- **Sentence encoder**: a small public encoder (Ettin or ModernBERT family;
  check license and Core ML export). It turns each transcript sentence into
  a vector.
- **Episode transformer**: a few layers over all sentence vectors of the
  episode (about 2,000 for two hours). It outputs a boundary probability per
  sentence.
- **Extra inputs**: pause length before the sentence, position in the
  episode, and later speaker change and music stings from audio (stretch).
- **Decoder**: a duration-aware dynamic program targeting the reference
  chapters-per-hour distribution. The same idea as ListenArc's semi-Markov
  ad decoder.
- **Training**: JAX on TPU, using the publisher chapters plus the teacher's
  silver chapters. A distillation loss on the teacher's boundary
  probabilities is optional.

**Title model**: the §5 model, quantized to int8 or int4 with a stateful
KV cache in Core ML, called once per chapter. If it misses the bar, keep
Foundation Models for titles only (one short plain-text call per chapter,
permissive guardrails) with an extractive keyphrase fallback.

**Export and parity**: JAX to PyTorch layout to Core ML (or the most direct
path that works; note the friction). Logit parity on fixtures and identical
decoded chapters. FP16 on the Neural Engine. Target: under 150 MB for both
models, so the app stays below the 200 MB cellular prompt.

**App**: a `ChapterModel` runtime replaces `ChapterGeneration`.
`ChapterWorker` keeps scheduling and checkpointing. Precedence stays publisher
→ embedded → model. Chapters now work on every supported iPhone, not only
Apple Intelligence ones.

**Ship bar** (on the review set, graded once): better than the Foundation
Models baseline on boundary F1 at ±30 s and on title rating; at least 5×
faster per hour of audio on a real iPhone; zero refusals.

## 8. Transcription model (gated)

Apple's SpeechTranscriber is on-device, about 40× realtime, and 13 MB. A
custom ASR model replaces it in the app only if it is clearly better at
something users notice. The JAX transcription work is still worth doing for
data (§6) and for the comparison post.

1. Fine-tune Whisper (small or large-v3-turbo; Flax, data-parallel on TPU) on
   podcast speech, using publisher transcripts verified as human-edited.
   Distil-Whisper's recipe is the reference.
2. Measure WER on a hand-corrected podcast test set (names, jargon, cross-talk)
   against SpeechTranscriber, plus speed and size once exported to Core ML.
3. **Gate**: ship only if WER is clearly lower on that set and the model runs
   at least 10× realtime on the Neural Engine. Or ship for one capability
   Apple's model lacks: speaker turns, or a language its locales don't cover.
   Otherwise it stays a data-pipeline tool and a blog post.

## 9. Ship and open-source

- **Source**: the new repo public from day one: Apache-2.0, data card,
  fixture corpus, crawler, training code (JAX, MaxText configs, Tunix
  scripts), eval harness, CI for the Python and Swift package tests.
- **Models**: Hugging Face model cards for the pre-trained LM, the title
  model and the boundary model, each with metrics and limits (English only).
- **Dataset**: the YouTube-Commons and VidChapters join with attribution.
  Podcast-derived data is not published.
- **App Store**: reuse ListenArc's launch work (privacy manifests, metadata
  scripts, screenshot pipeline, review notes), adapted to the new name.
  TestFlight first; submit to App Review once the chapter model passes the
  §7 ship bar.

## 10. Content

| Piece | From |
| --- | --- |
| "Pre-training a 200M spoken-language model on CC-BY transcripts with MaxText" (cost, MFU, scaling across a slice) | §4 |
| "Chapters with GRPO: a reward that is your eval metric" (Tunix) | §5 |
| "From a 31B teacher on vLLM TPU to a model on the Neural Engine" | §6–§7 |
| Colab/Kaggle notebook: boundary model on the open dataset | §7 |
| Friction logs: MaxText, Tunix, vLLM TPU, JAX to Core ML export, Cloud TPU setup | all |
| Talk: "The whole model lifecycle, ending on a phone" | all |

## 11. Decisions

| Question | Recommendation |
| --- | --- |
| App name | Pick it now: bundle ID, App Group and CloudKit container all depend on it. |
| Training on copyrighted podcast transcripts and chapters | Private training and evaluation only, as ListenArc did; never redistributed. Worth a lawyer's read before the models are published. |
| Title model base | §4 model, with Gemma 3 270M as the fallback by kill criterion. |
| Transcription | Gated (§8). |
| TPU access | Cloud TPU spot v5e/v6e, quota requested today; TPU Research Cloud in parallel. |
| ListenArc | Unchanged. The chapter models can be ported back later. |

## 12. Before the interview

| Day | Work |
| --- | --- |
| Fri Dec 4 | TPU quota and Podcast Index key; pick the name; create the repo |
| Sat Dec 5 | Fork and strip ads (§1); build and test |
| Sun Dec 6 | Crawler; first 20K chaptered episodes with publisher transcripts; splits; eval harness and the TextTiling baseline |
| Mon Dec 7 | Foundation Models baseline on Apple-ASR transcripts of the selection split; start the MaxText pre-training run (runs for days) |
| Tue Dec 8 | First boundary model in JAX on TPU; compare against both baselines |
| Wed Dec 9 | TestFlight build of the fork with the boundary model and extractive titles; public repo; first post drafted |
| Thu Dec 10 | Benchmark chart, friction log filed upstream, talk outline |

Interview demo: the fork on TestFlight making chapters for a news show that
Foundation Models refuses, the baseline comparison, the live MaxText run's
loss curve, and the teacher and GRPO plan. The App Store submission comes
after the §7 ship bar is met (expect two to four weeks), not this week.
