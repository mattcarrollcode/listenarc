# Ad engine parser × model matrix

## Result

**Recommendation: `v1 × none` under `engine-v1-passthrough`.** It reaches 0.0019 ad recall at 0.0000 content loss, with hard-negative episode FPR 0.0000. Selection mode: pareto-fallback; no cell cleared every preregistered gate; selected lowest-content-loss frontier point.

The incumbent is `v3 × v3`. Challenger adoption under the preregistered ≥0.05 recall-gain rule: **no**.

No cell is a gate-clearing deployment candidate: the recommendation above is the preregistered mechanical Pareto fallback, triggered because `earlyStartRate` is not measured on a SponsorBlock-only slice with zero audio-verified rows.

## Headline matrices

The headline contains 41 held-out SponsorBlock-only episodes. The toggle is on. The fitted podcasts are not pooled here.

### passthrough

Cell = ad recall / content loss / hard-negative episode FPR. `†` means at least one gate failed.

| Parser \ Model | none | v1 | v2 | v3 | v4 |
|---|---:|---:|---:|---:|---:|
| none | 0.0000 / 0.0000 / 0.0000† | 0.1906 / 0.0045 / 0.0833† | 0.7655 / 0.0099 / 0.6667† | 0.5139 / 0.0011 / 0.0000† | 0.4322 / 0.0033 / 0.2500† |
| v1 | 0.0019 / 0.0000 / 0.0000† | 0.1920 / 0.0045 / 0.0833† | 0.7657 / 0.0099 / 0.6667† | 0.5148 / 0.0011 / 0.0000† | 0.4322 / 0.0033 / 0.2500† |
| v2 | 0.1705 / 0.0063 / 0.1667† | 0.2522 / 0.0066 / 0.1667† | 0.7682 / 0.0105 / 0.7500† | 0.5526 / 0.0067 / 0.1667† | 0.4920 / 0.0082 / 0.4167† |
| v3 | 0.0817 / 0.0000 / 0.0000† | 0.2350 / 0.0045 / 0.0833† | 0.7687 / 0.0099 / 0.6667† | 0.5316 / 0.0011 / 0.0000† | 0.4507 / 0.0033 / 0.2500† |

### semicrf

Cell = ad recall / content loss / hard-negative episode FPR. `†` means at least one gate failed.

| Parser \ Model | none | v1 | v2 | v3 | v4 |
|---|---:|---:|---:|---:|---:|
| none | 0.0000 / 0.0000 / 0.0000† | 0.3907 / 0.0072 / 0.0833† | 0.8802 / 0.0156 / 0.6667† | 0.6452 / 0.0023 / 0.0000† | 0.5644 / 0.0057 / 0.2500† |
| v1 | 0.0019 / 0.0000 / 0.0000† | 0.3907 / 0.0072 / 0.0833† | 0.8802 / 0.0156 / 0.6667† | 0.6452 / 0.0023 / 0.0000† | 0.5644 / 0.0057 / 0.2500† |
| v2 | 0.1705 / 0.0063 / 0.1667† | 0.4224 / 0.0081 / 0.1667† | 0.8802 / 0.0160 / 0.7500† | 0.6771 / 0.0073 / 0.1667† | 0.6039 / 0.0102 / 0.4167† |
| v3 | 0.0817 / 0.0000 / 0.0000† | 0.4167 / 0.0073 / 0.0833† | 0.8802 / 0.0156 / 0.6667† | 0.6582 / 0.0023 / 0.0000† | 0.5749 / 0.0057 / 0.2500† |

## Primary gate bindings

Every cell failed because the headline slice contains no audio-verified rows, so the frozen evaluator records `earlyStartRate` as not measured. Additional binding constraints are listed rather than hidden behind the common one.

