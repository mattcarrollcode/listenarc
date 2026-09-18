# Podcast ad detection: complete breaks, precise skips, preserved conversation

Implementation status (2026-09-17): the [quality workflow](../ad-detection-model/quality/README.md)
now provides the corpus/review/evaluation/training tools, experimental span decoder,
versioned boundary-model and contextual-verifier app integration, measured word timing,
train-only teacher/distillation tools, release gates and correction UI. A weak-label
boundary training experiment completed and was rejected because edge error worsened. The full research program
is **not complete**: the imported 103-episode corpus has zero independently audio-reviewed
gold records, so supervised production training, E2–E7 results, physical-device
qualification, comparative leadership and rollout remain outstanding. See the workflow
status table for implemented capabilities and remaining work.


Date: 2026-09-17. Status: implementation in progress; research qualification blocked on reviewed data.

This is the next quality program after the V6 first delivery described in
`AD-DETECTION-TRAINING.md`. Preserve that document and the production delivery
report as history. The workflow records completed proxy experiments separately from outstanding gold evaluations.

**Recommendation:** build a detector that finds an ad, reconstructs its complete
span, and verifies the skip against surrounding conversation. Invest first in
audio-grounded labels and playback evaluation, then train the model end to end.
Use the existing model as a baseline and candidate generator while doing this.

The initial deployment target is English podcasts, on-device and usable offline,
with background preparation and no dependency on a cloud model. “Best in the
world” becomes a claim to earn on independently reviewed, blind comparisons;
English-only evidence cannot establish superiority across all languages.

## 1. What the current implementation actually does

Inspected at commit `dcee0c9`, including the shipped model configuration.

| Finding | Implication for the reported failures |
| --- | --- |
| The shipped `engine-policy.json` sets `passthrough: true`. `AdEngine.thresholdedModelIntervals` accepts contiguous rows above one threshold. | An obvious commercial middle can be accepted while a conversational opening or closing falls below threshold. |
| The operating threshold is 0.95 in raw model scores, approximately 0.8133 after the release's PU transform. | High confidence in an individual row is being used to decide an entire skip boundary. These scores are not verified probabilities. |
| Pass-through bypasses the semi-Markov decoder and duration/single-line gates. Lexical candidates are unioned into the output. | Isolated model spikes and lexical mistakes can survive. Changing the model threshold alone will not fix every source. |
| `EpisodeHead.boundary` exists, but `episode_scores` drops its outputs and training optimizes only episode/local PU classification losses. | There is no trained boundary predictor in the delivered system. Merely exposing the existing head would expose untrained predictions. |
| BERT is frozen; only the episode/context heads were trained. | The language representation has not been adapted end to end to podcast advertising and its hard negatives. |
| Weak browser positives exclude ten seconds near annotation edges; outside text is unknown, not reviewed negative. | Boundary supervision is missing, and distinguishing an ad-like sentence from real dialogue is inadequately supervised. This is a plausible contributor, not a demonstrated causal result. |
| Training used 1,061 episodes, but evaluation is incomplete-label, row-level proxy scoring. Only two held-out episodes have exact cue timing. | Existing metrics cannot establish false-skip rates, complete-break recall, or accurate playback boundaries. Exact caption timing is also not gold ad-boundary annotation. |

Sources in this repository:

- `ad-detection-model/reports/PRODUCTION-MODEL.md`
- `ad-detection-model/training/{model,run,evaluate,calibrate}.py`
- `app/Packages/AdDetectionCore/Sources/AdDetectionCore/AdEngine.swift`
- `app/ListenArc/Resources/AdModel/{engine-policy,admodel-config}.json`

These mechanisms fit the symptoms. Confirm attribution on actual failing episodes:
the user report alone does not tell us whether a specific error came from ASR,
the neural model, lexical rules, interval fusion, or player seeking.

## 2. Define success in listening terms

Optimize **complete ad removal subject to strict conversation-preservation
constraints**, rather than maximizing row accuracy or incomplete-label F1.
The figures below are proposed targets, not existing results or guarantees.

