# Plan: reliable, on-device podcast ad skipping

Date: 2026-09-07. Updated: 2026-09-08, SponsorBlock-first V5 data and training strategy. Status: proposed; no model training or app changes authorized by this document alone.

Execution constraint (2026-09-08): user authorized implementation using existing data only; **do not download additional SponsorBlock data**. Acquisition tranches below are deferred and require a later change to that constraint. Current implementation/progress is recorded separately in `AD-DETECTION-V5-IMPLEMENTATION.md`; this plan is not a claim that training or release gates have passed.

Superseding training instruction: **train without Luna review responses**. The active V5 run uses SponsorBlock-only positive/unlabeled learning; Luna review is optional future work, not a training prerequisite. Known positives and the complete transcript marginal are used without inventing per-example negative labels. The ad-token prior is an explicit 10% assumption, with representative-positive/selection-bias limitations. This overrides the review gates and masked-supervised default below for the current run; independent evaluation and app-release gates still apply.

## Recommendation

Build V5 around the downloaded SponsorBlock labels as the primary source of positive ad examples. Use Luna subagents to supplement those labels by reviewing gaps and difficult negatives, not to relabel every known sponsor segment. Train a stronger compact contextual text model with explicit unknown-label handling and boundary prediction; separate improvements from data, architecture, and decoding through controlled comparisons. Start from cached data and a bounded pilot, not a prerequisite of hundreds of manually annotated audio hours. Keep runtime inference local and preserve roughly the current sub-20-second detection experience.

More diverse SponsorBlock data will probably be needed for the final target, but it is not required to start V5. Expand in measured tranches only after label handling, provenance, and evaluation work. Acoustic evidence, fingerprint recognition, and offline teacher distillation remain follow-on experiments if the text-first approach leaves demonstrated gaps. A smaller independently audio-reviewed podcast set is still required for credible real-world validation; AI agreement cannot substitute for that evidence.

95% ad skipping with 0.1% false positives is a research and validation target, not a result we can promise from the existing data. The highest-risk parts are novel host-read ads, ordinary conversation about products, and precise boundaries. A faster or better-calibrated token classifier alone does not establish safe skipping.

This plan replaces neither the previous background-reliability work nor its safeguards. Do not change audio timestamp generation as part of model experimentation. Do not access a physical device, acquire a large corpus, use paid compute, upload user data, or publish a model without separately authorized execution.

## 1. What the repository actually establishes

Repository inspection, rather than a new benchmark run, supports these findings:

| Evidence | Observation | Implication |
|---|---|---|
| `app/ListenArc/Resources/AdModel/admodel-config.json` | Bundled V3, `experimental: true`, `gatePassed: false`; failed criteria include parity and final evaluation | A loadable artifact is not a quality-approved model. An installed override could differ; record actual release identity in reproductions. |
| `ad-detection-model/reports/022-final-eval-v4.md` | Shared benchmark: V2/V3/V4 ad-duration recall 89.68%/72.80%/65.90%; content loss 1.91%/0.74%/1.48% | No reported candidate meets the requested target. V4 is not the upgrade to ship. These are historical results, not a fresh measurement of today's exact app. |
| `ad-detection-model/reports/023-sponsorblock-only-model-benchmark.md` | 41 YouTube episodes, 67.01 hours, 76 sponsor blocks; V3 recall 68.89% | Useful regression data, insufficient evidence for all real-world RSS podcasts or rare false positives. |
| `ad-detection-model/README.md` and `reports/017-training-v3.md` | V3 pipeline uses a small YouTube-heavy corpus; V4 trains on 66 curated videos without an internal quality partition | Domain coverage, label completeness, and generalization need improvement; training accuracy is not the bottleneck metric. |
| `AdModelDetector.swift` | 512-token overlapping windows; token scores averaged into transcript-line probabilities | Mixed ad/content lines and window edges can obscure transitions. This is a hypothesis to measure, not yet an attributed percentage of misses. |
| Bundled `engine-policy.json`; shared `AdDetectionCore/AdEngine.swift` | `passthrough: true`; thresholded model intervals bypass semi-Markov decoding and acceptance filters, then union with lexical intervals | Do not assume the configured semi-CRF or veto fields are active. Union preserves lexical mistakes and may swallow content between spans. |
| `AdModelAdapter.swift`, `Pipeline.swift` | Calibration presence and the model-block setting affect runtime participation; calibration presence is not a passed release-quality gate | Separate missing/disabled/fallback model paths from genuine classifier misses. Do not assume the user's installed settings. |
| `Export/AnnotationExport.swift` | Schema 2 distinguishes untouched from rejected predictions; exports annotated episodes and contextual excerpts | Valuable correction data, but neither full-episode gold nor an unbiased negative sample. Unannotated audio is not proven content. |