| Cell | Binding constraints |
|---|---|
| none-none | earlyStartRate=not-measured (≤0.0769), sub60MissRate=1.0000 (≤0.1500) |
| none-v1 | contentLoss=0.0045 (≤0.0041), earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.8889 (≤0.1500), episodeFpr=0.0833 (≤0.0200) |
| none-v2 | contentLoss=0.0099 (≤0.0041), earlyStartRate=not-measured (≤0.0769), episodeFpr=0.6667 (≤0.0200) |
| none-v3 | earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.5556 (≤0.1500) |
| none-v4 | earlyStartRate=not-measured (≤0.0769), episodeFpr=0.2500 (≤0.0200) |
| v1-none | earlyStartRate=not-measured (≤0.0769), sub60MissRate=1.0000 (≤0.1500) |
| v1-v1 | contentLoss=0.0045 (≤0.0041), earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.8889 (≤0.1500), episodeFpr=0.0833 (≤0.0200) |
| v1-v2 | contentLoss=0.0099 (≤0.0041), earlyStartRate=not-measured (≤0.0769), episodeFpr=0.6667 (≤0.0200) |
| v1-v3 | earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.5556 (≤0.1500) |
| v1-v4 | earlyStartRate=not-measured (≤0.0769), episodeFpr=0.2500 (≤0.0200) |
| v2-none | contentLoss=0.0063 (≤0.0041), earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.7778 (≤0.1500), episodeFpr=0.1667 (≤0.0200) |
| v2-v1 | contentLoss=0.0066 (≤0.0041), earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.7778 (≤0.1500), episodeFpr=0.1667 (≤0.0200) |
| v2-v2 | contentLoss=0.0105 (≤0.0041), earlyStartRate=not-measured (≤0.0769), episodeFpr=0.7500 (≤0.0200) |
| v2-v3 | contentLoss=0.0067 (≤0.0041), earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.5556 (≤0.1500), episodeFpr=0.1667 (≤0.0200) |
| v2-v4 | contentLoss=0.0082 (≤0.0041), earlyStartRate=not-measured (≤0.0769), episodeFpr=0.4167 (≤0.0200) |
| v3-none | earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.3333 (≤0.1500) |
| v3-v1 | contentLoss=0.0045 (≤0.0041), earlyStartRate=not-measured (≤0.0769), sub60MissRate=0.2222 (≤0.1500), episodeFpr=0.0833 (≤0.0200) |
| v3-v2 | contentLoss=0.0099 (≤0.0041), earlyStartRate=not-measured (≤0.0769), episodeFpr=0.6667 (≤0.0200) |
| v3-v3 | earlyStartRate=not-measured (≤0.0769) |
| v3-v4 | earlyStartRate=not-measured (≤0.0769), episodeFpr=0.2500 (≤0.0200) |
## Attribution

Attribution intersects the independently decoded parser-only and model-only controls with the same gold/content timelines. This avoids pretending that the fused block `source` field can distinguish lexical-only from both-layer evidence.

| Cell | Gold lexical-only s | Gold model-only s | Gold both s | Gold neither s | Wrong content lexical-only s | Wrong content model-only s | Wrong content both s |
|---|---:|---:|---:|---:|---:|---:|---:|
| passthrough/v1-none | 16.8 | 0.0 | 0.0 | 8720.5 | 0.0 | 0.0 | 0.0 |
| passthrough/v3-v3 | 153.9 | 3930.1 | 560.3 | 4093.0 | 0.1 | 243.0 | 4.0 |
| passthrough/v2-none | 1489.5 | 0.0 | 0.0 | 7247.8 | 1464.9 | 0.0 | 0.0 |

For the winner, the model uniquely contributes 0.0 gold seconds; the two layers overlap on 0.0 seconds.

## Interaction

Negative recall interaction is redundancy; near zero (±0.01) is additive; positive is synergy. Positive content-loss interaction is harmful.

