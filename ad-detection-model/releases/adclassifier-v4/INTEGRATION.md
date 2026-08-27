# AdClassifier v4 integration

Use the bundled tokenizer to build fixed 512-token windows with a 256-token stride. The model emits two logits per token; softmax class 1 is the ad probability. Average attended token probabilities back to exactly one probability per transcript line. Thresholding and segment decoding remain external to the model.

`calibration.json` intentionally contains an identity mapping: every curated episode was used for training, so fitting a calibrator would not be untouched evidence. `engineeringReady=true` confirms artifact integrity, Core ML parity, and device latency. Held-out quality and the ship-gate result are recorded separately in `evaluation.json` and `config.json`.