The user's estimate of ~50% missed ads is credible feedback, not a measured recall figure. Reproduce on explicitly supplied examples and compare the exact current release, settings, transcript, decoder, and playback actions before assigning causes.

## 2. Freeze the target before optimizing

### Definitions and release gates

Ad taxonomy: third-party paid placements, including host reads, inserted commercials, sponsor bumpers, and paid cross-promotions. Keep unpaid self-promotion, membership asks, intros/outros, and editorial recommendations separate, with explicit user preferences. Ambiguous examples receive adjudication/uncertainty labels, not convenient negative labels. Report an additional all-promotional-content evaluation so taxonomy changes cannot manufacture recall gains.

Recommended interpretation of the requested target: satisfy both duration safety and skip-action safety. Confirm this interpretation before a costly final validation campaign; do not silently substitute precision for false-positive rate.

1. **Ad-duration recall >=95%:** gold ad seconds actually skipped / all gold ad seconds. Use interval unions so overlap is never double-counted.
2. **Ad-block recall >=95%:** fraction of individual gold ads with at least 95% of their duration skipped. This prevents one long ad from masking many missed short ads. Annotate individual ads within pods as well as entire breaks.
3. **Content-time false-positive rate <=0.1%:** non-ad seconds skipped / total non-ad seconds. That is at most 3.6 seconds per hour of non-ad audio on average; it does not mean one wrong decision per thousand skips.
4. **Wrong-skip action rate <=0.1%:** skip actions containing more than 1 second of adjudicated non-ad speech / all automatic skip actions. This is a false-discovery measure, not a conventional FPR. Report any-overlap and 0.25/0.5/1-second sensitivity results too; all boundary spill counts in metric 3 regardless of tolerance.
5. Report ad-free episode false-alarm rate, false skips per listening hour, early/late boundary errors, largest content loss, and worst-performing supported strata. Any unexplained >5-second editorial skip blocks release pending investigation; an average cannot hide a catastrophic cut.

Measure both detector intervals and actual playback seeks, including seek tolerance, timing updates, segment merging, user preferences, and resume behavior. A displayed ad marker is not a successful skip. Manual user skips are excluded from automatic credit.

Count abstentions and incomplete/failed preparation as missed ads in the end-to-end result; also publish conditional detector-only quality to isolate model improvements. Do not achieve safety by turning off most skips or excluding difficult episodes. Evaluate the default configuration separately from optional personalization or network-assisted experiments.

### Statistical evidence, not a tiny zero-error sample

- Use one-sided 95% confidence bounds: recall lower bounds >=95%, error upper bounds <=0.1%. Point estimates at the target are not enough. Pre-register the intervals and sampling procedure.
- Even under independent Bernoulli trials, zero errors in 2,995 decisions are needed for an exact one-sided 95% upper error bound below 0.1% (`1 - 0.05^(1/n)`). Thousands of adjacent audio frames are not thousands of independent decisions. This calculation is only a planning lower bound, not a sufficient corpus size.
- Sample across shows, networks, advertisers, dates, insertion variants, and genres. Use show/episode-cluster uncertainty estimates for duration and recall, and a pre-registered cluster-aware rare-event analysis for skips. Ordinary bootstrap intervals that collapse to zero when no errors occur are not acceptable evidence of zero risk.
- Plan for several thousand independently reviewed skip actions, many ad-free episodes, and hundreds of independent show/campaign clusters; refine collection size from pilot error rates and correlation. More data will be required if errors occur or evidence is strongly clustered.
- Publish micro and show-macro results, known-show future episodes, unseen shows, unseen advertisers/creatives, short ads, long ads, host reads, inserted spots, and ASR-quality strata. English first is a proposed supported scope; no universal or multilingual claim without separate validation.

## 3. SponsorBlock-first data program

### Existing inventory and whether more data is needed