| Metric | First substantial quality release | Longer-term leadership target |
| --- | ---: | ---: |
| True ad seconds removed / all ad seconds | ≥95% | ≥99% |
| Complete-break success | ≥90% | ≥98% |
| Legitimate-content seconds skipped / legitimate seconds | ≤0.05% | ≤0.01% |
| False-skip events per listening hour | ≤0.05 (one per 20 hours) | ≤0.01 (one per 100 hours) |
| 95th-percentile absolute start and end error, reported separately | ≤2 seconds | ≤0.5 seconds |

Definitions and safeguards:

- A complete-break success removes at least 98% of a true break, leaves no
  contiguous audible ad fragment longer than one second, and cuts no more than
  0.5 seconds of editorial content at either outer boundary. Check audible joins
  as well as timestamps. Report complete misses separately; do not hide them by
  computing boundary errors only on matched predictions.
- A break groups consecutive ads; an individual ad is a separate annotation.
  Editorial speech between ads remains content, even inside a broader commercial
  section. Do not score an episode-long skip as successful break coverage.
- Score unions of actual skipped intervals. A false-skip event is a distinct
  skip that removes editorial speech; report both any overlap and overlaps above
  one second to expose tiny alignment errors and severe interruptions separately.
- Count sub-second clipping in the content-time metric. Also report worst episode,
  p95 residual ad time, episode fraction with false skips, short-ad recall, and
  separate early-start/late-start/early-end/late-end distributions.
- Select thresholds on a calibration set. Require confidence bounds, clustered
  by show/episode, and slice floors agreed before viewing final results. Aggregate
  gains cannot conceal a regression on host reads, ad-free shows, or unseen shows.
- A small benchmark cannot certify rare errors. As a rough independent-Poisson
  illustration, zero false skips in 300 hours gives an upper 95% event-rate bound
  of about 0.01/hour. Podcast errors cluster, so actual requirements may be larger;
  use pilot variance and show diversity to set the final sampling requirement.

Evaluate at matched false-skip budgets and publish the full tradeoff curve.
This reveals whether a candidate genuinely improves boundaries or simply skips more.

## 3. First milestone: identify and repair the immediate failure modes

Build an audio/transcript review and replay tool before tuning the engine.

1. Assemble 30–50 recent error cases spanning late starts, early endings, both,
   isolated dialogue false positives, lexical false positives, and missed ads.
   Keep them as a development challenge set, not a representative accuracy sample.
2. Independently sample complete episodes, including ad-free ones, before seeing
   model predictions. Start a 100-episode pilot: 50 training, 25 development, 25
   sealed test, grouped to avoid show/campaign leakage. Adjust counts if real
   groups prevent that exact allocation; do not split a group to meet a quota.
3. Freeze the exact downloaded audio hash, duration, transcript, ASR version,
   model release, decoder policy, predicted rows, lexical proposals, persisted
   intervals, and actual player seek positions. Never match solely by episode GUID:
   dynamic ad insertion can produce different audio for the same episode.
4. Review each stage separately. Include punctuation loss, long transcript rows,
   partial transcription, timing drift, missing speech, and seek tolerance errors.
5. Replay cached model scores with the current policy, a bidirectional hysteresis
   decoder, and the existing semi-Markov decoder. The old decoder's priors and
   veto rules are experimental candidates, not automatically correct defaults.

The first decoder candidate uses high-confidence seeds, then expands both backward
and forward with a lower continuation threshold and local context. It permits
brief low-scoring material inside a coherent ad, but stops at supported content
transitions. Calibrate expansion windows, continuity penalties, and duration priors
on development data. Use time-based constraints rather than assuming every ASR row
is the same length. Apply identical verification to lexical-only proposals.

For isolated short proposals, compare a duration-aware penalty and surrounding
context verification. A genuine five-second sponsorship must remain detectable.
Do not solve false positives by deleting every short ad, requiring every ad to have
a coupon code, adding fixed padding to all detections, or lowering one threshold
globally. Each of those can trade one reported failure for another.

Deliverable: per-error attribution, replayable examples, a measured decoder
comparison, and an optional independently releasable policy improvement only if
the content-preservation constraints pass. No quality gain is assumed in advance.

