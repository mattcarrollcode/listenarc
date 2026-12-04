# The ad model on TPUs: pre-training, post-training and serving, shipped on an iPhone

Status: superseded the same day by [FORK-TRANSCRIPTS-AND-CHAPTERS](FORK-TRANSCRIPTS-AND-CHAPTERS.md), then by [EPISODE-STRUCTURE-MODEL](../EPISODE-STRUCTURE-MODEL.md), never started. Its training-spec §11 amendment and launch-plan fast path were reverted with it.
Originally proposed December 4, 2026. Written for a Developer Relations interview
(Google, AI Compute Enablement: Cloud TPU, JAX, PyTorch, MaxText, Tunix, vLLM),
but every phase must also leave ListenArc better or leave an honest negative
result. Nothing here relaxes the [training spec](../../ad-model/training-spec.md),
the human32 rule, or the release gates.

## 0. The story in one paragraph

ListenArc ships a 149M-parameter timed ModernBERT that finds ads in on-device
transcripts. It was fine-tuned in PyTorch on one rented A40 (16 minutes and
$0.13 per epoch) and is 290 MB on the phone, which trips iOS's cellular
download prompt. This plan moves the whole lifecycle to Cloud TPU: port the
existing fine-tune to TPU twice (TorchTPU and JAX), post-train an open
Gemma 4 teacher with Tunix, serve it with vLLM TPU to produce soft labels,
distill a student small enough to fall under the 200 MB prompt, and ship it in
the public App Store release with the source on GitHub. Each step produces a
reference implementation, a friction log and a post.

How each phase maps to the role:

| Job requirement | Where it is shown |
| --- | --- |
| JAX or PyTorch on TPUs/GPUs, distributed training, hardware acceleration | §2 port (TorchTPU and JAX/Flax NNX, sharded over a v5e-8/v6e-8 slice), GPU vs TPU benchmark |
| Pre-training | §5 domain-adaptive continued pre-training of the student encoder |
| Post-training (fine-tuning) | §3 Tunix LoRA SFT of the Gemma 4 teacher; optional GRPO with the grading metric as reward |
| Inference (serving) | §4 vLLM TPU batch labeling with logprobs; §6 Core ML/Neural Engine on device |
| Open source, community content | §1 public repo; §7 posts, notebooks, talk, Hugging Face model card |
| "User Zero", friction logs, bug reports | A friction log per phase, filed upstream as issues (§7) |
| Ownership, influence without authority | Upstream issues/PRs, and shipping to real users through App Review |

## 1. Make the repository publishable (do first)

The current repository cannot be made public as it is.

- **Copyrighted text is in history.** `ad-detection-model/corpus-backups/`
  (tracked, 376 MB) holds third-party podcast transcripts; `results/`
  (4.5 GB, includes the tokenized window cache) and `runs/` derive from them.
  The launch plan already says the training data stays private.
- **Labels came from OpenAI's `gpt-6-luna`** (`provenance/protocol.json`).
  OpenAI's terms (read December 4, 2026; not legal advice) let you own the
  output, but the Services Agreement §3.3(e) bars using it to build models
  that compete with OpenAI. Its carve-out for classifiers holds only "if these
  models are not distributed or made commercially available to third parties".
  The Usage Policies (effective November 20, 2026) also bar supplying labels
  for models "intended as alternatives to or substitutes for OpenAI models or
  services", even if you never train the model yourself. The ad model does the
  same job the labeling model did, and the app distributes it. So the question
  covers the shipped model as well as any published labels. Do not publish
  the labels. Get a lawyer's read before the public release, or relabel
  (decision in §8). Which agreement covered the labeling run (API under the
  Services Agreement, or a consumer ChatGPT/Codex plan) changes the answer;
  the consumer terms have no classifier carve-out at all.
- **No license file.**

Steps:

