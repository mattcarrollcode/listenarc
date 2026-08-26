# AdClassifier v1 integration

The shipped classifier is a fixed-shape token classifier. The app must:

1. Read transcript lines in order as `{start, end, text}`.
2. Prepend `\n` to each line before tokenization.
3. Pack whole lines into `windowTokens` tokens, reserve two special-token
   positions, and start the next window at `strideTokens` snapped to a line.
4. Run Core ML once per window and compute `softmax(logits)[ad]` per token.
5. Average token probabilities per line and then across windows. Mark lines at
   or above `threshold`; merge runs separated by at most `mergeGapLines`.
6. Drop model blocks shorter than `minBlockSec`.
7. Union the model blocks with the lexical detector's blocks. Merge overlap or
   gaps up to one second. Never subtract from a lexical block.

The bundled sample is the acceptance test: its expected JSON contains the
final fused block boundaries in seconds and line indices.