## 4. Build the data advantage

The existing YouTube/SponsorBlock corpus remains useful weak supervision. The
decisive new asset is fully reviewed **RSS podcast audio with the app's own ASR**.
Never transfer a YouTube timestamp onto an RSS edition without verified alignment.

Scale from the 100-episode pilot to approximately 1,000 gold episodes across at
least 100 shows; use learning curves to decide whether the next investment is more
shows, more examples, or better modeling. A planning allocation is 600 train / 150
development / 100 calibration / 150 locked test, subject to real group structure.
Expand sealed evaluation exposure if uncertainty remains too large for the gates.

Annotation protocol:

- Label every ad and every content region in each gold episode. Include the
  conversational setup when it belongs to the sponsored pitch, promotional
  narrative, offer, call to action, disclaimer, and ad sign-off. Resume content
  at the actual editorial return. Listen across each boundary, not just to keywords.
- Distinguish paid host reads, produced spots, sponsorship acknowledgments,
  network promos, self-promotion, editorial recommendations, quoted ads, and
  ambiguous content. Default automatic skipping targets paid ads; separate promo
  types preserve the option to change product policy without relabeling everything.
- Mark uncertainty intervals at ambiguous boundaries and record disagreements.
  Use a second reviewer for all evaluation episodes and all ambiguous training
  cases; adjudicate disputes. Keep uncertainty visible in both training and scoring.
- Build explicit hard negatives: product reviews, brand discussions, interviews
  with founders, hypothetical pitches, jokes, quoted commercials, ordinary URLs,
  discount discussions, and sentences immediately before/after genuine ads.
- Label short real ads alongside short false positives. Include multi-ad pods,
  same-speaker transitions, missing musical cues, long storytelling ads, and ads
  where ASR mangles the brand or URL. Sample beyond the top-chart collection.
- Mine model disagreement, uncertain boundaries, and user corrections for training.
  Keep a random representative stream for calibration/evaluation; a collection
  consisting only of failures gives misleading prevalence and false-positive rates.

Hold out shows, related channels, duplicate audio, and campaign/script families.
Maintain separate unseen-show, unseen-campaign, and future-time test tracks.
Audit cross-split near duplicates. Any retrieval/fingerprint store used during
evaluation must contain only information available before the test episode.

Do not convert unmarked weak data into negatives or invent word timings. Preserve
source provenance, existing quarantines, and explicit unknown labels. New training
sources should have documented permitted uses; no corpus uploads are needed for
the proposed local workflow.

## 5. Model architecture: propose, segment, verify

### A. High-recall candidate generation

Fine-tune the text encoder and episode model jointly on supervised gold labels,
with lower-weight PU/weak losses for the existing corpus. Compare the current BERT
baseline with a modern longer-context encoder; ModernBERT is a concrete candidate,
not a predetermined winner. Check Core ML conversion and device memory early.

The model sees preceding and following conversation and whole-episode context.
Preserve token/word mappings so one coarse ASR row need not be entirely ad or
entirely content. Predict ad/content labels plus start/end scores and ad subtype.
Train these heads explicitly; do not export the current untrained boundary head.

Use supervised classification, start/end localization, and segment losses on gold
audio. Mask uncertain boundary regions or use soft targets over their accepted
ranges. Oversample boundaries and hard negatives during fitting, then calibrate
on natural prevalence. Estimate PU prevalence from reviewed data and test its
sensitivity rather than treating the current assumed 5% as established fact.

### B. Complete-span segmentation

Decode a coherent sequence with learned transitions and soft duration priors.
Represent both individual ads and breaks. Train a second pass around proposals
to select complete start/end positions from surrounding context, initially testing
30/60/120-second context ranges. Strong editorial evidence can split a break.

The first pass must remain high recall: a verifier cannot recover an ad that never
becomes a candidate. Measure candidate recall separately and use an independent
whole-episode proposal pass for ads missed by the seed threshold.

### C. Span verification and boundary refinement

Train a verifier on proposed spans plus their context: is this an actual promotion,
is ordinary speech being removed, and do both boundaries belong to this ad?
Use out-of-fold proposals for training so the verifier learns realistic misses and
false positives, not only perfectly centered gold spans.

