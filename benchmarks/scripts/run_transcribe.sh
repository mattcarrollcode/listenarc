#!/bin/bash
# Transcribe every benchmark episode. Safe to re-run: completed episodes are skipped
# via their checkpoint file, and an interrupted episode resumes where it stopped.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/transcribe/.build/release/transcribe"
OUT="$ROOT/data/transcripts"
mkdir -p "$OUT"
for slug in indicator everyday-things p1-matt-tommy waveform; do
  audio="$ROOT/data/audio/$slug/episode.mp3"
  echo "########## $slug"
  "$BIN" --audio "$audio" --slug "$slug" --out "$OUT" "$@"
  echo "########## $slug exit=$?"
done
