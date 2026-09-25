#!/bin/zsh
# One-shot continuity guard for the long local training campaign. Wait for the
# foreground controller to exit, then rerun the same identity-checked campaign.
# Completed child runs are reused; interrupted children resume atomically.
set -eu
watched_pid="$1"
while kill -0 "$watched_pid" 2>/dev/null; do
  sleep 30
done
cd ad-detection-model
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1
exec .venv/bin/python -m text_ads.campaign runs/full-v1
