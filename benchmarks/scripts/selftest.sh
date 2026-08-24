#!/bin/bash
# Oracle self-test: validates the chunking + stitching timestamp math without
# needing the language model. See ASSESSMENT.md §4.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
for slug in indicator everyday-things p1-matt-tommy waveform; do
  "$ROOT/analyze/.build/release/analyze" \
    --transcript "$ROOT/data/transcripts/$slug.json" --slug "$slug" \
    --out "$ROOT/data/analysis" --selftest "$ROOT/ground_truth/ads.json" \
    | grep -E "SELFTEST|MISSING" || fail=1
  [ "${PIPESTATUS[0]}" -ne 0 ] && fail=1
done
exit $fail