| Policy | Parser | Model | Recall interaction | Content-loss interaction | Call |
|---|---|---|---:|---:|---|
| passthrough | none | none | 0.0000 | 0.0000 | additive |
| passthrough | none | v1 | 0.0000 | 0.0000 | additive |
| passthrough | none | v2 | 0.0000 | 0.0000 | additive |
| passthrough | none | v3 | 0.0000 | 0.0000 | additive |
| passthrough | none | v4 | 0.0000 | 0.0000 | additive |
| passthrough | v1 | none | 0.0000 | 0.0000 | additive |
| passthrough | v1 | v1 | -0.0005 | 0.0000 | additive |
| passthrough | v1 | v2 | -0.0017 | 0.0000 | additive |
| passthrough | v1 | v3 | -0.0010 | 0.0000 | additive |
| passthrough | v1 | v4 | -0.0019 | 0.0000 | additive |
| passthrough | v2 | none | 0.0000 | 0.0000 | additive |
| passthrough | v2 | v1 | -0.1089 | -0.0042 | redundant |
| passthrough | v2 | v2 | -0.1678 | -0.0057 | redundant |
| passthrough | v2 | v3 | -0.1318 | -0.0007 | redundant |
| passthrough | v2 | v4 | -0.1106 | -0.0014 | redundant |
| passthrough | v3 | none | 0.0000 | 0.0000 | additive |
| passthrough | v3 | v1 | -0.0374 | -0.0000 | redundant |
| passthrough | v3 | v2 | -0.0786 | -0.0000 | redundant |
| passthrough | v3 | v3 | -0.0641 | -0.0000 | redundant |
| passthrough | v3 | v4 | -0.0632 | -0.0000 | redundant |
| semicrf | none | none | 0.0000 | 0.0000 | additive |
| semicrf | none | v1 | 0.0000 | 0.0000 | additive |
| semicrf | none | v2 | 0.0000 | 0.0000 | additive |
| semicrf | none | v3 | 0.0000 | 0.0000 | additive |
| semicrf | none | v4 | 0.0000 | 0.0000 | additive |
| semicrf | v1 | none | 0.0000 | 0.0000 | additive |
| semicrf | v1 | v1 | -0.0019 | 0.0000 | additive |
| semicrf | v1 | v2 | -0.0019 | 0.0000 | additive |
| semicrf | v1 | v3 | -0.0019 | 0.0000 | additive |
| semicrf | v1 | v4 | -0.0019 | 0.0000 | additive |
| semicrf | v2 | none | 0.0000 | 0.0000 | additive |
| semicrf | v2 | v1 | -0.1388 | -0.0054 | redundant |
| semicrf | v2 | v2 | -0.1705 | -0.0059 | redundant |
| semicrf | v2 | v3 | -0.1386 | -0.0013 | redundant |
| semicrf | v2 | v4 | -0.1309 | -0.0018 | redundant |
| semicrf | v3 | none | 0.0000 | 0.0000 | additive |
| semicrf | v3 | v1 | -0.0557 | -0.0000 | redundant |
| semicrf | v3 | v2 | -0.0817 | -0.0000 | redundant |
| semicrf | v3 | v3 | -0.0688 | -0.0000 | redundant |
| semicrf | v3 | v4 | -0.0711 | -0.0000 | redundant |

## Why the worst gate failures lose

- `passthrough/v2-v3`: contentLoss=0.0067 (limit 0.0041), earlyStartRate=not-measured (limit 0.0769), sub60MissRate=0.5556 (limit 0.1500), episodeFpr=0.1667 (limit 0.0200). Concrete trace: `WGN6kLtVYBk` at 1873.68s–2152.08s; reasons: rule:selfPromoDemote, rule:entityRepetitionConfirm, policy:passthrough, lexical:union-survival.
- `passthrough/v2-v1`: contentLoss=0.0066 (limit 0.0041), earlyStartRate=not-measured (limit 0.0769), sub60MissRate=0.7778 (limit 0.1500), episodeFpr=0.1667 (limit 0.0200). Concrete trace: `WGN6kLtVYBk` at 1887.44s–2152.08s; reasons: rule:selfPromoDemote, rule:entityRepetitionConfirm, policy:passthrough, lexical:union-survival.
- `passthrough/v2-none`: contentLoss=0.0063 (limit 0.0041), earlyStartRate=not-measured (limit 0.0769), sub60MissRate=0.7778 (limit 0.1500), episodeFpr=0.1667 (limit 0.0200). Concrete trace: `WGN6kLtVYBk` at 1949.12s–2152.08s; reasons: rule:selfPromoDemote, rule:entityRepetitionConfirm, policy:passthrough, lexical:union-survival.

## Finalist curves

All nine points differ for every finalist under both policies. Probability labels map to the active policy knob shown.

| Cell | Knob | Recall at 0.50 | Recall at 0.99 | Distinct outputs |
|---|---|---:|---:|---:|
| passthrough/v1-v2 | decode.enterThreshold | 0.8605 | 0.2004 | 9 |
| passthrough/v2-v2 | decode.enterThreshold | 0.8610 | 0.2960 | 9 |
| passthrough/v3-v2 | decode.enterThreshold | 0.8610 | 0.2472 | 9 |
| passthrough/v3-v3 | decode.enterThreshold | 0.6160 | 0.1018 | 9 |
| semicrf/v1-v2 | acceptLogOdds | 0.8802 | 0.3445 | 9 |
| semicrf/v2-v2 | acceptLogOdds | 0.8802 | 0.7835 | 9 |
| semicrf/v3-v2 | acceptLogOdds | 0.8802 | 0.5588 | 9 |
| semicrf/v3-v3 | acceptLogOdds | 0.6669 | 0.3786 | 9 |

