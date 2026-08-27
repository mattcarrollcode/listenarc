# V4 final comparison

V4 was trained on all 66 unique videos in
`plans/manual-youtube-video-training-set`, using only YouTube captions and
SponsorBlock sponsor annotations. It initialized from the stock public
Microsoft MiniLM checkpoint and used zero V1--V3 corpus rows or learned
weights.

The comparison below uses the exact frozen V2/V3 gold set and production
Swift decoder. The evaluator verified zero video overlap between all V4
training videos and every frozen benchmark partition.

| Model | Ad recall | Content loss | Early content seconds | Hard-negative episode FPR |
|---|---:|---:|---:|---:|
| V2 | 0.8968 | 0.0191 | 889.20 | 0.7500 |
| V3 | 0.7280 | 0.0074 | 57.06 | 0.1667 |
| V4 | 0.6590 | 0.0148 | 1216.86 | 0.4167 |

V4 does not pass the quality gate and is not an improvement over V2 or V3.
It is nevertheless a complete engineering artifact: its 33,867,043-byte
quantized Core ML package runs a 60-minute transcript in 1.387 seconds,
preserves decoded structure across the six-channel parity sample, and is
packaged as `releases/adclassifier-v4` with `qualityGatePassed=false`.
