# W3 Core ML export spike

| Model | Conversion rung/status | Latency per 60-min episode | Compute placement |
|---|---|---:|---|
| modernbert | failed | not benchmarked | not benchmarked |
| minilm | failed | not benchmarked | not benchmarked |

**Verdict:** `minilm-primary-modernbert-distillation-teacher`

ModernBERT requires conversion success and <=45s per 60-minute episode; otherwise MiniLM is primary.
