#!/usr/bin/env bash
# Prints the app's signing team and identifiers as shell assignments:
#
#   eval "$(scripts/app-identity.sh)"
#
# Read from app/Config/ListenArc.xcconfig, then the git-ignored
# app/Config/Local.xcconfig, so scripts sign with the same team and IDs as
# Xcode builds do.
set -euo pipefail
config="$(cd "$(dirname "${BASH_SOURCE[0]}")/../app/Config" && pwd)"
files=("$config/ListenArc.xcconfig")
[[ -f "$config/Local.xcconfig" ]] && files+=("$config/Local.xcconfig")
awk -F'=' '
  /^[[:space:]]*(DEVELOPMENT_TEAM|LISTENARC_[A-Z_]+)[[:space:]]*=/ {
    key = $1; value = $2
    gsub(/[[:space:]]/, "", key); gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
    values[key] = value
  }
  END { for (key in values) printf "%s=%s\n", key, values[key] }
' "${files[@]}" | sort
