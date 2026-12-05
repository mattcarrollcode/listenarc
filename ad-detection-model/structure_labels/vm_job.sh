#!/bin/bash
# Startup script for a labeling TPU VM (see session.py). It serves Gemma 4
# with vLLM and labels the queue, copying logs and results to the bucket.
# When every request has an answer and the results are in the bucket, the
# VM deletes itself. If anything goes wrong before then, it is kept so the
# failure can be fixed on it: edit /tmp/label-job/structure_labels and rerun
# with `sudo bash /tmp/label-job/run.sh`, which deletes the VM once it
# succeeds. A VM that loses the start lock deletes itself, as a duplicate.
set -u

attr() { curl -sf -H "Metadata-Flavor: Google" \
  "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1"; }
WORK=/tmp/label-job
mkdir -p "$WORK"
cat > "$WORK/env.sh" <<EOF
JOB=$(attr job)
TPU=$(attr tpu-name)
QR=$(attr qr-name)
ZONE=$(attr tpu-zone)
MODEL=$(attr model)
IMAGE=$(attr image)
MAXLEN=$(attr max-model-len)
TP=$(attr tp)
HOURS=$(attr max-hours)
CONCURRENCY=$(attr concurrency)
WORK=$WORK
LOG=$WORK/log.txt
EOF
. "$WORK/env.sh"
exec > >(tee -a "$LOG") 2>&1
echo "$(date -u +%FT%TZ) start $TPU $JOB"

# Requests are queued in several zones; only the first VM to start works.
echo "$TPU" > "$WORK/lock"
if ! gcloud storage cp "$WORK/lock" "$JOB/lock" --if-generation-match=0 --quiet; then
  echo "another VM holds the lock; deleting this duplicate"
  gcloud compute tpus queued-resources delete "$QR" --zone "$ZONE" --force --quiet --async \
    || gcloud compute tpus tpu-vm delete "$TPU" --zone "$ZONE" --quiet --async
  exit 0
fi

# Copies logs and results to the bucket every two minutes, detached so it
# outlives this script and any rerun.
cat > "$WORK/sync.sh" <<'EOF'
. /tmp/label-job/env.sh
while true; do
  gcloud storage cp "$WORK/results.jsonl" "$JOB/results.jsonl" --quiet 2>/dev/null
  gcloud storage cp "$LOG" "$JOB/log.txt" --quiet 2>/dev/null
  gcloud storage cp "$WORK/vllm.log" "$JOB/vllm.log" --quiet 2>/dev/null
  sleep 120
done
EOF
nohup bash "$WORK/sync.sh" >/dev/null 2>&1 &

# Labels the queue against the running server; rerunnable by hand. Exit
# codes: 0 done (the VM then deletes itself), 3 some requests failed,
# 5 the server died, 6 the server never became healthy, 7 the results did
# not reach the bucket, 124 the time limit; anything else from the client.
cat > "$WORK/run.sh" <<'EOF'
. /tmp/label-job/env.sh
exec >> "$LOG" 2>&1
rm -f "$WORK/exit-code"
gcloud storage rm "$JOB/exit-code" --quiet 2>/dev/null
code=0
for _ in $(seq 1 240); do
  curl -sf http://127.0.0.1:8000/health >/dev/null && break
  if [ "$(docker inspect -f '{{.State.Running}}' vllm 2>/dev/null)" != "true" ]; then
    echo "vLLM container stopped before serving:"
    docker logs --tail 40 vllm 2>&1
    code=5
    break
  fi
  sleep 15
done
if [ "$code" = 0 ] && ! curl -sf http://127.0.0.1:8000/health >/dev/null; then
  echo "vLLM not healthy after 60 minutes"
  code=6
fi
if [ "$code" = 0 ]; then
  echo "$(date -u +%FT%TZ) vLLM serving"
  cd "$WORK" && timeout "${HOURS}h" python3 -m structure_labels.serve_client \
    queue.jsonl results.jsonl --model "$MODEL" --concurrency "$CONCURRENCY" \
    --max-context "$MAXLEN"
  code=$?
fi
if [ "$code" = 0 ]; then
  # Stop the periodic copy so it cannot overwrite these final results.
  pkill -f "$WORK/sync.sh"
  gcloud storage cp "$WORK/results.jsonl" "$JOB/results.jsonl" --quiet || code=7
fi
if [ "$code" = 0 ]; then
  echo "$(date -u +%FT%TZ) exit 0; all work done, deleting this VM"
else
  echo "$(date -u +%FT%TZ) exit $code (VM kept for a fix and rerun)"
  gcloud storage cp "$WORK/results.jsonl" "$JOB/results.jsonl" --quiet 2>/dev/null
fi
gcloud storage cp "$LOG" "$JOB/log.txt" --quiet
gcloud storage cp "$WORK/vllm.log" "$JOB/vllm.log" --quiet 2>/dev/null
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

gcloud storage cp "$JOB/input/*" "$WORK/" --quiet || fail "could not copy the job input" 2
gcloud storage cp "$JOB/results.jsonl" "$WORK/results.jsonl" --quiet 2>/dev/null \
  && echo "resuming: $(wc -l < "$WORK/results.jsonl") results already done"
tar xzf "$WORK/code.tgz" -C "$WORK" || fail "could not unpack the code" 2

command -v docker >/dev/null || { apt-get update -q && apt-get install -yq docker.io; } \
  || fail "no docker" 3
mkdir -p /dev/shm/hf
# Weights go to /dev/shm: the host has far more memory than boot disk.
# The image's entrypoint runs its arguments as a command, so name it.
docker run -d --name vllm --privileged --network host --shm-size 16G \
  -v /dev/shm:/dev/shm -v /dev/shm/hf:/root/.cache/huggingface \
  "$IMAGE" \
  vllm serve "$MODEL" \
    --tensor-parallel-size "$TP" \
    --max-model-len "$MAXLEN" \
    --limit-mm-per-prompt '{"image": 0, "audio": 0}' \
    --enable-prefix-caching \
    --host 127.0.0.1 --port 8000 || fail "vLLM container did not start" 4
nohup bash -c "docker logs -f vllm > $WORK/vllm.log 2>&1" >/dev/null 2>&1 &

bash "$WORK/run.sh"
