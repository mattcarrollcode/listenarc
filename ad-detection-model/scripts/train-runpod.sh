#!/usr/bin/env bash
set -euo pipefail
training_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$training_dir"
source .venv-runpod/bin/activate
export HF_HOME="$training_dir/runs/runpod-cache/huggingface"
export HF_HUB_OFFLINE=1
export TRANSFORMERS_OFFLINE=1
export TOKENIZERS_PARALLELISM=false
export PYTHONUNBUFFERED=1
case "${1:-}" in
  benchmark)
    python -m text_ads.runpod preflight
    python -m text_ads.runpod benchmark
    ;;
  smoke)
    python -m text_ads.train --run runs/runpod-smoke --device cuda --precision bf16 \
      --epochs 1 --train-limit 1 --selection-limit 1 --max-length 2048 --overlap 512 \
      --batch 16 --checkpoint-every-windows 16
    ;;
  campaign)
    python -m text_ads.runpod preflight
    python -m text_ads.runpod ready
    mkdir -p runs/runpod-a100-v1
    # flock prevents duplicate trainers sharing the same checkpoint directory.
    flock -n runs/runpod-a100-v1/.campaign.lock \
      python -m text_ads.campaign runs/runpod-a100-v1 --device cuda --precision bf16 \
      2>&1 | tee -a runs/runpod-a100-v1/console.log
    ;;
  export)
    python -m text_ads.runpod export --campaign runs/runpod-a100-v1
    ;;
  *) echo "Usage: bash $0 {benchmark|smoke|campaign|export}" >&2; exit 2 ;;
esac
