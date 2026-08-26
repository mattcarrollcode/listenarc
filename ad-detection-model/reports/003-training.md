# W6 training

| Run | CPR | Ad removal | Block misses | Blocks | False alarms | Boundary p50 start/end |
|---|---:|---:|---:|---:|---:|---:|
| minilm | 0.9981 | 0.9281 | 1 | 45/46 | 3 | 0.0000 / 0.0000 |
| modernbert | — | — | — | —/— | — | — / — |
| minilm-aug | 0.9981 | 0.9281 | 1 | 45/46 | 3 | 0.0000 / 0.0000 |

Selected unaugmented: `minilm`; augmented run: `minilm-aug`. ModernBERT was recorded as hardware-blocked; W3 already selected MiniLM primary.
