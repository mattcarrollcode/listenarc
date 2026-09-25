#!/bin/bash
# Only deletes the two previously identified, quarantined legacy artifact trees.
# No arguments: preview only. --delete: requires interactive confirmation.
# Deletion is permanent; this script does NOT create a backup.
set -euo pipefail

case "${1:-}" in
  '') cleanup_mode=preview ;;
  --delete) cleanup_mode=delete ;;
  *) echo "Usage: bash $0 [--delete]" >&2; exit 2 ;;
esac
if (( $# > 1 )); then
  echo "Too many arguments." >&2
  exit 2
fi

cleanup_root=/private/tmp/listenarc-retired-training-20260924
cleanup_targets=(
  /private/tmp/listenarc-retired-training-20260924/ad-detection-model/data/quality
  /private/tmp/listenarc-retired-training-20260924/ad-detection-model/data/production-training
)

# Reject symlinked/replaced parent paths; never expand deletion to a parent tree.
for cleanup_parent in \
  "$cleanup_root" \
  "$cleanup_root/ad-detection-model" \
  "$cleanup_root/ad-detection-model/data"; do
  if [[ -L "$cleanup_parent" || ! -d "$cleanup_parent" ]]; then
    echo "Refusing: missing or symlinked directory: $cleanup_parent" >&2
    exit 1
  fi
  if [[ "$(cd "$cleanup_parent" && pwd -P)" != "$cleanup_parent" ]]; then
    echo "Refusing: physical path differs: $cleanup_parent" >&2
    exit 1
  fi
done

for cleanup_target in "${cleanup_targets[@]}"; do
  if [[ -L "$cleanup_target" ]]; then
    echo "Refusing symlink: $cleanup_target" >&2
    exit 1
  elif [[ -e "$cleanup_target" ]]; then
    [[ -d "$cleanup_target" ]] || { echo "Not a directory: $cleanup_target" >&2; exit 1; }
    /usr/bin/du -sh "$cleanup_target"
  else
    echo "Already absent: $cleanup_target"
  fi
done

echo
echo 'Scope: ONLY the two legacy directories listed above.'
echo 'Preserves the current 1,000-pair corpus, human32 reviews, backups,'
echo 'active training runs, model cache, and all other quarantined files.'
if [[ "$cleanup_mode" == preview ]]; then
  echo 'Preview only. Nothing deleted. Use --delete to request deletion.'
  exit 0
fi

echo 'WARNING: Permanent deletion, not Trash. Recovery requires an existing backup.'
read -r -p 'Type DELETE RETIRED TRAINING to confirm: ' cleanup_confirmation
[[ "$cleanup_confirmation" == 'DELETE RETIRED TRAINING' ]] || { echo 'Cancelled.'; exit 1; }

for cleanup_target in "${cleanup_targets[@]}"; do
  [[ ! -L "$cleanup_target" ]] || { echo "Refusing symlink: $cleanup_target" >&2; exit 1; }
  if [[ -d "$cleanup_target" ]]; then
    /bin/rm -rf -- "$cleanup_target"
    echo "Permanently deleted: $cleanup_target"
  fi
done
