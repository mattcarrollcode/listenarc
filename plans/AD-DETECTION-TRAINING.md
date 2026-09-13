# Next-generation on-device ad detection: training plan

Date: 2026-09-12. Updated: 2026-09-13. Status: first existing-data model trained,
integrated into the app, and bundled-model simulator tests passed. The broader
research program is not represented as complete. Results and limitations:
`ad-detection-model/reports/PRODUCTION-MODEL.md`.
This supersedes the archived V5/model and acquisition plans. The fresh corpus is
the source of truth; do not revive the deleted training pipeline or old checkpoints.

## Execution authorization update

The user explicitly authorized training with the existing corpus and integration
into the app now, documenting missing data rather than blocking on acquiring it.
This supersedes the review/new-data and app-replacement authorization gates below
for this delivery. It does not establish the 95%/0.1% performance claims. The 54
quarantined captures remain excluded, existing group splits remain unchanged, and
browser captures are weak labels under `configs/weak-label-policy-v2.json`, not gold.
All processing stays local. Physical-device testing, external release publication,
new source downloads and automatic telemetry are not part of this authorization.

First-delivery scope: train local, whole-episode, and percentage-aware heads over
a frozen BERT encoder; finish the percentage run and choose among these completed
candidates using validation only. Rich timestamp ablation, repeat-seed experiments,
encoder fine-tuning and R4/R5 remain follow-up research, not first-integration gates.
The optional `training/campaign.py --research` retains the broader head comparison.
This prioritizes the user's request to integrate a trained model now without
representing the entire research program below as completed.

## Outcome and scope

Improve real-world skipping of complete ads and multi-ad breaks. The user clarified
that current detection takes about FIVE seconds and transcription dominates total
preparation time: spend more inference compute when it materially improves accuracy.
Neither five nor twenty seconds is a mandatory cap for the new model. Target
95% ad-time recall and at most 0.1% legitimate-content time skipped. These are release
goals, not promised results or metrics already established by this dataset.

Build the preparation/review tools, training pipeline, evaluation, Core ML export,
and reproducible reports. No more SponsorBlock or transcript acquisition is needed
to start. No cloud uploads, paid compute, API labeling, new device access, app model
replacement, release, or commercial redistribution without the relevant authorization.
Keep local processing and source attribution; source rights remain a release gate.

## 1. Pin the starting point and establish baselines

Source: `ad-detection-model/data/training/latest.json`, currently build
`078c80e601d93254c0d04f889959ae25183695922daa064dda87aa650ab000c1`.

| Prepared tier | Train | Validation | Test | Total |
| --- | ---: | ---: | ---: | ---: |
| Exact-timed positive/unlabeled | 92 | 7 | 2 | 101 |
| Browser weak-label review | 800 | 110 | 50 | 960 |
| Quarantine | 42 | 5 | 7 | 54 |

The 11 unresolved IDs have been excluded with recovery copies and tombstones.
Do not resurrect them. All 1,115 downloaded episodes are retained, not all approved
for fitting. Browser captures have whole-second starts and null cue ends; most
lack confirmed track provenance/completeness. No verified negative set exists.

Before training:

- Run source and prepared-data audits; record hashes and exact package versions.
- Inspect the current bundled model, tokenizer, thresholds, and preprocessing in
  `app/ListenArc/Sources/AdModel/AdModelDetector.swift`,
  `app/ListenArc/Resources/AdModel/`, and `app/Packages/AdDetectionCore/`.
- Freeze that model/engine as the benchmark without altering the app bundle.
- Create local run manifests: dataset hash, split hash, code revision/dirty diff,
  seed, configuration, dependency lock, hardware, elapsed time, and resume checkpoint.
- Confirm local training hardware. Pin the proposed encoder checkpoints only after their
  weights/license, tokenizer and Core ML conversion path are verified. Do not infer
  installed accelerators or authorize paid compute.

Acceptance: audits pass; existing model can be replayed; a deterministic smoke
training run saves and resumes with equivalent outputs.

## 2. Make the browser corpus usable without inventing certainty

