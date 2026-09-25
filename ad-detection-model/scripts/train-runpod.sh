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
campaign_dir=runs/timing-v1
# Fastest setting measured by `benchmark`; the campaign recipe records it.
setting() {
  python - "$1" <<'PY'
import json, sys
print(json.load(open("runs/runpod-benchmark.json"))["selected"][sys.argv[1]])
PY
}
smoke() {
  local architecture="$1"
  python -m text_ads.train --run "runs/runpod-smoke-$architecture" --architecture "$architecture" \
    --device cuda --precision bf16 --epochs 1 --train-limit 1 --selection-limit 1 \
    --max-length 2048 --overlap 512 --batch 16 --checkpoint-every-windows 16 \
    --microbatch "$(setting microbatch)" --attention "$(setting attention)" \
    --cache-dir "$campaign_dir/window-cache"
}
case "${1:-}" in
  benchmark)
    shift
    python -m text_ads.runpod preflight
    python -m text_ads.runpod benchmark "$@"   # e.g. --price 0.49
    ;;
  smoke)
    smoke timed
    smoke text
    ;;
  resume-check)
    # Kill a fresh timed smoke right after its first mid-epoch checkpoint, then
    # prove the rerun resumes from it (not from scratch) and completes.
    run=runs/runpod-resume-check
    rm -rf "$run"
    args=(--run "$run" --architecture timed --device cuda --precision bf16 --epochs 1
          --train-limit 3 --selection-limit 1 --batch 16 --checkpoint-every-windows 16
          --microbatch "$(setting microbatch)" --attention "$(setting attention)"
          --cache-dir "$campaign_dir/window-cache")
    python -m text_ads.train "${args[@]}" & pid=$!
    until [[ -f "$run/training-state.pt" ]] || ! kill -0 "$pid" 2>/dev/null; do sleep 0.5; done
    kill -9 "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
    [[ -f "$run/training-state.pt" && ! -f "$run/training-result.json" ]] \
      || { echo 'Did not stop mid-epoch after a checkpoint; inspect the run.' >&2; exit 1; }
    python -m text_ads.train "${args[@]}" --resume
    ;;
  campaign)
    stage="${2:?Usage: campaign A|B}"
    python -m text_ads.runpod preflight
    python -m text_ads.runpod ready
    mkdir -p "$campaign_dir"
    # flock prevents duplicate trainers sharing the same checkpoint directory.
    flock -n "$campaign_dir/.campaign.lock" \
      python -m text_ads.campaign "$campaign_dir" --stage "$stage" --device cuda --precision bf16 \
        --microbatch "$(setting microbatch)" --attention "$(setting attention)" \
      2>&1 | tee -a "$campaign_dir/campaign-console.log"
    ;;
  status)
    log="$campaign_dir/campaign-console.log"
    if flock -n "$campaign_dir/.campaign.lock" true 2>/dev/null; then echo "campaign: not running"; else echo "campaign: RUNNING"; fi
    [[ -f "$log" ]] && grep -E '"event": "(training|checkpoint_saved|epoch_started)"|"epoch": [0-9]+, "selection_loss"' "$log" | tail -3
    [[ -f "$campaign_dir/stage-a-gate.json" ]] && { echo "stage A gate:"; cat "$campaign_dir/stage-a-gate.json"; }
    nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total --format=csv,noheader
    ;;
  export)
    python -m text_ads.runpod export --campaign "$campaign_dir"
    ;;
  *) echo "Usage: bash $0 {benchmark [--price P]|smoke|resume-check|campaign A|B|status|export}" >&2; exit 2 ;;
esac