1. Publish a **new repository with fresh history** (not a visibility flip of
   `mattcarrollcode/listenarc`): export `git archive main` minus
   `ad-detection-model/corpus-backups`, `ad-detection-model/results` (keep the
   small JSON receipts and metrics only after reading each one),
   `ad-detection-model/data`, `runs`, `.secrets`, `.env`, and anything under
   `brand/` that is not ours to share. Keep this private repo as the working
   one, or move work to the public one and keep data in a private submodule.
2. Scan the export: `gitleaks detect`, a grep for feed URLs, show names and
   episode GUIDs in every kept JSON, and a size check.
3. Add `LICENSE` (Apache-2.0 matches ModernBERT and Gemma 4), `NOTICE`,
   `CONTRIBUTING.md`, and a `DATA.md` data card: what the corpus is, its size,
   how it was labeled, why it is not released, and the human32 exposure caveat.
4. Ship a **tiny fictional fixture corpus** (a few hand-written episodes in the
   real schema) so `corpus.py`, the tests and a one-step training smoke run work
   for anyone who clones. Never train a shipped model on it (training spec §1).
5. CI on GitHub Actions: the Python fast tier and `corpus.py` on the fixture.
   Native tiers stay local.
6. Decide on weights: the IPA already distributes the Core ML model; a
   Hugging Face model card (base + timed heads, metrics, limits, English only)
   is the DevRel-standard way to publish it.
7. Say clearly in the README that this is a personal project, not affiliated
   with Google or Apple.

## 2. Port the existing fine-tune to TPU (the core demo)

Goal: reproduce `timing-v1` on TPU, measure it, and document every rough edge.
Same data, roles, recipe (`predeclared-recipe.json`), seeds and selection;
compare on **development roles only**.

**2a. TorchTPU** (least code). Run `text_ads.train` unchanged where possible on
a v5e/v6e VM through TorchTPU (open-sourced October 2026; check the current
supported TPU generations first). Record every change needed: device helpers
in `text_ads/runtime.py`, SDPA/attention, bf16 vs fp32, `torch.compile`,
checkpoint save/load, dataloader. This is the friction log a PyTorch user
moving from GPU actually needs.

**2b. JAX / Flax NNX** (the deeper port). `text_ads/jax/`: ModernBERT encoder
with the three token heads and timing features, loading the same pinned HF
revision; Optax AdamW with the same schedule; `jax.sharding` with a
data-parallel mesh, then FSDP over the slice so the same code scales; Orbax
checkpoints that keep the existing identity-checked resume contract.

Parity before training: forward logits on the same windows match PyTorch
(tolerance as in training spec §9); one optimizer step matches within
tolerance; the overfit and shuffled-label controls (`text_ads.proof`) pass.

Export: convert the JAX weights back to the HF PyTorch layout and reuse
`export_coreml` and the FP16 comparison unchanged, so the app contract and
Swift parity tests are untouched.

**Benchmark table** (the most shareable artifact): A40 baseline (0.068 s per
window, 12,903 windows per epoch, $0.13 per epoch), TorchTPU and JAX on the
same TPU type: windows/s, MFU, time to first step (compile), cost per epoch
on spot and on-demand, development metrics with seed spread. Report what the
numbers do not show: this is a small workload where compile time and input
pipeline matter more than peak FLOPs.

Done when: a JAX-trained timed model is within the timing-v1 seed spread on
the selection role, exported, and the FP16 comparison passes.

## 3. Post-train a Gemma 4 teacher with Tunix

Goal: a larger, more accurate labeler that can teach a smaller student.

- Model: Gemma 4 (Apache-2.0). Start with E4B for cost; try 26B-A4B or 31B if
  E4B is not clearly better than the encoder on development roles.
- Task format: a transcript window as numbered sentences with `[mm:ss]` time
  markers (keeps the timing signal the baseline depends on); the target is one
  label token per sentence (`A`/`C`). One forward pass then gives a
  per-sentence ad probability from the label-token logprobs, which is what
  distillation needs.
- Training: Tunix LoRA SFT on the training role only, sharded on TPU.
- **Cross-fitting**: train four teachers on show-disjoint folds of the 800
  training episodes; each labels only its held-out fold. In-sample teacher
  labels would just echo the hard labels.