Create a versioned review manifest; never silently change original captures or their
`training_accepted` fields. Each decision includes reason, evidence, reviewer/tool
version, and source hashes. Do not require thousands of Luna reviews as a prerequisite.

Automated local checks:

- Validate beginning/end observations, row ordering, suspicious gaps, repeated text,
  parser artifacts, and presence of speech around every retained sponsor interval.
- Infer text language with a pinned local language identifier across beginning,
  middle, end, and ad regions. Record this as inferred language, NOT proof the
  original track was English. Flag mixed/low-confidence examples.
- Separate text-content suitability from exact temporal-boundary suitability.
  A high-confidence English-text inference plus clean mechanical checks may qualify
  a capture for weak text training under the NEW explicit policy, while original
  track provenance and completeness remain unknown. Do not promote it to gold.
- Inspect all 54 quarantined cases by reason. Repair only demonstrable parser or
  metadata issues; stale annotations or genuinely incomplete text stay excluded.
  Never shift all SponsorBlock times to force an apparent match.
- Review a small stratified sample (initially 30 episodes) and every ambiguous
  promotion decision. Provide a local review interface showing transcript context,
  source annotation, uncertainty, and proposed decision. No automatic external LLM calls.

Before enabling browser fitting, write and approve `weak-label-policy-v2.json` with
explicit promotion criteria and review results, then regenerate a new hashed build.
Do not just flip `review_weak_training_enabled` in the existing build. If reviewers
are unavailable, continue exact-data engineering experiments and report their limits.

Label policy:

- Unmarked text stays unknown, not a negative example.
- Exact cues entirely within annotated sponsor intervals supply stronger positives.
- Browser interior starts supply weak positives only; use the existing ten-second
  margin as a starting hypothesis and compare 5/10/20-second margins on development
  data. Retain null ends and lower weights; short ads may have no eligible interior.
- Preserve entire episodes for context but mask uncertain boundaries in boundary
  loss. Never synthesize duration using the next row's start.
- Real reviewed non-ad passages become an explicitly sourced hard-negative tier;
  pseudo-labels remain distinguishable from human-reviewed labels.

Acceptance: every episode has a reproducible include/review/quarantine decision;
training loaders enforce it and preserve provenance and uncertainty.

## 3. Design evaluation before optimizing against it

The prepared split has 37 connected groups, including one with 632 episodes.
Its exact-timed test set has only TWO episodes. It is not a credible release benchmark.

Inspect why the giant group formed: shared shows/channels, duplicate text, and repeated
24-word ad scripts. Remove an edge only if evidence demonstrates a grouping false
positive, not to make the split balance convenient. Preserve the current split as a
reproducible historical baseline. Any new split gets a new version before fitting.

Create two separate evaluation tracks:

1. Show-held-out generalization, grouping related channels/episodes and campaigns.
2. Unseen campaign/time generalization within familiar shows, with explicit disclosure
   that this does not measure unseen-show generalization.

No tokenizer adaptation, pseudo-labeling, teacher training, vocabulary fitting,
threshold selection, or repeated inspection may use final-test content. Allocate
development calibration data separately; use group-aware cross-validation for small
development sets. Do not dismantle real campaign groups to inflate test diversity.

Initially review 30 complete episodes across at least 10 independent show groups,
subject to availability: 15 development/calibration and 15 locked test. Select before
looking at model outputs, and include ad-free episodes, host-read ads, consecutive ads,
editorial brand discussion, outros, and unusual ad placement. This is an initial
debugging benchmark, not sufficient certification of 0.1% false-positive performance.
Expand the reviewed set based on confidence intervals and observed error diversity.

Use audio only where lawfully available and authorized. Transcript-only review can
judge text classification, but cannot provide precise playback-boundary ground truth.
For real-world release evaluation, obtain an approved small set of podcast audio with
the app's own transcription output. YouTube captions/SponsorBlock times cannot be
assumed aligned with RSS editions. No new bulk audio download is implicit in this plan.

Define metrics over unions of intervals to avoid double counting:

