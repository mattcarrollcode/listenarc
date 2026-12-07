#!/usr/bin/env bash
# Downloads the structure model's weights and merges into
# app/ListenArc/Resources/StructureModel and checks their SHA-256 against
# scripts/structure-model.json. They are too large to commit (about 500 MB),
# so they live in a GitHub Release. Does nothing when the files already match.
#
#   scripts/fetch-model.sh
#   LISTENARC_MODEL_URL=file:///path/to/asset.tar scripts/fetch-model.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPEC="$REPO_ROOT/scripts/structure-model.json"
DEST="$REPO_ROOT/app/ListenArc/Resources/StructureModel"

field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$SPEC" "$1"; }
files() { python3 -c 'import json,sys; [print(h, p) for p, h in json.load(open(sys.argv[1]))["files"].items()]' "$SPEC"; }
matches() {  # <dir>: every listed file is present with its hash
  local dir="$1" hash path
  while read -r hash path; do
    [[ -f "$dir/$path" ]] || return 1
    [[ "$(shasum -a 256 "$dir/$path" | cut -d' ' -f1)" == "$hash" ]] || return 1
  done < <(files)
}

if matches "$DEST"; then
  echo "structure model already present ($(field artifact))"
  exit 0
fi

URL="${LISTENARC_MODEL_URL:-$(field url)}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/listenarc-model.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
echo "downloading $(field artifact) from $URL"
curl --fail --location --proto '=https,file' --output "$WORK/asset.tar" "$URL"
mkdir "$WORK/files"
tar -xf "$WORK/asset.tar" -C "$WORK/files"
matches "$WORK/files" || { echo "downloaded files do not match scripts/structure-model.json" >&2; exit 1; }

while read -r _ path; do
  mkdir -p "$(dirname "$DEST/$path")"
  mv -f "$WORK/files/$path" "$DEST/$path"
done < <(files)
echo "installed $(field artifact) into ${DEST#"$REPO_ROOT"/}"
