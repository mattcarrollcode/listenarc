# Next step: train the structure model on the 822 labeled episodes

Status: §2–5 done, December 6, 2026: the first trained model beats
timing-v1 on human32 ads except complete breaks; results in
[the first-run report](../ad-model/2026-12-06-structure-model-first-run.md).
Next: the app integration (`encode` FP16 on the GPU) and the report's "Next" list. This continues
[One episode-structure model](EPISODE-STRUCTURE-MODEL.md) from where the
[full labeling run](../ad-model/2026-12-05-structure-labeling-run.md) left
it: 822 episodes have voted chapters and no more labeling is planned. Owner
time: the 15-minute TestFlight check only. TPU spent so far: about $23 of
$100.

## 1. What we have, and what we decide not to chase

| Set | Episodes | Use |
| --- | --- | --- |
| Voted chapters (`method: vote`) | 822 (653 train, 81 selection, 88 calibration) | Full chapter targets |
| All-ad episodes | 2 | Ad targets; nothing else to label |
| Greedy answer only | 1 | Dropped: no vote fractions to weight it |
| Prose answers on v6e (31K–56K tokens) | 139 | Ad targets only (§2) |
| Too long for any TPU (82K–99K tokens) | 28 | Ad targets only |
| human32 | 32 | Ad grading on its manual labels, as today |

**Not doing now** (each could be revisited after the first trained model, see §7):
- **Relabeling the 139 on v5p.** That is about $5–10, but v5p was unavailable for five hours
  on December 5. Waiting on it would block training.
- **The second pass on low-agreement episodes** (plan §2 step 7). Training
  weights chapter starts by vote fraction, so disagreement already lowers a
  boundary's weight. If evaluation shows weak boundaries, run it on the
  episodes under 31K tokens on v6e.
- **Gemma 4 labels for human32.** Ads are graded on human32's manual labels,
  and the chapter proxy uses the selection role instead (§5).

## 2. Build `structure-corpus-v1` (local, no TPU)

A new `structure_labels.corpus` module writes
`ad-detection-model/data/structure-corpus-v1/`. Like `data/`, it is
git-ignored, with a tracked backup archive in `corpus-backups/`.

- **Per word**:
  - the chapter type (7 classes);
  - a chapter-start target (1 at a voted start, weighted by its vote fraction; 0 elsewhere);
  - a link to its chapter's title.
- **Per chapter**: `type`, `first_word_id`, `last_word_id`, `title`, `source`
  (`corpus` for ads, `gemma4` otherwise), `votes`.
- **Episodes without chapter labels (the 167)**: ads come from the corpus
  annotation, and every other word is "not ad, type unknown". Training uses
  them only in the ad-versus-rest part of the type loss; the start and title
  losses are masked. So the ad side still trains on all 992 episodes, and the
  long episodes are not lost to it.
- **Held out of training** as the chapter evaluation set: the 10 reviewed
  pilot episodes (train role) and the 9 labeled publisher-chaptered episodes
  (6 train, 3 selection). That leaves 637 train, 78 selection and 88
  calibration episodes with chapters, plus the ad-only ones.
- **Roles stay** the v1 800/100/100 split. Nothing moves between roles.
- **Checks**, enforced when building:
  - every ad chapter matches the v1 annotation exactly, word for word;
  - chapters cover every word with no overlaps;
  - every content chapter has a title;
  - a `SHA256SUMS.json` inventory and a manifest that records the queue hash,
    model, prompt variant and vote settings of the labels it came from.
- **One report**: chapters per hour by type, title lengths, vote-fraction
  distribution, and duration and role coverage of the chapter-labeled episodes
  against all episodes. The labeled ones skew short (median 0.78 h against
  1.33 h for the unlabeled), so §5 reports metrics by duration.

## 3. Prepare the base model (local)

1. Download `google/t5gemma-2-270m-270m` at a pinned revision. Check that the
   Gemma terms were accepted on Hugging Face; if not, that is a one-click step
   for you.
2. Drop the vision encoder. Prune the vocabulary to about 32K tokens, chosen
   from the tokens actually used in the v1 transcripts plus a YouTube-Commons
   English sample. A round-trip test re-tokenizes held-out transcripts with
   the pruned vocabulary, and should lose less than 0.1% of tokens.
