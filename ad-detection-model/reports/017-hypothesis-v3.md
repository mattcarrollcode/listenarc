# V3 preregistered hypothesis

**Registered:** 2026-08-26, before B0 measurement or V3 training  
**Frozen split:** `31a7dba01b613a2209bd296531aac92b07bc79d3018a9f3190e8ff79c759b8f7`  
**Test-use status:** untouched

## Hypothesis

Keeping the proven 512-token MiniLM token tagger while adding independent
SponsorBlock supervision will improve podcast ad emissions, especially for
sub-60-second reads. The expected mechanism is supervision diversity rather
than extra receptive field: 95% of ads already fit in one 512-token window.
Ten-second uncertainty masks around SponsorBlock boundaries should prevent
crowd-boundary noise from teaching unsafe early starts. Two-times positive
loss weighting for blocks under 60 seconds should target the measured V2
weakness. Lower source weight for YouTube and isotonic calibration fit only on
the calibration partition should preserve the content-loss floor.

The architecture remains MiniLM-L12-H384, two token classes, 512 tokens with
256-token stride, and one calibrated probability pooled per transcript line.
Weights initialize from the frozen local `models/minilm-aug-v2` checkpoint;
that checkpoint contains no V3 calibration/test rows and makes the run fully
offline reproducible.
It does not decode. A larger encoder was rejected before experimentation
because V2's 33 MB bundle already satisfies the device constraint, the known
failure is supervision/short-block recall, and a larger model spends latency
and bundle budget without a measured context deficit. A window classifier was
rejected because it weakens the fixed per-line probability contract and makes
boundary attribution coarser. These alternatives should be reconsidered only
if development evidence falsifies the supervision hypothesis.

## Falsification

The hypothesis is falsified if, through the identical frozen engine decoder:

- development ad recall does not improve at `contentLoss <= 0.0041`;
- development sub-60-second miss rate does not materially improve;
- calibration-partition ECE remains above 0.05 after isotonic calibration;
- hard-negative false-positive rate exceeds 0.02; or
- the model cannot meet the 5-second device or 60 MB bundle constraints.

No architecture, corpus mix, threshold, or calibration choice may be changed
after viewing the frozen test result. A failed final gate is a do-not-ship
result, not a tuning input.

## Registered experiment

- Seed: 42.
- Podcast source weight: 1.0.
- YouTube/SponsorBlock source weight: 0.85.
- Hard-negative source weight: 1.25.
- Boundary ignore region: 10 seconds on each side.
- Sub-60-second positive weight: 2.0; other positive weight: 1.0.
- Optimizer: AdamW, learning rate 3e-5, three epochs, warmup 0.06.
- Model selection: development token F1 only.
- Calibration: isotonic, calibration partition only.
- Decoder enter-threshold curve, preregistered before B0:
  `0.50, 0.60, 0.70, 0.80, 0.88, 0.92, 0.96, 0.98, 0.99`.
- Original registered operating point description: frozen engine policy value
  0.96; it would not be chosen from the test curve. This description was found
  mechanically incorrect by the B0 instrument audit below. The actual
  operating point is the unmodified frozen policy.

### Measurement-instrument erratum after B0

The preregistration originally described the curve values as semi-CRF entry
thresholds and named 0.96 as the operating point. B0 revealed that every curve
point was identical. Source inspection established the mechanical cause:
`decode.enterThreshold` is used only by hysteresis and is inert in the frozen
semi-CRF mode. This was an instrument error, not a model result or a threshold
selection opportunity. Future curve generation maps each registered
probability `p` to the engine's active acceptance control as
`acceptLogOdds = log(p / (1-p))`; base blocks still use the completely
unmodified policy. The already claimed B0 report is not rewritten or rerun.
Its operating-point measurement remains valid, while its curve is explicitly
reported as invalid. The final report must disclose this failure.

## Scale and corpus rationale

The original 13-block test set was expanded to a target of at least 75 blocks.
The frozen result has 89 blocks across 45 episodes: four audio-verified podcast
episodes plus 41 independently SponsorBlock-labelled podcast episodes. This is
large enough to make a five-point paired change less hostage to one block;
the final report will include paired episode bootstrap uncertainty rather than
claiming that the threshold alone guarantees statistical power.

Corpus acquisition requested 198 videos and accepted 141 from 21 channels:
76 train, 12 calibration, 41 test, and 12 deliberate hard negatives. There are
217 SponsorBlock intervals and 21,175.4 labelled sponsor seconds. Rejections
were 56 missing sponsor intervals and one fetch failure. Captions are 52 manual
and 89 automatic. Waveform was excluded before acquisition. Every accepted
candidate has immutable response hashes, retrieval date, label origin, and a
registered diagnosis; collision checks cover every frozen V2 dev/test show.
Train-partition read deduplication compared 779 same-channel pairs, retained
125 reads, and dropped no reads at the registered similarity threshold.

The acquisition beyond the 100-video floor had one preregistered diagnosis:
the first candidate set yielded too few held-out blocks for the 75-block scale,
so an unseen-podcast power tranche was added. It increased the held-out set to
89 blocks. That tranche is test-only and cannot influence training choices.

## Integrity dependency

B0 must be measured using V2 emissions and the final production engine policy
on the frozen split before training begins. If the engine implementation or
policy is still changing, B0 is **not measured** and training must remain
blocked. The code enforces this dependency.
