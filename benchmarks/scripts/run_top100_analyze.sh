#!/bin/bash
# Run Apple's FoundationModels chapter/ad analyzer over the top-100 corpus.
# Set MODE=chapters to avoid the ad pass when chapters are the only target.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MANIFEST="${TOP100_MANIFEST:-$ROOT/data/top100/manifest.json}"
BIN="${ANALYZE_BIN:-$ROOT/analyze/.build/release/analyze}"
TRANSCRIPTS="${TOP100_TRANSCRIPT_OUT:-$ROOT/data/transcripts/top100}"
OUT="${TOP100_ANALYSIS_OUT:-$ROOT/data/analysis/top100}"
MODE="${MODE:-both}"
mkdir -p "$OUT"

if [ ! -x "$BIN" ]; then
  echo "missing analyze binary: $BIN (run swift build --package-path analyze -c release)" >&2
  exit 2
fi
if [ ! -f "$MANIFEST" ]; then
  echo "missing top-100 manifest: $MANIFEST (run fetch_top100.py first)" >&2
  exit 2
fi

fail=0
while IFS=$'\t' read -r slug transcript; do
  [ -n "$slug" ] || continue
  path="$ROOT/$transcript"
  if [ ! -f "$path" ]; then
    echo "########## $slug skipped (missing transcript $path)"
    fail=1
    continue
  fi
  echo "########## $slug"
  "$BIN" --transcript "$path" --slug "$slug" --out "$OUT" --mode "$MODE" "$@"
  status=$?
  echo "########## $slug exit=$status"
  [ "$status" -eq 0 ] || fail=1
done < <(python3 - "$MANIFEST" <<'PY'
import json, os, sys
with open(sys.argv[1], encoding="utf-8") as f:
    manifest = json.load(f)
for row in manifest.get("episodes", []):
    ranks = [int(value) for value in os.environ.get("TOP100_RANKS", "").split(",") if value.strip().isdigit()]
    if ranks and int(row.get("rank", 0)) not in ranks:
        continue
    slug = str(row.get("slug", ""))
    transcript = str(row.get("transcript", ""))
    print("\t".join((slug, transcript)))
PY
)
exit "$fail"