## Policy effect

| Combination | Policy | Ad recall | Content loss | Predicted blocks | Hard-negative episode FPR |
|---|---|---:|---:|---:|---:|
| v1 × none | passthrough | 0.0019 | 0.0000 | 1 | 0.0000 |
| v1 × none | semi-CRF | 0.0019 | 0.0000 | 1 | 0.0000 |

Pass-through buys or costs exactly the difference shown above; no historical run is pooled into this comparison.

## Fitted-set results (contaminated for parser comparison)

The fitted column covers the four audio-verified podcasts and is never pooled into headline selection.

| Cell | Headline recall | Fitted recall | Fitted content loss | Fitted predicted blocks |
|---|---:|---:|---:|---:|
| none-none | 0.0000 | 0.0000 | 0.0000 | 0 |
| none-v1 | 0.1906 | 0.7551 | 0.0000 | 10 |
| none-v2 | 0.7655 | 0.9562 | 0.0073 | 14 |
| none-v3 | 0.5139 | 0.7719 | 0.0022 | 18 |
| none-v4 | 0.4322 | 0.9826 | 0.0555 | 25 |
| v1-none | 0.0019 | 0.7124 | 0.0000 | 9 |
| v1-v1 | 0.1920 | 0.8256 | 0.0000 | 10 |
| v1-v2 | 0.7657 | 0.9562 | 0.0073 | 14 |
| v1-v3 | 0.5148 | 0.8560 | 0.0022 | 13 |
| v1-v4 | 0.4322 | 0.9826 | 0.0555 | 25 |
| v2-none | 0.1705 | 1.0000 | 0.0000 | 13 |
| v2-v1 | 0.2522 | 1.0000 | 0.0000 | 13 |
| v2-v2 | 0.7682 | 1.0000 | 0.0073 | 15 |
| v2-v3 | 0.5526 | 1.0000 | 0.0022 | 13 |
| v2-v4 | 0.4920 | 1.0000 | 0.0555 | 24 |
| v3-none | 0.0817 | 0.9436 | 0.0000 | 13 |
| v3-v1 | 0.2350 | 1.0000 | 0.0000 | 13 |
| v3-v2 | 0.7687 | 1.0000 | 0.0073 | 15 |
| v3-v3 | 0.5316 | 0.9820 | 0.0022 | 13 |
| v3-v4 | 0.4507 | 1.0000 | 0.0555 | 24 |

## Toggle effect

| Winning combination | Variant | Ad recall | Content loss | Predicted blocks |
|---|---|---:|---:|---:|
| v1 × none | model-only blocks on | 0.0019 | 0.0000 | 1 |
| v1 × none | model-only blocks off | 0.0019 | 0.0000 | 1 |

## Cost

| Model | Artifact bytes | 60-minute latency | Status |
|---|---:|---:|---|
| none | 0 | 0.000s | measured |
| v1 | 33,867,043 | 0.853s | measured |
| v2 | 33,867,043 | not-measured | not-measured |
| v3 | 33,867,043 | 0.862s | measured |
| v4 | 33,867,043 | 1.387s | measured |

Winning combination `v1 × none` costs 0 model bytes. The required `v3 × none` reference also costs 0 model bytes.

## Decision record

- Bundle model: `none`.
- Parser: `change to v1`.
- Pass-through: `keep on` based on the same-combination policy comparison above.
- “Skip model-detected ads” default: `keep on`; toggle-off recall/content loss are 0.0019/0.0000 versus 0.0019/0.0000 on.

## Caveats and non-reproductions

W0 status: `not-reproduced`. The archived decoder artifacts are not compatible with the current pinned policy/input validation. Their shared mutable lexical input no longer exists; matrix.json is the newly pinned baseline.
The pre-v3 mutable `engine-lexical.json` cannot be reconstructed, so reports 018/022 are not treated as parity baselines. The committed intermediate differs from current lexical-v3 on 15 SponsorBlock episodes and is not reused.
The four fitted podcasts include `waveform`, which is intentionally retained only in the separate fitted slice.

## Reproduction

From `ad-detection-model/`:

