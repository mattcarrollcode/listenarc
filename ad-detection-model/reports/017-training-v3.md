# V3 training execution log

**Status:** completed; V3 checkpoint produced  
**Frozen split:** `31a7dba01b613a2209bd296531aac92b07bc79d3018a9f3190e8ff79c759b8f7`

The registered run resolved to 2,046 deterministically balanced training
windows and 1,061 development windows. Calibration and test rows were excluded.
Initialization was the frozen local `models/minilm-aug-v2` checkpoint.

Historical execution attempts on 2026-08-26, before the completed run:

1. The original public model identifier attempted a Hugging Face metadata
   lookup and could not resolve the host in the restricted environment. No
   optimizer step or checkpoint was produced. The initialization was pinned to
   the equivalent local V2 checkpoint before training.
2. A CPU run reached optimizer work but the registered three full epochs were
   impractical on this host. It was interrupted before an epoch/checkpoint.
3. An MPS run exposed an inherited performance bug: copying the scalar loss to
   CPU and emptying the MPS cache every update forced synchronization. Those
   report/cache barriers were removed without changing inputs, gradients,
   optimizer order, or hyperparameters.
4. The corrected MPS run remained far below practical throughput under
   sustained host contention and did not reach batch 100 of 128 in epoch 1.
   That attempt was interrupted before a checkpoint rather than silently
   reducing the corpus, batch geometry, or registered three epochs.

The resumed registered run completed all three configured epochs and wrote the
checkpoint at `models/minilm-v3`. The metadata below is the source of truth for
the completed run; downstream calibration, final evaluation, export, and release
measurements are reported by their own artifacts.

| Training measurement | Value |
|---|---:|
| Epochs configured/completed | 3 / 3 |
| Train windows | 2,046 |
| Development windows | 1,061 |
| Optimizer updates | 192 |
| Best epoch | 3 |
| Best development loss | 0.1204476866 |
| Best development ad-token F1 | 0.8608407146 |
| Final training loss | 0.0555709265 |
| Optimizer | `adamw_torch` |
| Seed | 42 |

The 192 optimizer updates are three passes over 128 batches with gradient
accumulation of two, matching the registered 3-epoch configuration. The
checkpoint was initialized from `models/minilm-aug-v2`; no calibration or test
rows entered training, and the frozen split hash above is recorded in
`models/minilm-v3/training.json`.
