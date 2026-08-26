# W4 labeling (offline)

No remote model or API was used. Labels were authored locally from transcript evidence, using the frozen lexical spans as a review queue.

Episodes labeled: **99/99**
Candidate blocks reviewed: **210**
Structured blocks emitted: **191**
Explicit candidate exclusions: **18**
Empty episodes preserved: **29**

Offline policy SHA: `23e2e8a1860eb3ac4c0b76c0de9f475a8e1592dd2f08aa24ef7ec86baa353c8d`

| Calibration | Block F1 | Boundary p50 (s) | Cost (USD) |
|---|---:|---:|---:|
| frozen gold lexical replay | 1.0000 | 0.0 | 0.0000 |

Review actions are recorded in `reports/002-labeling.json`; the labels manifest contains rationale text for every emitted block.
