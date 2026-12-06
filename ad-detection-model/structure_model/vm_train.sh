#!/bin/bash
# Startup script for a training TPU VM (see structure_model/session.py). It
# installs JAX, runs the fine-tuning sweep and copies logs and results to the
# bucket. When the sweep is done and its results are in the bucket, the VM
# deletes itself. If anything goes wrong before then, it is kept so the
# failure can be fixed on it: rerun with `sudo bash /tmp/train-job/run.sh`,
# which deletes the VM once it succeeds. A VM that loses the start lock
# deletes itself, as a duplicate.
set -u

attr() { curl -sf -H "Metadata-Flavor: Google" \
  "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1"; }
WORK=/tmp/train-job
mkdir -p "$WORK"
cat > "$WORK/env.sh" <<EOF
JOB=$(attr job)
TPU=$(attr tpu-name)
QR=$(attr qr-name)
ZONE=$(attr tpu-zone)
HOURS=$(attr max-hours)
WORK=$WORK
LOG=$WORK/log.txt
EOF
. "$WORK/env.sh"
exec > >(tee -a "$LOG") 2>&1
echo "$(date -u +%FT%TZ) start $TPU $JOB"

echo "$TPU" > "$WORK/lock"
if ! gcloud storage cp "$WORK/lock" "$JOB/lock" --if-generation-match=0 --quiet; then
  echo "another VM holds the lock; deleting this duplicate"
  gcloud compute tpus queued-resources delete "$QR" --zone "$ZONE" --force --quiet --async \
    || gcloud compute tpus tpu-vm delete "$TPU" --zone "$ZONE" --quiet --async
  exit 0
fi

# Copies logs and run results (not parameters) to the bucket every two
# minutes, detached so it outlives this script and any rerun.
cat > "$WORK/sync.sh" <<'EOF'
. /tmp/train-job/env.sh
while true; do
  gcloud storage rsync -r -x '.*params\.npz$' "$WORK/runs" "$JOB/runs" --quiet 2>/dev/null
  gcloud storage cp "$LOG" "$JOB/log.txt" --quiet 2>/dev/null
  sleep 120
done
EOF

# Runs the sweep; rerunnable by hand. Exit codes: 0 done (the VM then
# deletes itself), 7 the results did not reach the bucket, 124 the time
# limit; anything else from the sweep.
cat > "$WORK/run.sh" <<'EOF'
. /tmp/train-job/env.sh
exec >> "$LOG" 2>&1
rm -f "$WORK/exit-code"
gcloud storage rm "$JOB/exit-code" --quiet 2>/dev/null
cd "$WORK/code"
echo "$(date -u +%FT%TZ) sweep starting"
timeout "${HOURS}h" "$WORK/venv/bin/python" -u -m structure_model.sweep "$WORK/runs" \
  --base "$WORK/base" --windows "$WORK/windows-2k" --windows-4k "$WORK/windows-4k" \
  --corpus "$WORK/corpus"
code=$?
if [ "$code" = 0 ]; then
  # Stop the periodic copy so it cannot race these final copies.
  pkill -f "$WORK/sync.sh"
  gcloud storage rsync -r "$WORK/runs" "$JOB/runs" --quiet || code=7
fi
if [ "$code" = 0 ]; then
  echo "$(date -u +%FT%TZ) exit 0; all work done, deleting this VM"
else
  echo "$(date -u +%FT%TZ) exit $code (VM kept for a fix and rerun)"
  gcloud storage rsync -r -x '.*params\.npz$' "$WORK/runs" "$JOB/runs" --quiet 2>/dev/null
fi
gcloud storage cp "$LOG" "$JOB/log.txt" --quiet
echo "$code" > "$WORK/exit-code"
gcloud storage cp "$WORK/exit-code" "$JOB/exit-code" --quiet
if [ "$code" = 0 ]; then
  gcloud compute tpus queued-resources delete "$QR" --zone "$ZONE" --force --quiet --async \
    || gcloud compute tpus tpu-vm delete "$TPU" --zone "$ZONE" --quiet --async
fi
exit "$code"
EOF

fail() {
  echo "$(date -u +%FT%TZ) setup failed: $1 (VM kept)"
  gcloud storage cp "$LOG" "$JOB/log.txt" --quiet
  echo "$2" > "$WORK/exit-code"
  gcloud storage cp "$WORK/exit-code" "$JOB/exit-code" --quiet
  exit "$2"
}

cd "$WORK"
gcloud storage cp "$JOB/input/*" "$WORK/" --quiet || fail "could not copy the job input" 2
mkdir -p code runs
for archive in code base corpus windows-2k windows-4k; do
  tar xf "$archive.tar" -C "$WORK" || fail "could not unpack $archive" 2
done
# Runs finished by an earlier, preempted VM are not rerun.
gcloud storage rsync -r "$JOB/runs" "$WORK/runs" --quiet 2>/dev/null \
  && echo "resuming: $(ls "$WORK"/runs/*/result.json 2>/dev/null | wc -l) runs already done"
nohup bash "$WORK/sync.sh" >/dev/null 2>&1 &

# JAX needs a newer Python than the TPU image's.
python3 -m pip install -q uv || fail "could not install uv" 3
python3 -m uv venv -q --python 3.12 "$WORK/venv" || fail "could not create the venv" 3
python3 -m uv pip install -q --python "$WORK/venv/bin/python" \
  -r "$WORK/code/structure_model/requirements-tpu.txt" || fail "could not install JAX" 3
"$WORK/venv/bin/python" -c "import jax; d = jax.devices(); print(d); assert d[0].platform == 'tpu'" \
  || fail "JAX sees no TPU" 3

bash "$WORK/run.sh"
