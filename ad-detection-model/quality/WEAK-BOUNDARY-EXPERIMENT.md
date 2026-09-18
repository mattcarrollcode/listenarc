# Weak boundary experiment — 2026-09-17

Trained the boundary linear head for 20 epochs on 92 existing cue-timed YouTube
community-annotated episodes, with seven separate validation episodes. The V6
encoder, contextual representation and ad classifier stayed frozen. Only the
boundary weights changed. Unknown content stayed masked; this created no RSS gold
labels and touched no sealed test episodes.

| Validation measure | Untrained boundary head | Best checkpoint by boundary BCE |
| --- | ---: | ---: |
| Weak boundary BCE | 1.0214 | 0.8084 |
| Mean edge error within an oracle ±30-second window | 16.45 s | 17.97 s |

The loss improved while localization worsened. **Do not promote this checkpoint.**
This is a useful failed experiment: a linear head on V6's frozen representation
and sparse community labels did not solve precise boundary recovery. The 20
annotated validation edges and oracle windows cannot establish playback accuracy,
false-skip rate, complete-break recall or performance on RSS-inserted ads.

Artifacts: `data/quality/runs/weak-boundary-probe/` (ignored local artifacts).
Reproduce: `python -m quality.weak_boundary --device mps`.
Initial checkpoint SHA-256: `573015e1e2500370c05cdae6d62565cd068744058c14b542bd70bec9c8b436e1`.
