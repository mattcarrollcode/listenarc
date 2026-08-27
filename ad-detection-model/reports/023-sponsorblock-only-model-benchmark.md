# SponsorBlock-only model benchmark

This benchmark contains 41 held-out YouTube podcast episodes 
(67.01 hours) and 76 SponsorBlock sponsor blocks. 
It contains zero audio-verified/manual rows and zero Luna-annotated rows. 
Episode and show overlap checks are empty for every model's training data.

| Model | Ad recall | Content loss | Early content seconds | Sub-60 miss rate | ECE |
|---|---:|---:|---:|---:|---:|
| V1 | 0.4096 | 0.0075 | 0.00 | 0.4444 | 0.0213 |
| V2 | 0.8819 | 0.0162 | 0.00 | 0.0000 | 0.0198 |
| V3 | 0.6889 | 0.0075 | 0.00 | 0.5556 | 0.0093 |
| V4 | 0.6099 | 0.0102 | 0.00 | 0.0000 | 0.0132 |

The JSON report contains every per-episode score and all nine common decoder-threshold operating points.