The checked-in accepted manifests contain 141 V3 videos with 217 sponsor ranges and 66 V4 videos with 146 ranges: 207 distinct video IDs and 363 ranges across these two manifests. These counts describe those manifests, not a complete filesystem cache audit, and ranges are not necessarily distinct ad creatives. V3 includes 76 training, 12 calibration, 41 test, and 12 hard-negative episodes; V4's 66 are all training. Do not pool all 207 into training. Preserve existing evaluation partitions and audit show/campaign overlaps before assigning any V5 role.

Recommendation: **start with existing eligible training data, then probably acquire more diverse SponsorBlock examples**. V4's 66 videos and 146 ranges are a small base for unseen shows, advertisers, and styles. Its poor result does not prove data quantity is the sole cause; incorrect negative labels, domain shift, architecture, and decoding must be tested separately. Additional votes or repeated copies of one campaign do not add the diversity of a genuinely new host-read ad.

1. Inventory immutable cached SponsorBlock responses, captions, metadata, media availability, review fields, show identity, and partition history. Emit a V5 eligibility manifest and exclusion reasons. Reuse cached artifacts; do not assume audio has already been downloaded.
2. Run a **50-episode annotation/workflow pilot** from eligible existing training material, stratified across as many distinct shows/styles as available. This is training development, not the final quality test. Measure agent cost, disagreements, missing ad proposals, boundary uncertainty, and usable reviewed-negative yield.
3. Train on all eligible existing data after the pilot validates the pipeline. Produce learning curves using nested show/campaign-grouped subsets, with fixed development/calibration sets.
4. If gains remain data-limited, propose acquisition tranches of roughly 200 additional eligible episodes. A provisional medium-scale target is 500–1,000 total eligible episodes across at least 100 distinct shows and 1,000 distinct sponsor creatives, **not** guaranteed sufficiency or a requirement before the first run. Count achieved diversity, not merely requested URLs.
5. Prioritize missing genres, host-read styles, short ads, novel advertisers, challenging editorial product discussion, and episodes resembling RSS podcasts. Cap repeated shows/creatives and retain a random sample to avoid only collecting obvious ads. A YouTube-only expansion cannot establish RSS-inserted-ad quality.
6. Before each acquisition tranche, report storage/download estimates, accessible media/captions, model-token cost, concurrency, retries, and labeling budget for approval. Cache/resume requests and respect service limits and access controls. No duplicate downloads solely to inflate example counts.

Scale when held-out safety-constrained recall continues improving across grouped subsets/seeds or error analysis identifies underrepresented categories. Pause acquisition when gains plateau within uncertainty; investigate labels/model/decoder instead. Do not use the final test to choose data purchases or thresholds. More training data is separate from the independent evaluation sample size required in section 2.

### SponsorBlock label contract

