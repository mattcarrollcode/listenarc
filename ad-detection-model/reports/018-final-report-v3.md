# V3 final report

**Recommendation: do not ship.** Final gate status: **fail**.

## 1. B0

B0 is measured with V2 emissions through `engine-v1` at policy hash `a0479bd370ec222a4d74c9c070f8dd3f32c0a04396488b716cab81dca8bebb0c` and frozen split `31a7dba01b613a2209bd296531aac92b07bc79d3018a9f3190e8ff79c759b8f7`.

- Ad recall: 0.8968
- Content loss: 0.0191
- Sub-60-second miss rate: 0.0000
- Hard-negative time FPR: 0.0400
- Per-line ECE: 0.0205

B0's nine registered curve points were identical because the original bridge swept `decode.enterThreshold`, which is inert in semi-CRF mode. The claimed report was not rewritten. Future/final curves use `acceptLogOdds=logit(p)` and base blocks always use the unmodified policy.

## 2. Frozen test set

The frozen set has 45 episodes and 89 ad blocks, against a preregistered target of 75. It combines four audio-verified podcast episodes with independently labelled SponsorBlock podcast episodes. The scale was chosen to make a five-point paired change less dependent on one block; episode-paired uncertainty is preferred over a claim of exact power.

## 3. Training

The registered V3 run completed and produced the checkpoint at `models/minilm-v3`; completion is evidenced by the saved training metadata and its full optimizer-update count.

- Epochs completed: 3/3
- Train windows: 2046
- Development windows: 1061
- Optimizer updates: 192.0
- Best epoch: 3
- Best development loss: 0.1204476866
- Best development ad-token F1: 0.8608407146
- Final training loss: 0.0555709265
- Optimizer: adamw_torch
- Train statistics: {'negativeWindows': 1023, 'partitionCounts': {'hard_negative': 297, 'train': 1749}, 'positiveTokenRate': 0.23570119856874286, 'positiveTokens': 226799, 'positiveWindows': 1023, 'sourceCounts': {'hard_negative': 297, 'podcast': 1006, 'youtube': 743}, 'validTokens': 962231, 'windows': 2046}
- Development statistics: {'negativeWindows': 865, 'partitionCounts': {'dev': 1061}, 'positiveTokenRate': 0.09554818688914454, 'positiveTokens': 49418, 'positiveWindows': 196, 'sourceCounts': {'podcast': 1061}, 'validTokens': 517205, 'windows': 1061}

## 4. Architecture and regime

MiniLM-L12-H384 token classification initialized from the frozen V2 checkpoint; two token classes; 512-token windows with 256-token stride; token probabilities pooled to exactly one line probability. SponsorBlock boundaries receive ten-second loss masks. Sub-60-second positives receive 2× loss weight, YouTube source weight is 0.85, and hard negatives are 1.25. The model never decodes. Isotonic calibration is fit only on calibration rows.

A larger encoder was rejected for lack of a measured context deficit and device-budget risk. A window classifier was rejected because it weakens line-level attribution and boundary resolution. See `017-hypothesis-v3.md` for the preregistration and falsification criteria.

## 5. Corpus

Requested 198; accepted 141; rejected 57. Partitions: {'calibration': 12, 'hard_negative': 12, 'test': 41, 'train': 76}. Sources cover 21 channels; captions: {'youtube_auto': 89, 'youtube_manual': 52}. Rejections: {'fetch_failed': 1, 'missing_sponsor_segment': 56}. 
Waveform was excluded from acquisition. Every row records immutable response hashes, retrieval date, SponsorBlock origin, and diagnosis. Collision checks cover every frozen V2 dev/test show. Train-read deduplication compared 779 pairs, retained 125 reads, and removed zero at the registered threshold. No audio or video was downloaded.

Acquisition beyond the floor was motivated by the measured held-out block shortfall: the first set had 35 blocks, so a podcast power tranche was registered and added to test only, reaching 89. It could not affect training choices.

## 6. Per-source metrics

### Final sources

| source | Ad recall | Block miss rate | Blocks |
|---|---:|---:|---:|
| podcast | 1.0000 | 0.0000 | 13 |
| youtube | 0.6889 | 0.3421 | 76 |

## 7. Ad-recall/content-loss curve