- Ad-time recall = ad seconds skipped / all true ad seconds.
- False-positive time rate = legitimate seconds skipped / all legitimate seconds.
- Also report false skips/hour, episode fraction with any false skip, ad-instance
  recall, full-break coverage, onset delay, ending overshoot, and remaining ad seconds.
- Report metrics per show, ad type, episode length, ASR quality, and cold-start show.
- Show clustered uncertainty by episode/show. Never treat correlated seconds or
  overlapping windows as millions of independent trials. Define a sample-size stopping
  rule from pilot variance before claiming the 0.1% target.

Acceptance: written rubric, reviewed development set, sealed test manifest, independent
non-ad labels, and interval-metric tests. Without these, report proxy metrics only.

## 4. Train whole-episode, timestamp-aware detectors

Decision: build a hierarchical episode model as the main candidate, and benchmark
it against local-only and long-context alternatives. A short-window 4–6-layer model
is NOT the assumed winner. The previous model's reported five-second runtime leaves
headroom to spend on accuracy; parameter count and short latency are not objectives
by themselves. Architecture choice remains an experiment, but implementation choices
and the experiment order below are fixed.

### Main candidate H: local text + global episode sequence + time

Use `google-bert/bert-base-uncased` as the initial 12-layer text backbone. Pin the
weight/tokenizer revision and license in the run manifest. This is an approximately
110M-parameter starting point, not an assertion that BERT is the best encoder.
[Checkpoint documentation](https://huggingface.co/google-bert/bert-base-uncased).

1. Tokenize the entire transcript, preserving a mapping from each token to its
   original transcript row. Encode 512-token chunks with stride 384. Average the
   overlapping token representations, then mean-pool tokens into one vector per
   original row. Include all rows; padding is masked. A very long row may span chunks.
   This bounds text-encoder memory WITHOUT limiting the detector to a local window.
2. Project the 768-dimensional row vector to 256 dimensions. Add a 32-dimensional
   time-feature MLP projection and project the concatenation back to 256.
3. Feed the ordered row sequence through a four-layer bidirectional Transformer:
   width 256, eight attention heads, feed-forward width 1024, dropout 0.1. This
   episode-level network sees all row vectors at once for episodes up to 2,048 rows.
   It can connect ads several minutes apart and distinguish transitions into/out of
   ad breaks. Bidirectional context is valid because detection follows transcription.
4. For longer episodes, use 1,024-row blocks with 128-row overlap plus up to 256
   evenly time-binned episode-summary vectors as context in every block. Summary
   vectors are pooled from the entire episode's text embeddings. Record use of this
   path and evaluate long-episode behavior separately; never truncate the episode.
5. Predict per-row ad probability and start/end boundary scores. Add a text-only
   local probability head to retain direct ad evidence. Boundary loss is masked
   unless the supervision actually supports the target.

Hierarchical modeling is a mechanism for combining local language with document
structure, not proof of ad-detection superiority. Here it is adapted to row-level
sequence labeling, rather than a single document class.
[Hierarchical modeling reference](https://aclanthology.org/N16-1174/).

### Position inputs — percentage first, raw timing as an experiment

Primary position feature: fraction through the episode, `p=t/T` (0–1 internally,
equivalent to 0–100% for display). Relative progress may generalize across episode
lengths better than an absolute timestamp; this is a hypothesis to test, not assume.
Keep absolute timing available as a separate ablation, not a required production
input. Unknown/invalid total duration gets a missingness mask, never fabricated progress.

For row start `t` and episode duration `T`, supply:

- Fraction through episode `t/T`, remaining fraction `1-t/T`.
- Scaled `log1p(t)`, `log1p(T-t)`, and `log1p(T)`: five minutes into a
  ten-minute episode differs from five minutes into a three-hour episode.
- Distances to 0%, 25%, 50%, 75%, and 100% of duration; eight fixed radial-basis
  position features distributed across the episode. These make potential start,
  midpoint and end patterns learnable without imposing that those locations are ads.
- Difference from the previous observed row start, clipped at 120 seconds plus a
  missing/gap indicator. This is a caption-start gap, NOT an inferred silence interval.
- Relative row order and timing-source/missingness indicators. Exact cue duration
  is optional with its own missingness mask; coarse durations remain unknown.

Use real original timestamps and duration from the same video, both in training
and inference. Never use SponsorBlock annotations, distance to a TRUE ad, sponsor
UUIDs, or gold ad counts as inference features. Any distance-to-predicted-ad feature
must come from inference or out-of-fold train predictions, not gold labels.

Fit normalization on training only. Drop absolute position features for 25% of
training episodes, and train a text-only local head in parallel. Evaluate beginning,
middle, end and off-pattern positions separately. Time-only predictions cannot
initiate skips without local or contextual semantic evidence. The hypothesis that
ads concentrate exactly at the midpoint must be tested: it is not an established
fact for all podcasts or this corpus.

### Fixed comparisons

All neural comparisons use the same approved examples, sampling, label masks,
development data and decoder unless a row explicitly changes one component.

| Run | Architecture / change | Question answered |
| --- | --- | --- |
| R0 | Current bundled model and engine, unchanged | Actual baseline |
| R1 | BERT-12 local row scores, no episode context or time | Does a stronger text encoder alone help? |
| R2 | H with global sequence context, no absolute/relative time inputs beyond row order | Does episode context recover adjacent ads? |
| R3a | R2 plus percentage through episode (`t/T`) only | Does relative progress improve words and episode context? |
| R3b | R3a plus the remaining numeric time features listed above | Do raw timing and richer position features add value beyond percentage? |
| R4 | Best of R2/R3a/R3b with second-pass boundary/context refinement | Is extra inference compute worthwhile? |
| R5 | Longformer-base-style 4,096-token sparse-attention encoder, stride 3,072, row pooling plus time head | Does longer direct token interaction beat hierarchy? |

R5 uses a pinned pretrained compatible checkpoint chosen during dependency setup;
record its size, conversion support and backbone differences. This is an architecture
comparison, not a perfectly controlled context-only ablation. Its overlapped chunks
do not by themselves provide whole-episode context; disclose that difference.
[Longformer mechanism and reference implementation](https://github.com/allenai/longformer).

Run R1, R2, R3a and R3b on seed 17 first, then R4/R5. Keep percentage and/or the
additional time inputs only if they improve held-out development results at the
same false-positive budget; if neither helps, use R2 without them. Run R5 with the
winning position-feature configuration for the architecture comparison.
Repeat the two best candidates on seeds
29 and 43. Also run cheap position-only and always-ad/never-ad baselines to expose
dataset shortcuts. Ablate position dropout and the weak-data contribution on the
winning architecture only; do not create a combinatorial architecture search.

### Training recipe and loss

Implement in PyTorch with AdamW, weight decay 0.01, gradient clipping 1.0 and 10%
warmup followed by linear decay. Start with effective batch size four episodes,
gradient accumulation/microbatching as needed. Cache frozen-backbone embeddings for
the first two epochs; train sequence/time/score heads at 1e-3. Then unfreeze the
upper four text-backbone layers for up to six epochs at 2e-5; new heads use 1e-4.
Stop after two epochs without development improvement. Checkpoint every epoch and
every 100 optimizer steps, including RNG/sampler/optimizer states. Recompute embeddings
once the encoder is unfrozen; never train against stale cached representations.

The loss is:
`L = L_nnPU_exact + 0.25 * L_weak_positive + L_reviewed_binary
     + 0.2 * L_boundary + 0.2 * L_local_text`.
Each term is averaged over its eligible examples and omitted when none exist.
The local text head uses the same PU/reviewed-label rules, not unknown-as-negative.
Average episode contributions before balancing show/campaign sampling. Treat 0.25
as the fixed initial weak-label weight, and compare 0.1/0.5 only for a finalist.

Unknown rows are the unlabeled mixture for PU risk, not supervised non-ad targets.
Estimate the class prior from reviewed training/development data; until that exists,
run exploratory priors 0.02/0.05/0.10/0.20 and report sensitivity, with no calibrated
real-world probability claims. Do not derive the prior from observed SponsorBlock
coverage: selective annotation and sponsor-qualified episode selection bias it.
[Non-negative PU objective](https://arxiv.org/abs/1703.00593) is a useful starting
method, not a solution to nonrepresentative labels.

Use the approved exact training split immediately for pipeline tests. Expand training
to weak-policy-approved browser episodes in the versioned training split, not the
whole corpus. The numerical recipe does not override section 2's provenance gates.
Near-boundary coarse rows and all uncertain boundary labels receive zero boundary
loss. Definitive boundary-negative targets require reviewed evidence; an unmarked
gap does not certify the absence of an ad transition.

## 5. Spend inference on complete breaks and precise boundaries

The best of R2/R3a/R3b first produces a complete episode score sequence. R4 then rereads neighborhoods
around candidate boundaries and ambiguous intervening passages; it is not restricted
to classifying high-confidence ad interiors.

Implement R4 as a second 512-token contextual pass centered on predicted transitions,
with up to 120 seconds of neighboring transcript on either side subject to token
capacity. Use original row mapping and global episode summary vectors. Cap at 32
candidate neighborhoods per hour; merge overlapping neighborhoods. Train its proposal
inputs from out-of-fold first-pass predictions on training groups, never perfectly
placed ground-truth proposals. Evaluate the entire pipeline so missed proposals
count as misses. Record cases capped out by the compute limit.

Decoder calibration is explicit:

- Sweep entry thresholds 0.50/0.65/0.80/0.90/0.95 and continuation thresholds
  0.20/0.35/0.50/0.65, constrained to continuation <= entry. Scores must be calibrated
  on development data before interpreting them probabilistically.
- Sweep maximum gap bridge 0/3/5/10 seconds. A gap is bridged only when contextual
  semantic ad scores meet continuation threshold and no reviewed-calibrated strong
  non-ad evidence intervenes. Preserve a text-evidence gate for new ad starts.
- Boundary refinement may move up to 30 seconds per edge, only where row evidence
  supports it; compare with zero refinement. Position priors alone cannot expand.
- Do not require a silence between two ads: consecutive sponsors can be one skip
  interval. Report both ad-instance and whole-break coverage.
- When real end timing is unavailable, output uncertain row boundaries for offline
  review; do not manufacture exact-time recall or skip duration from coarse captions.

Choose decoder settings on calibration data by maximum ad-time recall subject to
the false-positive budget, then fewer false-skip events, then latency. If no setting
meets the budget, label the model experimental instead of silently relaxing the goal.
Maintain explicit regressions for late starts, one-of-three ads, normal episode
introductions, sponsor discussion in editorial content, and ad-free midpoints/outros.

### Other approaches and the decision for this round

- Audio + text could improve music/voice-change and boundary detection. Do not invent
  audio features from timestamp gaps. Current corpus is transcripts only: implement
  the numeric-feature interface now, but defer audio training until a separately
  authorized aligned audio subset exists.
- Sponsor-script retrieval may cheaply find repeated campaigns. It can be a train-only
  auxiliary feature later, but not a substitute for unseen-campaign testing. No
  retrieval from held-out transcripts.
- A large generative model can be an offline train-only teacher if R1–R5 plateau;
  do not ship a generative segmenter by default or incur API costs without approval.
- Reinforcement learning is not the next step: there is no reliable reward stream.
  Learn from explicitly exported, reviewed user annotations in later versioned
  supervised/weak-label runs, not automatic updates on users' devices.

These are deliberate scope decisions based on available data, not assertions that
the excluded architectures could never win.

## 6. On-device viability early, compression late

Before long training runs, convert a randomly initialized/small trained candidate
with the intended architecture and run tokenizer/logit parity fixtures. Pin supported
Core ML Tools, PyTorch, deployment target, shapes, and tokenizer assets.

After selecting accuracy candidates, compare FP16 with supported quantization or
palettization on the actual model and target hardware. Compression may trade accuracy,
size, latency and power differently; measure rather than assume smaller is faster.
[Apple's Core ML optimization guidance](https://apple.github.io/coremltools/docs-guides/source/opt-overview.html).

Measure complete detection time, including tokenization and interval decoding, on
matched 30/60/120-minute transcripts. Exclude download/transcription from that metric
but report end-to-end preparation separately. Compare median/p95, cold/warm loads,
peak memory and thermal behavior against the current engine. Benchmark uncompressed
accuracy candidates before eliminating them for speed. Use a PROPOSED 60-second p95
budget for a 60-minute episode and 120 seconds for a 120-minute episode on the agreed
modern iPhone; these are experiment budgets, not user-approved release limits or
measured performance. Also report 15/30/60/120-second accuracy/latency trade-offs where
available. Record download, transcription, and detection durations separately so the
user can judge the actual preparation-time increase. Do not pick a faster model if
a slower candidate materially improves ad skipping within the accepted budget.
Use existing local replay tools first; physical-device access requires authorization.

Acceptance: correct conversion, reproducible tokenization, toleranced probability
parity and no material interval regressions, target-device performance evidence.
Do not replace the bundled model merely because export succeeds.

## 7. Delivery and release gates

Planned additions under `ad-detection-model/`:

- `configs/`: pinned model, data policy, sampling, loss, decoder and experiment configs.
- `review/`: local quality/evaluation review schema and tooling.
- `training/`: dataset loader, train/resume, PU loss and context-head modules.
- `evaluation/`: split audit, baseline replay, interval metrics and calibration.
- `export/`: Core ML conversion and parity tooling.
- `reports/`: dataset decisions, experiment comparisons, evaluation and device results.
- `releases/<candidate>/`: immutable checkpoint/config/tokenizer/hash bundle, model card,
  known limitations, approved thresholds, and rollback instructions.

Each stage requires unit/integration tests: no excluded-ID resurrection, no split
leakage, correct unknown masks, null coarse ends, no held-out self-training, deterministic
resume, union-based metrics, all-negative episodes, consecutive ads, boundary errors,
and export/tokenizer parity. Run source audits after preparation changes.

Select thresholds solely on development/calibration. Evaluate the sealed test once
for each preregistered finalist, record failures, and create a new future holdout if
test-informed changes are made. Release only with evidence that recall improves and
false skips stay within the agreed budget, plus sufficiently narrow uncertainty to
support any numerical claim. Otherwise deliver an experimental model and state the gap.

Production replacement additionally requires rights review, approved device testing,
explicit deployment authorization, and rollback. User feedback remains local unless
explicitly exported; do not introduce automatic telemetry or reinforcement updates.

## Execution order and required outputs

1. **Data and baseline:** run audits, freeze R0 replay, implement row/token/time mapping
   and group-safe loaders. Output `reports/01-data-baseline.json` and parity tests.
2. **Implement H:** add the 12-layer backbone, 256-wide episode Transformer, numeric
   time branch, long-episode path and heads exactly as specified. Run one exact-data
   smoke epoch and export each component. Output resumable checkpoint and parity report.
3. **Enable eligible weak data:** apply the versioned review policy and produce the
   train-only promotion list. Keep quarantined/test data excluded. Build the initial
   reviewed calibration/test subset; if human review is unavailable, proceed with
   exploratory training but explicitly block calibrated performance claims.
4. **Train R1/R2/R3a/R3b:** use the fixed schedule/seed above. Output per-run checkpoints,
   losses, PU-prior sensitivity, row scores and episode-level proxy/reviewed metrics.
5. **Train R4 and R5:** implement proposal refinement and long-context comparator;
   compare against H. Repeat two finalists with seeds 29/43 and run the listed ablations.
6. **Calibrate and benchmark:** run the explicit decoder grid, fixed-test evaluation,
   and authorized device benchmarks. Output an accuracy/latency frontier and selected
   checkpoint/thresholds, or a clear no-release result if none passes.
7. **Package:** produce the model/tokenizer/config/hash bundle, reproducible replay
   report and rollback instructions. Do not change the app bundle without approval.

Do not substitute another planning exercise for these steps. Unknowns are tested by
the specified comparisons. The best architecture is the measured winner, not an
assumption; 95%/0.1% claims still require representative independent evaluation.