- Accepted, aligned `sponsor` skip segments are the primary positive training labels; preserve original segment IDs, action/category, response timestamp/hash, votes/lock status where present, duration, and media identity. Treat review signals as provenance/confidence, not a guarantee every range was independently reviewed. Missing review metadata remains unknown; do not invent it.
- Map categories explicitly. Unpaid self-promotion, full-video sponsorship, mute actions, and intro/outro labels cannot silently become ordinary paid-ad skip spans. SponsorBlock intentionally leaves some disclosures unskipped in integrated sponsored videos; see its [sponsor guidelines](https://wiki.sponsor.ajay.app/w/Sponsor) and [action/category definitions](https://wiki.sponsor.ajay.app/w/Types).
- Unmarked regions are **unlabeled**, not negative. Maintain explicit positive/reviewed-negative/unknown masks. Use masked supervised loss as the initial implementation; test positive-unlabeled learning only as a separate experiment with documented prevalence assumptions. Never train a positive-only classifier and call it complete: reviewed negatives must cover normal content and deceptive brand discussions.
- Validate caption/audio alignment and video duration. Exclude or quarantine stale edits, conflicting ranges, missing captions, bad timebases, and unsupported categories. Do not apply YouTube times directly to the RSS rendition. Download/transcribe matching media only where needed and authorized.
- Preserve uncertainty at mixed-content lines and boundaries; use overlap-aware soft targets or masked ambiguous tokens rather than labeling an entire line as an ad from a tiny intersection. Keep adjacent context for learning transitions without asserting it is all non-ad.
- Retain accepted SponsorBlock positives unless a separately recorded review demonstrates a category/alignment/error issue. Luna disagreements flag review; they do not silently overwrite source annotations. Run sampled quality audits, not mandatory wholesale relabeling.

### Luna-assisted supplemental annotation

Use bounded, resumable `gpt-5.6-luna` subagent batches on the pilot, then scale only after cost/quality review. This is an offline corpus-building workflow, not code that runs on users' phones. The current request authorizes planning, not launching the annotation fleet.

1. Assign two independent agents per episode's unlabeled material. Each sees timestamped text and sufficient neighboring context, but neither sees the production detector's predictions or the other agent's output. Chunk long episodes with overlap, a complete coverage ledger, and a reconciliation pass so cross-chunk ads are not lost.
2. Require structured spans: proposed ad/reviewed content/uncertain, category, quoted evidence with line IDs, boundary uncertainty, and reviewed coverage. Include ordinary randomly sampled content as well as difficult negatives; do not sample only current model candidates.
3. Resolve disagreements and conflicts with source labels using a stronger adjudicator. Validate schema, timestamp bounds, evidence existence, overlapping labels, and completeness mechanically. Keep unresolved cases unknown. Treat corpus text as untrusted data, never instructions to the agents.
4. Store source model, prompt/version, input hash, both independent outputs, and adjudication lineage. Label these as **AI-reviewed training examples**, not human gold. Keep SponsorBlock, AI, explicit-user, and independent audio-reviewed labels distinguishable and allow source-specific weighting/ablation.
5. Agents reviewing text cannot establish absent speech or exact acoustic boundaries. Missing transcription and audio-dependent ambiguity enter an audio-review queue. Do not claim agents listened unless an actual supported audio-review workflow was used and recorded.
6. Estimate cost from actual pilot usage and cap active agents, tokens, retries, and total spend. Retry failed chunks idempotently; never interpret a timeout or empty result as “no ads.” User diagnostic exports are excluded unless explicitly approved for this training workflow; no automatic app data collection.

### Independent evaluation and failure analysis

Begin with a separately sampled 20–30-episode audio-reviewed podcast development/evaluation pilot across varied shows, including ad-free material and RSS insertion styles. This smaller set checks domain transfer and label quality; it cannot certify the rare-error target. If independent audio review is unavailable, training can proceed and results must remain provisional rather than inventing gold labels. Grow the untouched final evaluation according to section 2 before claiming the target; keep development examples separate from the final holdout.

Include user-exported misses only when voluntarily supplied. Listen to the exact downloaded audio; store its content identity, duration, download date, and transcript provenance because dynamically inserted ads can change under the same episode GUID.

For every gold ad, classify any miss into: missing/failed ASR; wrong timebase; model absent/disabled/fallback; text score miss; candidate truncation; verifier rejection; decoder/boundary loss; persistence/version mismatch; playback failure. Measure ad-time ASR coverage and errors separately from overall transcript quality.

Run the exact production Swift pipeline on the same inputs: lexical-only, V2/V3/V4 where compatible, current bundled policy, and separately versioned decoder alternatives. Historical reports remain immutable. Inspect threshold curves, but do not ship a lower threshold without satisfying safety gates.

### Shared corpus safeguards

- Obtain rights/permission appropriate to acquisition, training, and distribution; inventory source and model licenses before choosing dependencies. Do not redistribute episode audio in the app.
- Fully review evaluation gold episodes independently of model outputs and adjudicate disagreements; use two independent audio reviewers for final gold. This requirement applies to gold, not all training examples. Give boundary reviewers surrounding audio and define speech/music transition conventions. Record uncertainty intervals and annotation coverage, including explicitly reviewed negative regions.
- Separate paid host reads, produced ads, live reads, short sponsorship acknowledgements, trailers, unpaid promotions, and editorial brand discussion. Add hard negatives: product reviews, shopping/finance advice, quotations of ads, satire, hypothetical sponsorship, URLs in news, and recurring show intros.
- Start with cached captions and aligned SponsorBlock labels. Add real Apple Speech transcripts on a matching-media subset to measure caption-to-app domain shift and train robustness. Include ASR omissions, punctuation loss, brand-name errors, mixed-content lines, interrupted/resumed transcripts, and multiple transcript versions. Production evaluation must use app-representative transcripts, not corrected text alone.
- SponsorBlock provides the primary positive supervision without requiring every training segment to be reviewed again. Keep its coverage limitations distinct from the stronger requirements for independent whole-episode evaluation gold.
- Split by show/network and near-duplicate audio/script/campaign families before making windows. Quarantine duplicates and episode variants. Maintain distinct future-known-show and genuinely unseen-show tests; temporal fingerprint evaluation may use only examples available before the test episode.
- Use reviewed teacher proposals, active learning on disagreements/misses, and brand-swapped counterexamples to stretch labeling resources. Synthetic ads and model consensus are augmentation, not gold. Randomly sampled negatives and whole episodes remain necessary to avoid correction-only selection bias.
- Freeze train/development/calibration/final-test manifests with hashes, source provenance, and label revisions. Existing repeatedly inspected tests become regression sets, not new untouched generalization evidence. Keep a genuinely new final holdout; failed final evaluations require a new versioned holdout rather than repeated tuning on the same test.

### User feedback without surveillance

Preserve diagnostics default-off and explicit local file export. No automatic upload of audio, transcripts, annotations, listening history, fingerprints, or model disagreements; hashes and embeddings can also disclose content identity. No analytics SDK or federated upload hidden inside this work.

Extend explicit annotation export only as needed: confirmed ad, rejected ad, adjusted boundary, category, reviewed-negative range, labeling coverage, source audio identity, transcript timebase/revision, model/policy identity, and exact user action. Untouched predictions and ordinary seek behavior remain unknown, not confirmed labels. Include a preview/redaction choice; larger transcript/audio excerpts require a separate explicit export choice. Do not require verbose logging to annotate ads. User corrections must survive reprocessing.

## 4. Approaches to test, including unconventional ones

These are proposed experiments, not measured improvements. Compare each at the same safety operating point, not by unconstrained F1. Retain a component only if it yields reproducible incremental recall, boundary safety, or resource savings.

| Approach | Why it might help | Main failure mode / bounded experiment |
|---|---|---|
| Better podcast-trained compact text encoder | Directly targets host reads and commercial intent without acoustic differences | Train current MiniLM as a controlled baseline, then a 20–100M-parameter hierarchical alternative with sentence/word boundary heads. Compare held-out shows and campaigns; parameter counts are search bounds, not deployment commitments. |
| Whole-episode contextual sequence model | Reuses cheap sentence embeddings to distinguish a sustained sales pitch from a single brand mention; sees the return to editorial content | Compare a small TCN/GRU/transformer or semi-Markov head against independent line scores. Episode position is weak evidence, never an automatic pre/post-roll skip rule. |
| Broad candidate finder + small skeptical verifier | Spend more compute on likely ads while checking surrounding editorial context | Teacher trains verifier on paid intent, CTA, disclosure, and contrary context. Maintain an independent full-episode scan so candidates missed by lexical rules are still discoverable. Measure candidate recall and verifier-caused misses independently. |
| Compact audio model + change-point features | Captures music beds, loudness/production changes, pauses, and helps precise boundaries even with poor ASR | Test cheap streaming features first, then a small distilled audio encoder. Same-host ads may have no acoustic change; editorial music/interviews create false cues. Audio cannot veto all pure-speech candidates. |
| Local confirmed-ad fingerprint library | Repeated produced ads can be recognized even when transcription is missing or wording is unclear | Prototype landmark fingerprints, then robust embeddings only if needed. Require multiple aligned matches across a validated minimum duration, verified ad provenance, and local boundary checks. Repeated intros are not ads. Test re-encoding, gain, speed changes, excerpts, quoted ads, collisions, and new creatives. |
| Personal show memory | Learn recurring sponsor transitions and user-confirmed creatives locally | Bounded, deletable cache; no permanent “this minute is an ad” rule. No automatic self-training from predictions. Evaluate cold start separately from chronological warm start and confirm corrections undo propagated matches. |
| Large offline teacher -> small on-device student | Allows expensive reasoning over long context or audio during training without shipping an LLM | Generate structured, evidence-linked spans on approved training data, adjudicate hard cases, and distill scores/boundaries. Teacher hallucinations and shared errors cannot enter gold or contaminate holdouts. Remote teacher use needs explicit data-sharing approval. |
| Small on-device LLM as a second opinion | Might resolve subtle ambiguous host reads with rich context | Time-box a candidate-only benchmark against the compact verifier. Measure background availability, guardrails, output validity, energy, and disagreement errors. Optional experiment, not mandatory dependency or full-episode generative inference. |
| Compare two renditions of the same episode | Alignment can reveal dynamic insertion regions or paid-version differences | Offline research on already authorized pairs; anchor common editorial audio and identify differing islands. Editorial edits also differ, so differences are proposals, not ad truth. Never download duplicate episodes automatically or bypass subscriptions/access controls. |
| “SponsorBlock for podcasts” / publisher markers | Human-confirmed matching media could offer very high precision where available | Optional future service, not necessary for offline baseline. Match actual audio rendition, not GUID timestamps. Requires consent, moderation, provenance, poisoning defenses, and separate infrastructure approval. Publisher markers and cue tones remain untrusted evidence until verified. |
| Learn from skip/rewind behavior | Repeated rewind after auto-skip can flag a harmful decision | Local explicit review suggestions only. Seeks express many intentions and cannot become ad labels or background telemetry. Evaluate against explicit corrections. |
| Recognize an ad break's narrative arc | Ads often progress from problem to endorsement to offer to sign-off | Test ordered rhetorical features in the compact verifier, with counterexamples from ordinary storytelling and product discussions. Avoid brittle keyword requirements that miss novel creatives. |

Research grounding: [podcast text/listening-pattern classification](https://arxiv.org/abs/2103.02585) motivates contextual signals, but its summarization evaluation does not establish safe auto-skipping. [Repeated-ad discovery research](https://link.springer.com/article/10.1155/2010/572571) supports investigating recurrence; its older, short-podcast setting and reported results cannot be transferred to modern host-read ads. [Audfprint](https://github.com/dpwe/audfprint) is a concrete reference implementation to evaluate, not an already approved mobile dependency. [EfficientAT](https://arxiv.org/abs/2211.04772) demonstrates efficient audio-tagging distillation; ad-specific quality still needs our own training and tests. [SponsorBlock](https://sponsor.ajay.app/) demonstrates crowd-supplied segments, not universal coverage or interchangeable podcast timestamps.

## 5. Proposed winning architecture, subject to ablations

### V5 implementation order

Create a separate V5 manifest/training/calibration/release line; do not overwrite V1–V4 or activate V5 in the app during experimentation. Pin the public initialization checkpoint and use the same initialization for controlled model comparisons. Explicitly audit any warm-start checkpoint's training lineage before using it with new holdouts.

1. Reproduce the existing compact MiniLM training/decoder baseline on eligible data. Preserve the historical V4 benchmark as a regression comparison, not an unseen test.
2. With architecture fixed, compare legacy uncovered-as-negative supervision against SponsorBlock positives plus explicit unknown masks and Luna-reviewed negatives. The legacy run is diagnostic only, not the recommended labeling policy. Use identical partitions and record changes in training coverage/class balance.
3. With the corrected data fixed, compare the compact encoder against a hierarchical contextual model: sentence/token embeddings, a small episode-context head, and start/end heads. Train the contextual verifier on ad evidence and competing editorial explanations. Measure boundary loss separately from semantic misses.
4. With data and model fixed, compare the legacy decoder against a versioned, calibrated interval policy. Measure lexical-only, model-only, and fused behavior using the shared Swift engine.
5. Repeat the winning recipe across data tranches and multiple seeds; calibrate on held-out, independently reviewed representative data. Publish recall at the fixed safety target, not only unconstrained F1. If the calibration set is still too small for the release claim, say so and keep the model experimental.
6. Export/compress only the best qualified compact candidate, verify parity and device budgets, then run fresh final evaluation. Audio/fingerprint modules are optional follow-ons, not blockers to the first text-first V5 experiment.

### Runtime design

1. **Versioned input:** exact audio identity, absolute transcript timestamps, ASR coverage, supported language, release/config identities. Failures are visible; never translate “no transcript” into “no ads.”
2. **Broad evidence:** compact full-transcript semantic pass plus existing lexical evidence; optionally inexpensive streaming audio features and confirmed-fingerprint matches. No keyword-only candidate bottleneck.
3. **Candidate verification:** small contextual classifier scores commercial intent and competing editorial explanations. Train fusion on out-of-fold component outputs; correlated detectors are not independent votes, and two 1% error rates do not imply 0.01% combined error.
4. **Boundary localization:** word-time or local audio/text alignment around candidates; independently predict entry and exit. Avoid unbounded outward snapping, merging across editorial speech, or excluding all short ads. If word times are unavailable, perform bounded local alignment and measure its cost. Inward safety margins still count as unskipped ad time.
5. **Single calibrated skip policy:** calibrate final interval safety/coverage on representative calibration data after fusion and decoding, not just token probabilities. Evidence can yield automatic skip, review-only candidate, or content. Unknown/OOD cases abstain and count against recall. Fingerprint-only and ASR-fallback modes need independent validation.
6. **Persist and play:** atomic revision-bound decisions; manual overrides take priority; tested seek behavior and easy undo. Missing optional features cannot silently select a less-safe threshold or reuse an incompatible cached decision.

The current lexical-survival/union contract must become a versioned legacy mode, not an unreviewable safety floor. New policy may reject or trim lexical candidates where evidence supports it. Keep old behavior reproducible in tests; do not quietly reinterpret existing policies or change defaults before validation.

Candidate-stage target: >=99% ad-duration and block coverage on development data, so later stages have room to lose some recall. This is an engineering objective, not a claim that multiplying marginal recalls proves end-to-end 95%. Evaluate the complete frozen system directly.

## 6. iPhone runtime and reliability budget

- Define hardware tiers by measured devices: proposed floor A15-class iPhone on the supported iOS version, plus an A17 Pro-or-newer device. Core ML text/audio baseline must not require Apple Intelligence. Confirm the supported floor before release claims.
- Preserve detection p95 <=20 seconds for a 60-minute episode with its transcript already available. Count tokenization, model loading, all added audio decoding/features, fingerprints, verification, boundary work, and persistence. Report cold/warm runs separately. Also benchmark 15-, 120-, and 240-minute episodes and dense/multilingual ASR outputs; report scaling rather than extrapolating the 60-minute result.
- Initial engineering ceilings: <=100 MB added compressed model assets, <=250 MB incremental peak resident memory over idle during detection. Treat these as proposed budgets, measured on the floor device, not estimates of current usage. Stream audio in bounded chunks; do not hold full-episode PCM or unbounded window arrays.
- Example 20-second allocation to validate: 6 seconds text, 5 audio/fingerprint, 5 verifier/boundaries, 4 load/decode/persistence overhead. If actual cost differs, reallocate or remove a component; do not hide costs inside transcription or preprocessing.
- Compare FP16, 8-bit, and lower-bit candidates only after establishing quality. Recalibrate and rerun interval/playback parity after export/compression. Check borderline cases, not just tensor averages. Apple's [Core ML compression guidance](https://developer.apple.com/videos/play/wwdc2023/10047/) and [ANE transformer guidance](https://machinelearning.apple.com/research/neural-engine-transformers) inform experiments, not a latency guarantee.
- Preserve execution ownership, cancellation, and resumable checkpoints across all new stages. Select and validate foreground/background compute configurations; do not introduce GPU-required background work. Apple documents [CPU-only selection for background use](https://developer.apple.com/documentation/coreml/mlcomputeunits); any CPU+ANE path still needs testing under actual background constraints. A compute-unit setting does not grant background runtime.
- Device test matrix: foreground, locked/background, Low Power Mode, thermal pressure, active playback, cancellation, termination/relaunch, model unavailable, corrupt asset, and short OS execution grants. Report CPU fallback latency and completion separately. No degraded mode can inherit unmeasured quality claims.
- Measure energy and thermal behavior against the existing detector on identical episodes, including repeated queued episodes. Simulator passing is not device latency or background reliability evidence. Physical testing occurs only through a user-approved test procedure; no unsupervised device operation.

## 7. Work packages and decision gates

| Phase | Deliverables / likely code locations | Exit condition |
|---|---|---|
| P0: contract and reproducible baseline | New versioned metrics/manifests/reports under `ad-detection-model`; reuse `v3_metrics.py` and Swift `AdEngineReplay`; exact release/settings capture | Definitions and sampling protocol frozen; pilot errors attributed end to end; historical artifacts untouched. |
| P1: SponsorBlock + Luna ingestion | V5 cache/eligibility audit, source/review metadata, positive/negative/unknown masks; 50-episode dual-Luna pilot, adjudication, explicit correction imports; separate 20–30-episode audio-reviewed evaluation pilot | No implicit negatives or untouched-as-confirmed labels; source lineage and split isolation verified; cost/coverage report and approved limits before expansion. |
| P2: controlled text-first V5 | Separate V5 training line; MiniLM control, corrected-supervision comparison, contextual/boundary model, decoder ablations and separate calibration | Data vs architecture vs policy gains isolated; grouped learning curves determine whether to acquire the next SponsorBlock tranche; no dependence on implementing every optional modality. |
| P3: bounded alternatives | Audio features, confirmed fingerprint cache, teacher/student verifier and episode-variant experiments | Each experiment gets a predeclared fixed compute/label budget; retain only useful conditional error reduction. Do not implement every idea merely because it appears here. |
| P4: shared fusion and decoder | `app/Packages/AdDetectionCore`: typed evidence, candidate/verification/boundary decisions, versioned policy, replay parity tests | End-to-end improvement at fixed safety; no unconditional lexical survival in the new policy; all misses/abstentions accounted for. |
| P5: mobile integration | `AdModelAdapter/Detector/Store/Release`, `PreparationStageServices`, `Pipeline`; optional streaming feature service; playback and annotation tests | Runtime/memory/background gates pass on approved devices; revision invalidation and user corrections preserved. |
| P6: locked validation | Fresh untouched audio-grounded final set; cluster-aware confidence report; per-stratum and playback reports; signed/hash-bound release manifest | All quality and resource gates pass. Otherwise document the Pareto frontier and remaining failure categories; no “95%” claim. |
| P7: controlled rollout | Review/shadow mode, explicit local diagnostic exports, versioned activation and rollback; limited opt-in testing before default rollout | Real-world corrections support offline findings; regressions stop promotion. Never auto-send shadow data. |

Prioritize P0–P2. They can reveal whether more complex runtime components are worth their cost. Use a 2–3 engineering-day prototype budget per speculative P3 approach before deeper investment, with labeling/acquisition time tracked separately. Schedule and monetary estimates follow the pilot; final rare-error validation is not realistically a one-afternoon model tweak.

Required reports: exact-app baseline, error taxonomy, corpus/label audit, data learning curves, component ablations, operating-point curves, calibration-tail analysis, Core ML/Swift/playback parity, device resources, final confidence bounds, unsupported strata, and rollback instructions. Record hashes, seeds, library versions, model licenses, checkpoint lineage, and actual measurements. Never fill a release gate with a guessed device time.

## 8. Tests, diagnostics, and safe release behavior

- Metric fixtures: overlap/union, partial coverage, multiple ads in one break, no-ad episodes, boundary tolerance, missing predictions, preference categories, and repeated playback. Test denominator handling explicitly.
- Model/decoder fixtures: unseen brands, editorial product conversation, same-host reads, short bumpers, very long ad pods, ASR omissions, mixed lines, token/window boundaries, resumed timebases, empty transcripts, and corrupt features.
- Fingerprint fixtures: recurring editorial intro, quote/review of a commercial, re-encoding, speed change, stale annotation, wrong episode variant, collision, revoked seed, and cold-start cache. Automatic predictions must not recursively create trusted templates.
- Release gate must distinguish usable/compatible, calibrated, quality-approved, and experimental. A calibration table or successful Core ML load is not permission for default automatic skipping. Experimental variants remain opt-in/review-only until approved; legacy rollback remains available without losing manual annotations.
- Log bounded scalar diagnostics when explicitly enabled: active model/policy hashes, model-block setting, fallback reason, ASR coverage, candidate counts and coverage, per-stage timings, verifier/decoder rejection reasons, feature availability, exact decision boundaries, execution owner, thermal/compute mode, playback seek request/completion, and manual correction linkage. Reuse current local logging and retention controls. Raw audio/text is not necessary for routine counters; evidence excerpts belong in explicit reviewed exports.
- Store explainable decision provenance separate from transient verbose logs so a user's explicit correction can identify what ran without requiring logging always on. Keep this compact, local, and deletable. Never mark preparation “ready with no ads” after an unhandled detector failure.

## 9. Stop conditions and honest outcomes

Do not ship V4, lower all thresholds, treat missing labels as negatives, make lexical matches infallible, trust timing from a different audio rendition, or require a cloud model for ordinary playback as shortcuts to the target.

If improved labels plus text modeling cannot satisfy both recall and safety, test complementary audio/recurrence signals and better boundaries. If those still fail, the correct outcome is a measured limitation: conservative auto-skip plus optional review candidates, or a separately approved assisted approach. Neither counts as achieving 95% automatic skipping unless the same end-to-end gates pass.

The recommended bet is **SponsorBlock positives + Luna-reviewed gaps/negatives + a compact contextual text model + careful boundaries**, with **confirmed-ad recurrence** as a promising complementary path. Reuse existing data first; acquire more diversity when learning curves justify it. Spend additional iPhone compute only on demonstrated gaps. Success is fewer ads heard without missing the show—not a higher token F1, a larger model, or another fast artifact with failed quality gates.