3. Load it in JAX from the safetensors and check that its logits match the
   PyTorch reference on a few windows.

## 4. Core ML export spike (local; the riskiest step, before any training TPU time)

On the pruned, untrained model:
- one `.mlpackage` with `encode` (2K-token window plus timing features to
  type and start logits) and `decode_title`;
- the attention rewritten in an ANE-friendly layout;
- FP16, then int4 palettization of the linear layers.

Measure it in the simulator and on the Mac: compile, outputs against JAX
within tolerance, and model size. Neural Engine placement and background
timing need a real iPhone 15 Pro Max. That is a device run, done only when
you ask for it.

If the export fails, use the plan's fallback: an Apache-2.0 encoder-decoder
of about 150M parameters, pre-trained from scratch.

## 5. Train and evaluate

1. **Proof controls** on the Mac's CPU with a tiny config: overfit one batch,
   and a shuffled-label control, as `text_ads.proof` does today.
2. **Continued pre-training**: optional and gated.
   - About 2B YouTube-Commons tokens on a v6e-4, about $11–15.
   - Keep it only if the selection-role metrics beat the unadapted model by
     more than the seed spread.
   - Skip it if the schedule slips more than a day.
3. **Fine-tuning sweep**: 20 runs on a v6e-1, about $24.
   - **What varies**: learning rate, loss weights and window size, then three
     seeds for the winner.
   - **Loss**: type cross-entropy (ad-versus-rest only for the 167), start BCE
     weighted by vote fraction, and title cross-entropy.
   - **Selection** on the selection role; decoder priors fit on calibration.
   - **TPU choice**: the v6e failure was in vLLM's Gemma 4 serving, not in
     training, so v6e is fine here. Every session still checks its first steps
     (finite loss, falling on the proof batch) before running on.
4. **Evaluation** (reporting only):
   - **Ads on human32** against timing-v1: recall, content wrongly skipped,
     and false skips per hour. Graded once per frozen candidate.
   - **Chapters** on the 19 held-out episodes: per-type F1 and boundary F1 at
     ±30 s.
   - **Proxy**: the selection role against Gemma 4's votes, labeled as a
     proxy.
   - Every metric is also split by episode duration (under 1 h, 1–2 h, over
     2 h), because the chapter labels skew short.
   - **Titles**: Gemma 4 judges them blind against Foundation Models v4 on
     selection-role episodes, about $1 on v6e (all under 31K tokens).

## 6. Budget and schedule

| Work | TPU cost |
| --- | --- |
| Spent: pilot, full run, retry | about $23 |
| Continued pre-training (optional) | about $11–15 |
| Fine-tuning, 20 runs | about $24 |
| Title judging | about $1 |
| Headroom (reruns, preemptions) | about $15 |
| **Total** | **about $74–78** |

The schedule is one day behind the main plan. The vocabulary pruning and the
export spike planned for Saturday move to today.

| Day | Work |
| --- | --- |
| Sun Dec 6 | `structure-corpus-v1` and its report; T5Gemma 2 download, strip and prune; start the export spike |
| Mon Dec 7 | Finish the export spike; JAX model and proof controls; continued pre-training if on time |
| Tue Dec 8 | The 20 fine-tuning runs |
| Wed Dec 9 | Core ML export of the winner, int4; `StructureModel` in the app; skip by type |
| Thu Dec 10 | TestFlight (**you**: 15 minutes on your phone); evaluation report |

Every TPU session follows §2 of the main plan: the VM deletes itself when its
work is done, the bucket is copied and deleted, and the project is checked to
be empty. For overnight runs, the guard script from the labeling run is
promoted into `structure_labels` (or a shared `tpu` helper) instead of living
in a run folder.

## 7. After the first model

- Relabel the 139 long episodes on v5p, and fold them in when retraining.
- Make a minimal reproduction of the v6e long-prompt failure and file it
  upstream; it belongs in the interview's friction log.
- Run the second pass if boundary F1 on the held-out episodes is weak.
