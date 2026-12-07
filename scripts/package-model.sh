#!/usr/bin/env bash
# Maintainers: packs the structure model's large files into the Release asset
# that scripts/fetch-model.sh downloads, after checking them against
# scripts/structure-model.json. Upload the printed file to a release tagged
# with the artifact ID, then update "url" if the tag or repository changed.
#
#   scripts/package-model.sh [output-dir]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEC="$REPO_ROOT/scripts/structure-model.json"
SOURCE="$REPO_ROOT/app/ListenArc/Resources/StructureModel"
OUT="${1:-$REPO_ROOT/app/build}"

artifact="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["artifact"])' "$SPEC")"
paths=()
while read -r hash path; do
  actual="$(shasum -a 256 "$SOURCE/$path" | cut -d' ' -f1)"
  [[ "$actual" == "$hash" ]] || { echo "$path is $actual, expected $hash; update scripts/structure-model.json" >&2; exit 1; }
  paths+=("$path")
done < <(python3 -c 'import json,sys; [print(h, p) for p, h in json.load(open(sys.argv[1]))["files"].items()]' "$SPEC")

mkdir -p "$OUT"
# Plain tar: fp16 weights barely compress. Fixed owner and order so the
# asset is the same bytes every time.
tar --uid 0 --gid 0 --uname '' --gname '' -cf "$OUT/$artifact.tar" -C "$SOURCE" "${paths[@]}"
echo "$OUT/$artifact.tar"
shasum -a 256 "$OUT/$artifact.tar"