- Selection and calibration: development roles only. The teacher is never run
  on human32 for selection.
- Stretch: Tunix GRPO with a reward built from the grader (`text_ads.evaluate`
  interval metrics on the window), weighted heavily against wrongly skipped
  content, mirroring the release gates. Report against SFT honestly.

Needs a training spec amendment allowing cross-fitted teacher soft labels (drafted as §11, then reverted with this plan).

## 4. Serve the teacher with vLLM TPU

- Batch offline inference with vLLM on TPU (`tpu-inference`; check the
  support matrix for the chosen Gemma 4 size) over every training-role window,
  returning label-token logprobs.
- Write soft labels to `runs/<id>/teacher-labels/`, content-addressed, with a
  receipt (teacher checkpoint hash, fold, vLLM and tpu-inference versions).
- Measure throughput, cost per 1,000 episodes, prefix-caching effect, and
  compare against Tunix's own sampler and GPU vLLM if time allows.
- Optional, needs a separate decision (§8): label an unlabeled pool of new
  transcripts. Those must come from Apple's SpeechTranscriber (the app's ASR),
  not Whisper, or the student learns the wrong transcript distribution.

## 5. Pre-train and distill the on-device student

**Student**: a smaller ModernBERT-recipe encoder (candidates: the Ettin
encoders, about 17M to 68M parameters; verify license and Core ML export
first). Target under 100 MB at FP16, below the 200 MB cellular prompt, and
faster per window on the Neural Engine.

**Pre-training (domain-adaptive)**: continued masked-language-model training
of the student on training-role transcript text in JAX on TPU (plus the
unlabeled pool if approved). Hypothesis: spoken-transcript domain helps a
small encoder more than a large one. Kill criterion: drop it, and write it up
as a negative result, if it does not beat no-pre-training by more than the
seed spread on the selection role.

**Distillation**: per-word loss = hard-label BCE + KL to the cross-fitted
teacher probabilities, plus the existing start/end heads. Tunix's distillation
trainer targets LLMs; if it does not fit an encoder token classifier cleanly,
write a small Optax loop and file the gap as feedback.

**Selection, freeze, grade**: as the training spec says. One frozen candidate
gets one human32 grade. It ships only if it meets every release gate in
training spec §8 (at least as good as timing-v1) and the FP16 comparison
passes. If not, timing-v1 stays and the post is about why.

## 6. Ship it

- **App**: the new model goes through the same Core ML export, FP16
  comparison, Swift shipping-path check and `grade.py shipping-run`. Measure
  setup, Neural Engine compile, seconds per window and memory on a real iPhone
  ([AD-MODEL-NEXT §1](../AD-MODEL-NEXT.md), still open) for both models; that
  before/after is the on-device inference part of the story.
- **App Store 1.0 ships timing-v1 before the interview** (fast path below).
  The student follows as 1.1 through the normal TestFlight cycle.
- **Source**: the public repository from §1, tagged `v1.0.0` at the release
  commit, with the model card and the TPU reference code added as they land.

### 6a. App Store fast path (1.0 this week)

App Review usually takes one to two days, so submit by Monday, December 7.
This overrides [APP-STORE-LAUNCH.md](../APP-STORE-LAUNCH.md) where they differ
(recorded in its §0):

| Launch plan item | Fast path |
| --- | --- |
| Beta exit criteria (§8: two weeks at 50+ testers) | Waived. A two-day public TestFlight build to friends is the smoke test. |
| Sync qualification (§3, needs a second iPhone) | Ship 1.0 **without Device sync**: a `DeviceSyncFeatureFlag` (like `ModernBERTFeatureFlag`) hides it; backup stays. Remove sync from the listing, site and privacy text. This also skips CloudKit schema promotion. Sync returns in 1.1 (or as MeshSync). |
| Seller (§7, open) | **Individual** (immediate). An LLC needs a D-U-N-S number, which takes one to two weeks. Switching later means an app transfer. |
| Device testing (§4) | Minimum: clean install and upgrade from TestFlight, prepare and skip an ad, background preparation overnight once, CarPlay and Watch playback, VoiceOver pass on the main screens. Measure the model on the phone at the same time (AD-MODEL-NEXT §1). |
| Ad-model terms question (§1 above) | Must be answered before submitting, since 1.0 distributes the model. |