| Curve p | Ad recall | Content loss |
|---:|---:|---:|
| 0.50 | 0.7280 | 0.0075 |
| 0.60 | 0.7280 | 0.0075 |
| 0.70 | 0.7280 | 0.0074 |
| 0.80 | 0.7280 | 0.0073 |
| 0.88 | 0.7280 | 0.0072 |
| 0.92 | 0.7130 | 0.0071 |
| 0.96 | 0.6621 | 0.0068 |
| 0.98 | 0.6451 | 0.0068 |
| 0.99 | 0.6209 | 0.0067 |

## 8. Ship criteria

| Criterion | Value | Threshold | Status |
|---|---:|---|---|
| adRecall | 0.7280 | 0.9467680575074532 | fail |
| bundleBytes | 35285704.0000 | 62914560 | pass |
| contentLoss | 0.0074 | 0.0041 | fail |
| earlyContentSeconds | 57.0600 | 8.0 | fail |
| earlyStartRate | 0.3846 | 0.07692307692307693 | fail |
| ece | 0.0091 | 0.05 | pass |
| hardNegativeFpr | 0.1667 | 0.02 | fail |
| inferenceSeconds60Min | 0.8620 | 5.0 | pass |
| sub60MissRate | 0.3571 | 0.15 | fail |

## 9. Reliability and ECE

Test per-line ECE: **0.0091**.

| Bin | Count | Mean p | Empirical rate |
|---:|---:|---:|---:|
| 0 | 122696 | 0.0001 | 0.0049 |
| 1 | 1258 | 0.1621 | 0.4149 |
| 2 | 0 | not measured | not measured |
| 3 | 562 | 0.3288 | 0.4395 |
| 4 | 1323 | 0.4395 | 0.5896 |
| 5 | 6 | 0.5473 | 0.3333 |
| 6 | 3 | 0.6714 | 0.0000 |
| 7 | 382 | 0.7216 | 0.7173 |
| 8 | 204 | 0.8769 | 0.8627 |
| 9 | 2448 | 0.9616 | 0.9616 |

## 10. Diagnostic breakdowns

### Duration bands

| band | Ad recall | Block miss rate | Blocks |
|---|---:|---:|---:|
| under60s | 0.6947 | 0.3571 | 14 |
| 60to120s | 0.6852 | 0.3415 | 41 |
| 120to300s | 0.7623 | 0.2121 | 33 |
| over300s | 0.6470 | 0.0000 | 1 |

### Categories

Category rows from the immutable final JSON are suppressed: a post-run audit found that the original grouped diagnostic flattened episode timestamps. The aggregate gate metrics and duration bands are unaffected.

### Shows

| show | Ad recall | Block miss rate | Blocks |
|---|---:|---:|---:|
| FearAnd | 0.5664 | 0.4348 | 23 |
| H3 Podcast | 0.6150 | 0.0000 | 1 |
| Lex Fridman | 0.1241 | 0.8333 | 6 |
| P1 with Matt and Tommy | 1.0000 | 0.0000 | 4 |
| The Basement Yard | 0.8544 | 0.0500 | 20 |
| The Economics of Everyday Things | 1.0000 | 0.0000 | 3 |
| The Indicator from Planet Money | 1.0000 | 0.0000 | 2 |
| The Yard | 0.3271 | 0.8182 | 11 |
| Trash Taste | 0.9169 | 0.0667 | 15 |
| Waveform: The MKBHD Podcast | 1.0000 | 0.0000 | 4 |

## 11. Failures and negative results

- The original B0 curve control was inert in semi-CRF mode; the report remains immutable and its curve is invalid.
- The initial training configuration attempted a mutable public-model lookup; initialization was pinned to the local V2 checkpoint before training.
- A manifest duration initially used rounded YouTube metadata shorter than the last caption; it was corrected and refrozen before B0 was claimed.
- A post-run audit found cross-episode timestamp mixing in source/show/category diagnostics. The aggregate gate is correct; this report recomputes source/show rows from immutable per-episode values and suppresses the invalid category rows. Future scoring is fixed and regression-tested.
- Earlier CPU/MPS attempts were interrupted for throughput and synchronization reasons; the subsequent registered run completed all configured epochs and produced the V3 checkpoint.
- Failed or unmeasured final criteria: adRecall, contentLoss, earlyContentSeconds, earlyStartRate, hardNegativeFpr, sub60MissRate.

## 12. Recommendation

**do not ship.** Production shipment is forbidden until every criterion passes. The requested `releases/adclassifier-v3` bundle is retained explicitly as experimental/shadow-only evidence.

