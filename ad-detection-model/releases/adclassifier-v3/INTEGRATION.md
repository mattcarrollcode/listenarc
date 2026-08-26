# AdClassifier v3 integration

The bundled Core ML model is a fixed-shape MiniLM token classifier.  For each
transcript line, prepend a newline before tokenization and pack whole lines
into 512-token windows with a 256-token stride.  Run the model for every
window, compute softmax(logits)[ad] for each token, and average token values
back to the corresponding line.  The runtime must emit exactly one value in
[0, 1] for every input line, in input order.

Apply the bundled isotonic mapping to those raw line values.  The result is
the calibrated per-line probability.  Thresholding, line-run merging, block
duration filtering, and lexical fusion remain outside the model.  A model
block must never subtract from a lexical block.

The release is usable only when config.json says gatePassed=true.  An
experimental bundle explicitly carries gatePassed=false and is not evidence
that the quality, parity, latency, or size gates passed.