```bash
uv run --offline python ../benchmarks/matrix/run_matrix.py all
```

Or run `make matrix`. Generated cell blobs are resumable and gitignored; the summary and this report are committed.

- Manifest SHA-256: `2f8ced3380c72a7fcdd9b540deb56e52f15de16bd95b96f7069dd0fa72c984c1`
- Gold SHA-256: `7ba8914c1d62d3bc6fb27e2908cd2ec7ef8efcba716dd8704e55b1bd9344b9bd`
- Engine-source SHA-256: `4b42160ea6b2a5a540294b60add30acd4e485bf8bfac28b277bf1f627c152ec5`
- Swift runner SHA-256: `f98e5497a298b804ed1814b05cba7016a1ee8ad2223e770d704aeba30866c8e5`
- Swift compatibility SHA-256: `31880c18d12f8bf8304b715b14828fbf291deaa332375b6207854fe515dbf631`
- Platform: `macOS-26.3-arm64-arm-64bit`
- Python: `3.12.13`
- Swift: `Apple Swift version 6.3.3 (swiftlang-6.3.3.1.3 clang-2100.1.1.101)`
- passthrough policy SHA-256: `873758afad06c6993f1e3292e6853d72e1b8a4958bdba1d8a7c0435e9b544b28`
- semicrf policy SHA-256: `869767e176cc2dcdf6c93673e11ccf043d82e1b9daeb03616449a27fa202de66`
- parser none: lexical input `322d514d727f141226c0c679c248c44041d69f56a29ecabd23d386050eea79f7`, source blob `control`
- parser v1: lexical input `7c0827f8b656f8f236bd1ab2d39aa6019b872f135a44a0b15cbd7ecf4e9aa13b`, source blob `3ed8b0f4d112ee36e5713bf53b9f26d917104eda3c26725f6fb165579a94d9c0`
- parser v2: lexical input `d259b57f454fc47003768a830574ad85efd167502e8d4edf7df36aab4cc7641a`, source blob `20fe626654fb9cb40b7a2aa6a2baaa0fb98c41db2a2d1c10ad73f8c6b080f824`
- parser v3: lexical input `e964e6649500227b8fd3a19f31f99b510610db35b608205ebb837a7ea22762a4`, source blob `0c92253612e40aa6530f975628de1b12911eb07927750ae1c2ba2d4f201969ae`
- v1: checkpoint `ad-detection-model/models/minilm-aug` `1728b17be630fbcc2825e619e3a0c6791bbdec3157af059461d90ecadcf870fc`, archived probabilities `e21b2b27d16de2904860720a805a3d5b54d56ea3733c95eb787b0f1b76dac565`, matrix probabilities `f9b5ed49a5f91e57af2eaaeb8a3014c69e5f47ab224b1261ef80414d8a0eeb59`, calibration `none`, backend `mps`
- v2: checkpoint `ad-detection-model/models/minilm-aug-v2` `8095e4607b1d4ff7fa2a4ff372063ce2e0c903852fa687dcc240b2afb865f5ce`, archived probabilities `ed61d55b7667f7f2654bd4e9319f2b0df78ca4f72fc16670739e874d69a93c39`, matrix probabilities `ed61d55b7667f7f2654bd4e9319f2b0df78ca4f72fc16670739e874d69a93c39`, calibration `none`, backend `cpu`
- v3: checkpoint `ad-detection-model/models/minilm-v3` `eb3e5e8397be145aed3b2b04b0e00b3c16a8ae254ec8d86790fc229256713a3b`, archived probabilities `28c31ec70d328cadb1611b8273cc182729fa309b73e5a6e18bb116deb62019d5`, matrix probabilities `28c31ec70d328cadb1611b8273cc182729fa309b73e5a6e18bb116deb62019d5`, calibration `9a9f80dd5eecde132c56f88882f95f9a690d68c0af16ee6ced31950b19bf3535`, backend `mps`
- v4: checkpoint `ad-detection-model/models/minilm-v4` `62508497d651e2fe329153a0c47ec3e0a1ca118000dc6aa3d50e7a4d48dde7af`, archived probabilities `e88d582655f659cbd82f667b6183ce0adb2715582261617c6a055e8c4781561d`, matrix probabilities `e88d582655f659cbd82f667b6183ce0adb2715582261617c6a055e8c4781561d`, calibration `none`, backend `mps`
