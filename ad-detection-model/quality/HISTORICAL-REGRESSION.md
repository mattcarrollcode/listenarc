# Historical decoder regression — 2026-09-17

Four existing challenge episodes, 13 labeled ad breaks. These are historical transcript-derived labels, **not independently audio-reviewed gold**. No release gate passes from these results.

| Mode | Ad-time recall | Complete breaks | Content lost (seconds) | Start error p95 (seconds) |
| --- | ---: | ---: | ---: | ---: |
| shipped | 96.53% | 76.92% | 3.60 | 15.62 |
| model | 36.21% | 0.00% | 3.60 | 70.35 |
| lexical | 94.36% | 76.92% | 0.00 | 32.57 |
| hysteresis | 96.95% | 76.92% | 0.00 | 15.62 |
| semiCRF | 97.82% | 76.92% | 17.52 | 10.94 |
| span | 97.57% | 84.62% | 0.00 | 12.82 |

The experimental span decoder improves complete breaks from 10/13 to 11/13 on this tiny set. A 12.82-second p95 start error still misses the target substantially. This is evidence to continue the experiment, not to ship it.

Policy SHA-256: `aa03857e8bcc6af7396bf6fa6a238bd8b8b0d253b66ccbdda4b3aac4735c33c2`.
Swift decoder SHA-256: `9f064fcc505bde44819d46071e299f6275d23a52812f4710dd89a56b1afbcdb2`.

Reproduce using `python -m quality.replay --legacy`. Asset-bound scores and full reports live under ignored `data/quality/experiments/v6-decoder-asset-bound/`. Bundled V6 assets remain unchanged.

Adapter compatibility: the updated app adapter reproduces the shipped raw probabilities on all 117 Indicator rows, maximum difference 0.