Separate confidence that an ad exists from confidence in its boundaries. Return
uncertainty per boundary. When a proposal remains ambiguous, abstain from an unsafe
automatic skip and include its missed ad time in the recall score. Abstention must
not become a way to make precision look good while leaving most ads untouched.

Add audio features incrementally: speech/music/silence, speaker changes, acoustic
embeddings, production changes, and repeated audio fingerprints. Use them as
supporting evidence; same-host ads may have no acoustic transition, and ordinary
dialogue can contain music or speaker changes. Test whether they add value beyond text.

Align words to the exact audio near candidate boundaries, then refine to an
appropriate speech/word boundary. Measure alignment error independently, and avoid
snapping to a nearby pause if doing so cuts speech. Include actual player seek
behavior in the final timing tests.

### D. Larger teacher, efficient on-device student

Once gold labels exist, evaluate a stronger offline ensemble or long-context
teacher. It may propose labels and explain disagreements for review, but its
output is not gold. Distill span, boundary, and verification behavior into the
deployable model. Train teachers only on permitted training data; no test examples
in prompts, retrieval, pseudo-labeling, or teacher tuning.

Compare teacher and student at identical false-skip budgets. Compression is accepted
only if it preserves listening metrics and Core ML parity. Quantization and a
smaller encoder come after quality, not as constraints that predetermine the winner.

## 6. Experiment order and stop rules

| Order | Controlled comparison | Decision it answers |
| --- | --- | --- |
| E0 | Frozen shipped app, model-only, lexical-only, and fused output | Where do the errors originate? |
| E1 | Same cached scores: pass-through vs hysteresis vs semi-Markov | How much can decoding repair without retraining? |
| E2 | Same backbone: PU-only vs gold + weak data + hard negatives | Does supervision fix dialogue false positives? |
| E3 | Frozen vs fine-tuned encoder; then alternate encoder | Does a better representation materially help? |
| E4 | Classification-only vs trained boundaries + second pass | Does explicit segmentation recover full ads? |
| E5 | Without vs with span verifier | Can short false positives fall without losing short ads? |
| E6 | Text-only vs text/audio; with vs without fingerprints | What helps same-host, produced, and repeated ads? |
| E7 | Teacher vs student and compression variants | How much quality reaches the phone? |

Keep the data split, operating budget, and evaluation code fixed per comparison.
Use multiple seeds for finalists and paired episode/show comparisons. Record model,
data, decoder, calibration, and ASR versions together. Stop experiments whose
incremental quality gain does not justify device cost or maintenance burden.
Retire a test set into development if repeated error inspection influences design;
replace it with a newly sealed test before another leadership claim.

## 7. On-device delivery and the correction loop

- Preserve sequential, cancellable inference and resumable background preparation.
  Benchmark cold/warm execution, peak memory, energy, thermal behavior, and p50/p95
  latency on the oldest supported iPhone and a current device. Include long episodes.
- Spend more inference time if it produces a material quality gain. Set an actual
  device budget after profiling; existing Mac timing is not an iPhone SLA. Profile
  optional audio refinement separately and reuse existing decoded audio/features.
- Extend Python/Core ML/Swift parity to all new outputs and final skip decisions,
  especially cases near thresholds. Test word alignment, ASR row resegmentation,
  missing audio features, invalid timing, and long-episode block seams.
- Version persisted detection artifacts by transcript, audio asset, model, and
  policy. Upgrade stale automatic results without overwriting user corrections.
  Keep one complete known-good release available for rollback.
- Run candidate predictions in shadow mode against a reference; advance to a
  controlled beta only after offline gates. Evaluate real audible joins, including
  playback on the Watch, rather than checking only rendered timeline markers.
- Add lightweight corrections: “not an ad,” “missed ad,” “starts earlier/later,”
  and “ends earlier/later,” with immediate local undo. Store exact asset identity
  and context. User-initiated export can supply training cases; ordinary manual
  seeking is ambiguous and must not automatically become an ad label.
