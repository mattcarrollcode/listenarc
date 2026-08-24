#!/bin/bash
# Transcribe every ready episode in data/top100/manifest.json on macOS.
# The Swift tool checkpoints each episode, so an interrupted corpus run resumes.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MANIFEST="${TOP100_MANIFEST:-$ROOT/data/top100/manifest.json}"
BIN="${TRANSCRIBE_BIN:-$ROOT/transcribe/.build/release/transcribe}"
OUT="${TOP100_TRANSCRIPT_OUT:-$ROOT/data/transcripts/top100}"
mkdir -p "$OUT"

if [ ! -x "$BIN" ]; then
  echo "missing transcribe binary: $BIN (run swift build --package-path transcribe -c release)" >&2
  exit 2
fi
if [ ! -f "$MANIFEST" ]; then
  echo "missing top-100 manifest: $MANIFEST (run fetch_top100.py first)" >&2
  exit 2
fi

fail=0
while IFS=$'\t' read -r slug audio; do
  [ -n "$slug" ] || continue
  if [ -z "$audio" ]; then
    echo "########## $slug skipped (manifest has no downloaded audio)"
    continue
  fi
  echo "########## $slug"
  "$BIN" --audio "$ROOT/$audio" --slug "$slug" --out "$OUT" "$@"
  status=$?
  echo "########## $slug exit=$status"
  if [ "$status" -eq 64 ]; then
    echo "transcription blocked by a host-wide speech asset problem; stopping corpus run" >&2
    fail=1
    break
  fi
  [ "$status" -eq 0 ] || fail=1
done < <(python3 - "$MANIFEST" <<'PY'
import json, os, sys
with open(sys.argv[1], encoding="utf-8") as f:
    manifest = json.load(f)
for row in manifest.get("episodes", []):
    ranks = [int(value) for value in os.environ.get("TOP100_RANKS", "").split(",") if value.strip().isdigit()]
    if ranks and int(row.get("rank", 0)) not in ranks:
        continue
    print("\t".join((str(row.get("slug", "")), str(row.get("audio", "")))))
PY
)
exit "$fail"