Order:

1. **Sat**: sync flag off, listing/site/privacy text updated, `verify.sh all`,
   `scripts/release.sh`; open the public TestFlight link.
2. **Sat–Sun**: the device minimum above; fix only blockers.
3. **Sun**: push `main` (deploys the site), `asc_metadata.py --apply
   --screenshots`, App Privacy, Accessibility Nutrition Labels, price (free),
   US-only availability, email forwarders, review notes.
4. **Mon**: submit the last TestFlight build for App Review with **manual
   release**. Publish the source repository (§1) the same day.
5. **On approval**: release (phased over 7 days), tag `v1.0.0`, switch the site
   to the App Store badge, post the launch.

If review rejects it, fix and resubmit. The interview then shows the
public TestFlight link and the submission.

## 7. Content and community (written as each phase lands)

| Piece | From |
| --- | --- |
| Post: "Moving a real PyTorch fine-tune from GPU to TPU: TorchTPU vs JAX" with the benchmark table | §2 |
| Colab/Kaggle notebook: the JAX port on the fixture corpus, runnable on a free or small TPU | §2 |
| Post: "A Gemma 4 teacher for a 50M-parameter on-device model: Tunix, vLLM TPU, distillation" | §3–§5 |
| Friction logs, one per tool (TorchTPU, JAX/Flax, Tunix, vLLM TPU, Cloud TPU setup), filed as GitHub issues or PRs | every phase |
| Hugging Face model card(s) | §1, §5 |
| 20-minute talk outline and slides: model lifecycle from TPU pod to Neural Engine | all |
| Short social threads with one chart each | §2, §5, §6 |

A friction log entry records: goal, exact commands, versions, what was
expected, what happened, time lost, and the fix or workaround.

## 8. Decisions needed

| Question | Options |
| --- | --- |
| OpenAI-derived labels (§1) | Lawyer's read before 1.0 (recommended) / relabel the 1,000 episodes with Gemma 4 on vLLM TPU plus human review of a sample, which removes the dependency and makes the labels publishable, but is a new corpus version and a new campaign. |
| New unlabeled transcripts | No (recommended for now: distill on the existing 800) / yes, collected with Apple's ASR, with a provenance and copyright review. Training spec §11 still forbids them. |
| Public repo shape | Fresh-history public repo (recommended) / keep private, publish only `ad-detection-model` code. |
| Publish weights | Hugging Face model card (recommended) / only inside the app. |
| TPU access | Cloud TPU spot v5e/v6e on a personal project (start the quota request now) / TPU Research Cloud (slower approval) / Kaggle or Colab TPUs for notebooks. |

## 9. Before the interview (about five working days)

The full plan is several weeks. The release runs alongside the TPU work; TPU
jobs fill the App Review wait.

| Day | Release (§6a) | TPU and content |
| --- | --- | --- |
| Fri Dec 4 | Ask about the labeling terms (§1) | Request TPU quota; start the fresh-history export and fixture corpus (§1) |
| Sat Dec 5 | Sync flag, text, TestFlight build, public link | §2a TorchTPU run, first friction log |
| Sun Dec 6 | Device minimum; metadata and site | §2b JAX forward/step parity |
| Mon Dec 7 | **Submit for App Review**; publish the source repo | Full JAX epoch; benchmark table |
| Tue–Wed | Answer review questions; release on approval | §3 Tunix LoRA SFT of Gemma 4 E4B on one fold, development metrics |
| Thu | Launch post | First TPU post (§2) published; talk outline |

Interview demo: ListenArc on the App Store skipping an ad on the phone, the
public repository, the GPU-vs-TPU benchmark table, one friction-log entry that
became an upstream issue, and the teacher/student plan with its kill criteria.
