#!/usr/bin/env bash
# Run from any directory. Installs only into this checkout's .venv-runpod, which
# lives on the Pod's /workspace volume disk and survives Pod restarts.
set -euo pipefail
training_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$training_dir"
[[ "$(uname -s)" == Linux ]] || { echo 'Run this on the Linux Pod, not your Mac.' >&2; exit 1; }
command -v nvidia-smi >/dev/null || { echo 'NVIDIA driver unavailable.' >&2; exit 1; }
python_bin="${PYTHON_BIN:-python3}"
"$python_bin" -c 'import sys; assert sys.version_info[:2] in ((3,11),(3,12)), "Use the template Python 3.11 or 3.12 interpreter (PYTHON_BIN)"'
# The bundle receipt (SOURCE-RECEIPT.json, copied beside ad-detection-model/)
# must match every extracted file before anything is installed or run.
receipt="${LISTENARC_SOURCE_RECEIPT:-$training_dir/SOURCE-RECEIPT.json}"
[[ -f "$receipt" ]] || { echo "Missing $receipt; copy it from /workspace/bundles/<commit>/." >&2; exit 1; }
"$python_bin" -m text_ads.bundle verify --receipt "$receipt" --root "$(dirname "$training_dir")"
"$python_bin" -m venv .venv-runpod
source .venv-runpod/bin/activate
export HF_HOME="$training_dir/runs/runpod-cache/huggingface"
export PIP_CACHE_DIR="$training_dir/runs/runpod-cache/pip"
python -m pip install 'pip==25.2'
python -m pip install 'torch==2.8.0' --index-url https://download.pytorch.org/whl/cu128
python -m pip install -r requirements-runpod.txt
python -m pip check
python -m text_ads.runpod restore
python -m text_ads.runpod download
python -m text_ads.runpod preflight
echo 'Setup complete. Next: bash scripts/train-runpod.sh benchmark --price <GPU $/hour>'
