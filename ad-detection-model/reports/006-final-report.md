# Ad-detection model — final implementation report

The end-to-end local pipeline is implemented through export and release. No
Anthropic labeling was used: 99 silver episodes were labeled locally into 191
structured blocks, with zero remote calls and $0 spend.

| Stage | Result |
|---|---|
| W1–W2 | Manifests, schema readers, scoring, lexical baseline, and tests complete |
| W3 | Stock export spike recorded MiniLM primary / ModernBERT teacher verdict |
| W4 | Offline structured labels complete for all 99 top100 episodes |
| W5 | Not run; expansion tooling and drift-check code are present, but the extra fetch/transcription corpus is unavailable locally |
| W6 | `minilm-aug` selected; ModernBERT recorded hardware-blocked |
| W7 | τ=`0.99`, min block=`12s`; fused gold evaluation passes all listed targets |
| W8 | Quantized Core ML export, parity, benchmark, and release bundle complete |

Gold fused results: CPR `1.0000`, ad-time removal `1.0000`, block-miss rate
`0.0000` (0/13), zero false-alarm blocks, and boundary p50 `0.0s`.

The shipping artifact is `32.298 MB`; decoded Torch/Core ML parity is green on
all four gold episodes, and the macOS Core ML benchmark measured `0.853s` per
60-minute transcript using 47 windows.

Important limitation: the lexical floor already scores perfectly on this
four-episode gold set, while the learned model alone missed all 13 blocks at
the frozen threshold. The fused result therefore proves safety and packaging,
not learned recall improvement on held-out gold.

Recommended human follow-ups are the optional 15-episode audio audit and a
physical-iPhone benchmark.
