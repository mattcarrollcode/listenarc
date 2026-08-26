# W2 calibration v2

| Attempt | Block precision | Block recall | Block F1 | Boundary p50 (s) | Pass |
|---:|---:|---:|---:|---:|:---:|
| 1 | 0.2051 | 0.6154 | 0.3077 | 4.019999999999982 | FAIL |
| 2 | 0.9286 | 1.0000 | 0.9630 | 0.0 | PASS |

Verdict: **PASS**

## What each attempt changed

- **Attempt 1:** Attempt 1 split each commercial pod into one block per advertiser, while ads.json groups a whole break as one block; and it marked free-engagement asks (subscribe, hit the bell, watch our other episode) and a 358s editorial product discussion (Ploopy trackball on Waveform) as ads. Recall 0.615, precision 0.205.
- **Attempt 2:** Attempt 2 applied three fixes: one block per ad break with all advertisers listed; subscribe/follow/bell directives are audience engagement, not advertising, unless what is sold costs money; and on review shows a long positive product discussion with no offer or vanity URL is editorial, not an ad.

## Attempt 1 disagreements

- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -4.02, "goldIndex": 1, "kind": "boundaryDrift", "predictedIndex": 4, "slug": "indicator", "startErrorSec": 18.84}`
- `{"cause": "manual label did not mark the audio-verified block", "goldIndex": 0, "kind": "missedBlock", "slug": "indicator"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 0, "slug": "indicator"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 1, "slug": "indicator"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 2, "slug": "indicator"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 3, "slug": "indicator"}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": 0.0, "goldIndex": 0, "kind": "boundaryDrift", "predictedIndex": 1, "slug": "everyday-things", "startErrorSec": 29.82}`
- `{"cause": "manual label did not mark the audio-verified block", "goldIndex": 1, "kind": "missedBlock", "slug": "everyday-things"}`
- `{"cause": "manual label did not mark the audio-verified block", "goldIndex": 2, "kind": "missedBlock", "slug": "everyday-things"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 0, "slug": "everyday-things"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 2, "slug": "everyday-things"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 3, "slug": "everyday-things"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 4, "slug": "everyday-things"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 5, "slug": "everyday-things"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 6, "slug": "everyday-things"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 7, "slug": "everyday-things"}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": 0.0, "goldIndex": 0, "kind": "boundaryDrift", "predictedIndex": 3, "slug": "p1-matt-tommy", "startErrorSec": 88.44}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -14.7, "goldIndex": 2, "kind": "boundaryDrift", "predictedIndex": 10, "slug": "p1-matt-tommy", "startErrorSec": 0.0}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -1.32, "goldIndex": 3, "kind": "boundaryDrift", "predictedIndex": 12, "slug": "p1-matt-tommy", "startErrorSec": 0.0}`
- `{"cause": "manual label did not mark the audio-verified block", "goldIndex": 1, "kind": "missedBlock", "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 0, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 1, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 2, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 4, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 5, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 6, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 7, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 8, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 9, "slug": "p1-matt-tommy"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 11, "slug": "p1-matt-tommy"}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -0.0, "goldIndex": 0, "kind": "boundaryDrift", "predictedIndex": 1, "slug": "waveform", "startErrorSec": 14.4}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -59.7, "goldIndex": 1, "kind": "boundaryDrift", "predictedIndex": 3, "slug": "waveform", "startErrorSec": 0.0}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -16.56, "goldIndex": 3, "kind": "boundaryDrift", "predictedIndex": 11, "slug": "waveform", "startErrorSec": 0.0}`
- `{"cause": "manual label did not mark the audio-verified block", "goldIndex": 2, "kind": "missedBlock", "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 0, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 2, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 4, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 5, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 6, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 7, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 8, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 9, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 10, "slug": "waveform"}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 12, "slug": "waveform"}`

## Attempt 2 disagreements

- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -4.02, "goldIndex": 1, "kind": "boundaryDrift", "predictedIndex": 1, "slug": "indicator", "startErrorSec": 0.0}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": 0.0, "goldIndex": 1, "kind": "boundaryDrift", "predictedIndex": 1, "slug": "everyday-things", "startErrorSec": -1.26}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -1.32, "goldIndex": 3, "kind": "boundaryDrift", "predictedIndex": 4, "slug": "p1-matt-tommy", "startErrorSec": 0.0}`
- `{"cause": "manual label marked a block absent from audio-verified truth", "kind": "falsePositive", "predictedIndex": 1, "slug": "p1-matt-tommy"}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": 0.0, "goldIndex": 2, "kind": "boundaryDrift", "predictedIndex": 2, "slug": "waveform", "startErrorSec": -10.8}`
- `{"cause": "manual block boundary differs from the audio-verified span; re-read the transition line before a retry", "endErrorSec": -2.1, "goldIndex": 3, "kind": "boundaryDrift", "predictedIndex": 3, "slug": "waveform", "startErrorSec": 0.0}`