- Periodically sample new episodes and campaigns to monitor drift. Fix recurrent
  errors through reviewed data and regression fixtures, not an ever-growing brand
  blacklist. Require explicit opt-in for any future remote feedback collection.

## 8. Work packages, resources, and next actions

Planning estimates assume one focused ML/app engineer, access to an appropriate
training machine, and annotation help. They are effort estimates, not promised
calendar dates; measure training throughput and annotation speed during the pilot.

| Work package | Initial effort estimate | Reviewable output |
| --- | --- | --- |
| Error audit, review tool, playback metrics, decoder experiments | 1–2 engineer-weeks | Attribution report, pilot benchmark, measured E1 candidate |
| Gold-data pipeline and first supervised/boundary model | 2–4 additional engineer-weeks plus annotation | Versioned labels, E2–E4 comparisons, trained boundary outputs |
| Verification, audio experiments, teacher/student | 3–6 additional engineer-weeks | E5–E7 results and selected phone candidate |
| Device qualification, blind comparison, controlled rollout | 1–2 additional engineer-weeks | Parity/device report, release decision and rollback bundle |

Annotation is a separate substantial investment. At roughly one audio hour per
episode and 1.5–3 review hours per audio hour, 1,000 episodes imply approximately
1,500–3,000 first-pass reviewer hours, plus second review/adjudication. Treat these
as budget assumptions to replace with measured pilot throughput. Active learning
reduces redundant training review; it cannot replace complete blind evaluation.
Price compute only after profiling candidate runs; this plan starts no paid jobs.

First implementation sequence:

1. Freeze V6 and build an end-to-end replay manifest for exact audio assets.
2. Implement the annotation schema, review tool, and interval/listening metrics.
3. Collect the user's failure examples and independently sample the pilot corpus.
4. Label the first development batch, test decoder alternatives on cached scores,
   and establish baseline confidence intervals.
5. Train explicit boundary and supervised-negative objectives, then compare fine-tuning.
6. Expand labels according to measured errors and learning curves; add verification
   and audio only through the controlled comparisons above.

Suggested implementation homes: `ad-detection-model/review/` for annotation tools,
`ad-detection-model/training/` for objectives and evaluation, existing benchmark
replay tooling for comparisons, `AdDetectionCore` for shared decoding, and the app's
`AdEpisodeAdapter`/transcription pipeline for exported boundary and alignment data.
Keep manifests and small regression fixtures in version control; large audio and
model artifacts remain content-addressed external/local artifacts.

## 9. How to substantiate “best”

Benchmark the current release, serious reproducible research baselines, and
available competing podcast ad-skipping systems on the same exact audio assets,
with default settings and matched operating points where controls exist. Record
product/model versions, unsupported cases, and access limitations. Do not compare
headline metrics from different datasets or claim to beat inaccessible systems.

Use blinded reviewers for audible skip joins and publish aggregate metrics,
uncertainty, show/campaign coverage, annotation rubric, and reproducible evaluation
code. Release benchmark assets only where their terms permit it. Refresh a future
holdout after deployment. Extend to each new language with native review and
separate gates rather than extrapolating English results.

Success is a sustained, demonstrable lead in complete ad removal at a very low
conversation-loss rate on unseen shows and campaigns, within real phone constraints.

## Research grounding

- [Reddy et al., EACL 2021](https://aclanthology.org/2021.eacl-main.99/) studies
  podcast extraneous-content detection using text and listening patterns. Its task
  includes more than paid ads and evaluates summarization benefits, so it does not
  establish precise automatic-skip boundary performance.
- [Wolf, 2025, Identifying Advertisements in Podcasts](https://www.inf.uni-hamburg.de/en/inst/ab/lt/teaching/theses/completed-theses/2025-ma-wolf.pdf)
  reports manually annotated podcast audio, text/audio experiments, and unsuccessful
  transfer from its YouTube-derived dataset. This supports testing domain shift and
  multimodal input here; it does not prove either is the cause or solution in ListenArc.
- [ModernBERT paper](https://arxiv.org/abs/2412.13663) describes an 8,192-token
  encoder and broad classification/retrieval evaluations. It motivates an encoder
  ablation; podcast accuracy and Core ML device suitability remain our experiments.
