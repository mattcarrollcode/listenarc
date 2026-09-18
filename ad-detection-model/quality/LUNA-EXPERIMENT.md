# Luna-reviewed boundary model, 2026-09-17

The opt-in **Refine ad boundaries (beta)** model improves the measured tradeoff
against shipped V6 on an independently selected 16-episode holdout. These are
machine transcript labels, not human listening judgments or audio-grounded gold.
The original detector remains the default. Imported model releases retain priority.

| Held-out metric | Shipped V6 | Boundary beta |
| --- | ---: | ---: |
| Ad-time recall | 56.5% | 74.7% |
| Complete breaks | 6 / 37 | 10 / 37 |
| False skip events | 20 | 7 |
| Mistakenly skipped non-ad seconds | 180.18 | 131.76 |
| Missed breaks | 4 | 3 |
| p95 start error | 48.92 s | 40.79 s |
| p95 end error | 43.38 s | 25.67 s |

The holdout contains 16 episodes, 13 publisher groups and 13.96 hours. Metrics
exclude 3,793.62 seconds of unresolved labels and untranscribed gaps. Complete
break performance is still low. “Non-ad” includes self/network promotions under
the declared paid-ad objective, as well as normal dialogue. No world-leading
accuracy claim follows from this small benchmark.

Individual-review sensitivity matters: reviewer A scores recall at 26.4% → 33.0%
and non-ad loss at 256.68 → 231.24 seconds; reviewer B scores recall at
56.4% → 74.5% and loss at 266.34 → 156.60 seconds. Both favor the beta, but their
large disagreement makes the absolute consensus accuracy estimate uncertain.
The excluded regions and both independent score reports are preserved.

## Labels and split discipline

Two blinded Luna agents separately read all 40 complete transcripts (24.75 hours),
without existing labels or model outputs. A third Luna agent reread and adjudicated
the 24 pilot episodes. The pilot has 14 training, 7 development and 3 calibration
episodes. The 16 test episodes stayed separate until the candidate was frozen.

[All 104 review files](annotations/luna-20260917/) retain exact audio/transcript
hashes, observed row times, category rationales and reviewer identity. Machine
consensus is an explicit research supervision type. Disagreement remains unknown;
a third review cannot silently overturn agreement without preserving uncertainty.
Same-family errors can correlate. No reviewer listened to the audio.

## Training and selection

A frozen BERT encoder and the existing V6 episode head initialize an 8-epoch
supervised run. The ad/start/end losses use the reviewed row grid. Development
loss chooses the checkpoint; three separate calibration episodes fit monotonic
ad/start/end maps. No test episode participates in fitting or threshold selection.

The development grid tested enter thresholds .7/.8/.9/.95 and stay thresholds
.2/.35/.5/.65. Among trials no worse than shipped V6 in non-ad seconds lost and
false-event rate, .8/.35 maximized complete breaks, then ad recall. Development
recall increased from 51.5% to 68.2%, complete breaks from 1/22 to 3/22, and
non-ad loss decreased from 93.42 to 90.06 seconds. The direction of the gains also
holds against each of the three individual review passes.

The candidate was sealed as
`9fa4caec50c7d5c32e40e15da4adadd3be55b3b86acbe8b610610755070b9d97`
before test predictions or semantic labels were inspected by the selecting agent.
Both trained-model and fixed V6 baseline comparisons bind that seal and exact
record hashes. Test results were not used to tune thresholds or model weights.

Three out-of-group folds also produced verifier training examples. A strict
complete-span verifier rejected too many genuine ads. Correcting its target to
skip purity retained partial genuine ads as positives, but calibration on nine
actual proposals collapsed its useful score range. Both verifier variants were
rejected. **No verifier is enabled in this beta.**

## Deployment and validation

Full-precision Core ML is required for this candidate: the existing half-precision
encoder produced up to .028 probability differences and failed the .002 parity
requirement, despite matching all development intervals. The full-precision export
passed the unchanged requirement with maximum development error 0.0000076 and
identical skip intervals. All 16 sealed test episodes also passed full Swift/Core ML
parity, with maximum error 0.0000075 and identical intervals. No tolerance or
quality gate was relaxed.

The beta has its own encoder/head/config/policy and an identity derived from all
compiled components and the vocabulary. This increases the bundled model assets
by approximately 431 MB uncompressed and may increase device memory use. Mac
inference timing is not an iPhone performance claim. The original V6 remains
available by turning the beta off. A valid imported release retains priority.

A coremltools Python/GIL cleanup crash occurred after conversion, numeric checks,
and release metadata were written. The research manifest was finalized in a clean
process, then the complete Swift/Core ML pipeline independently checked the saved
artifacts. Failed FP16 exports and rejected experiments remain local for diagnosis.

The app's toggle is in **Settings → Advanced → Refine ad boundaries (beta)**.
It affects newly prepared episodes and explicit ad reanalysis. Existing stored
results are not silently overwritten. Physical phone/background/memory testing is
left to the user's requested TestFlight check; Mac verification passed 101 Python tests, the Swift/web/release/corpus checks,
and 253 iOS simulator tests (2 device-only skips, zero failures).

Machine labels cannot satisfy the production gold gates. The config remains
`experimental: true`, `gatePassed: false`; broad rollout, rare-error guarantees,
audible-join quality and benchmark leadership remain unestablished.

[Machine-readable results and provenance](reports/luna-20260917/) include the
selected candidate, training inputs, per-episode results, confidence intervals,
individual-review sensitivity, and Core ML parity evidence. Local weights and
full audio/transcripts remain under ignored `data/quality/`.
