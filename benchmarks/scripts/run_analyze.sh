#!/bin/bash
# Chapters + ad detection over every transcript. Safe to re-run: completed
# chunk-passes are skipped via the per-episode checkpoint file.
#
# Exits 64 per episode if Apple Intelligence is unavailable (see ASSESSMENT.md §1).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/analyze/.build/release/analyze"
OUT="$ROOT/data/analysis"
MODE="${MODE:-both}"
mkdir -p "$OUT"
for slug in indicator everyday-things p1-matt-tommy waveform; do
  echo "########## $slug"
  "$BIN" --transcript "$ROOT/data/transcripts/$slug.json" --slug "$slug" \
         --out "$OUT" --mode "$MODE" "$@"
  echo "########## $slug exit=$?"
done
