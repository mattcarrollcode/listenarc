# AdClassifier v2 integration

AdClassifier v2 is a fixed-shape token classifier used as a recall layer.
Read lines in order, prepend `\n` before tokenization, pack whole lines into
the configured windows, average token probabilities per line and across
windows, decode model blocks at the selected threshold, and union them with
the lexical detector. The model must never shrink or veto a lexical block.

The bundled sample is a model-originated acceptance fixture: its expected JSON
contains at least one block whose category is `model`.
