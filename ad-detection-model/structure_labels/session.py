"""Run one labeling queue on a TPU VM.

    python -m structure_labels.session runs/structure/pilot

The TPU is requested as Cloud TPU *queued resources*, spot and on-demand,
for several (TPU type, zone) targets at once. Nothing is charged while a
request waits. The first request that becomes active wins and the rest are
cancelled; a lock in the bucket makes sure only one VM ever works on the
queue. The VM's startup script (``vm_job.sh``) labels the queue and copies
logs and results to the bucket. When the job ends, success or failure, the
VM is kept for fixes or a rerun on it, and the session prints the command
that deletes it. If spot capacity is taken back, the session queues again
and the new VM resumes from the results in the bucket. Requests for the
same run already waiting or running are adopted, not doubled. Ctrl-C
cancels waiting requests. TPU time and an on-demand cost ceiling (for the
time this session watched) are written to ``session.json``.
"""

import argparse
import io
import json
from pathlib import Path
import subprocess
import tarfile
import time

PROJECT = "arboreal-harbor-386204"
BUCKET = "gs://listenarc-tpu-386204"
# (type, zone) pairs this project has quota for and that offer the type, as
# of December 4, 2026. v5p-8 is four 95 GB chips: half a v6e-4's speed, but
# the same 4-way split of the model.
# Each target is (type, zone, mode). Spot was reclaimed within minutes three
# times on December 4, so on-demand v6e-4 is queued too, in the zones that
# accept on-demand v6e from this project.
TARGETS = (
    ("v6e-4", "us-east5-a", "spot"), ("v6e-4", "us-east5-b", "spot"),
    ("v6e-4", "us-east1-d", "spot"), ("v6e-4", "us-central1-a", "spot"),
    ("v6e-4", "europe-west4-a", "spot"), ("v6e-4", "us-south1-a", "spot"),
    ("v5p-8", "us-east5-a", "spot"), ("v5p-8", "us-central1-a", "spot"),
    ("v5p-8", "europe-west4-b", "spot"),
    ("v6e-4", "us-east5-a", "on-demand"), ("v6e-4", "us-east5-b", "on-demand"),
    ("v6e-4", "us-south1-a", "on-demand"),
)
RUNTIME = {"v6e": "v2-alpha-tpuv6e", "v5p": "v2-alpha-tpuv5"}
CHIP_HOUR_ON_DEMAND = {"v6e": 2.70, "v5p": 4.20}  # list prices; spot costs less
# Context per TPU type. A v6e-4 has about 51 GB of HBM left for the KV cache
# after Gemma 4 31B's weights, which vLLM said holds at most 60,672 tokens.
MAX_MODEL_LEN = {"v6e": 57_344, "v5p": 73_728}
IMAGE = "vllm/vllm-tpu:gemma4"
SHIPPED = ("__init__.py", "validate.py", "prompt.py", "serve_client.py")
HERE = Path(__file__).resolve().parent
WAITING = {"CREATING", "ACCEPTED", "PROVISIONING", "WAITING_FOR_RESOURCES"}


def chips(tpu_type: str) -> int:
    family, size = tpu_type.split("-")
    # v5p sizes count TensorCores, two per chip; v6e sizes count chips.
    return int(size) // 2 if family == "v5p" else int(size)


def gcloud(*args: str, check: bool = True) -> str:
    command = ["gcloud", *args] + ([] if args[0] == "storage" else [f"--project={PROJECT}"])
    result = subprocess.run(command, capture_output=True, text=True)
    if check and result.returncode:
        raise RuntimeError(f"gcloud {' '.join(args[:4])} failed: {result.stderr.strip()[-800:]}")
    return result.stdout


def code_archive() -> bytes:
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
        for name in SHIPPED:
            tar.add(HERE / name, arcname=f"structure_labels/{name}")
    return buffer.getvalue()


def qr_state(qr: str, zone: str) -> str | None:
    """The request's state, None if it no longer exists, or "UNKNOWN".

    A failed lookup (network, rate limit) is UNKNOWN, never "gone": reading
    it as gone once made the session delete a healthy, working VM.
    """
    result = subprocess.run(["gcloud", "compute", "tpus", "queued-resources", "describe", qr,
                             f"--zone={zone}", "--format=value(state.state)",
                             f"--project={PROJECT}"], capture_output=True, text=True)
    if result.returncode == 0 and result.stdout.strip():
        return result.stdout.strip()
    if "NOT_FOUND" in result.stderr or "not found" in result.stderr.lower():
        return None
    return "UNKNOWN"


def qr_delete(qr: str, zone: str) -> None:
    if qr_state(qr, zone) is not None:
        gcloud("compute", "tpus", "queued-resources", "delete", qr, f"--zone={zone}",
               "--force", "--quiet", "--async", check=False)


def waiting_requests(prefix: str, zones: set[str]) -> dict[str, tuple[str, str, str]]:
    """Requests for this run still waiting or already running: (zone, type, mode, state)."""
    found = {}
    for zone in sorted(zones):
        out = gcloud("compute", "tpus", "queued-resources", "list", f"--zone={zone}",
                     "--format=value(name.basename(),state.state,"
                     "tpu.nodeSpec[0].node.acceleratorType)", check=False)
        for line in out.splitlines():
            parts = line.split("\t")
            if len(parts) >= 2 and parts[0].startswith(prefix) and (
                    parts[1] in WAITING or parts[1] == "ACTIVE"):
                mode = "on-demand" if "-od-" in parts[0] else "spot"
                found[parts[0]] = (zone, parts[2] if len(parts) > 2 and parts[2] else "v6e-4", mode,
                                   parts[1])
    return found


def storage_text(path: str) -> str | None:
    out = subprocess.run(["gcloud", "storage", "cat", path], capture_output=True, text=True)
    return out.stdout if out.returncode == 0 else None


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--target", action="append", metavar="TYPE@ZONE[@on-demand]",
                        help="TPU type, zone and mode to queue for; repeat for several")
    parser.add_argument("--concurrency", type=int, default=16)
    parser.add_argument("--max-hours", type=float, default=6, help="labeling time limit on the VM")
    parser.add_argument("--wait-hours", type=float, default=12, help="how long a request may queue")
    parser.add_argument("--image", default=IMAGE)
    parser.add_argument("--attempts", type=int, default=8, help="VMs started, counting preemptions")
    parser.add_argument("--fresh", action="store_true",
                        help="ignore existing requests (for example ones queued with an older script)")
    args = parser.parse_args()

    targets = ([(*t.split("@")[:2], t.split("@")[2] if t.count("@") == 2 else "spot")
                for t in args.target] if args.target else list(TARGETS))
    job = json.loads((args.run / "job.json").read_text())
    remote = f"{BUCKET}/jobs/{args.run.name}"
    prefix = f"label-{args.run.name}-"
    (args.run / "code.tgz").write_bytes(code_archive())
    for local in ("queue.jsonl", "job.json", "code.tgz"):
        gcloud("storage", "cp", str(args.run / local), f"{remote}/input/{local}", "--quiet")
    gcloud("storage", "rm", f"{remote}/exit-code", "--quiet", check=False)

    stamp = time.strftime("%m%d-%H%M")
    cost, hours_total, attempt = 0.0, 0.0, 0
    live: dict[str, tuple[str, str, str]] = {}  # request name -> (zone, TPU type, mode)
    winner = None
    print(f"{job['requests']} requests; results go to {remote}/results.jsonl", flush=True)

    def cancel(keep=None):
        for qr, (zone, _, _) in list(live.items()):
            if qr != keep:
                qr_delete(qr, zone)
                live.pop(qr)

    try:
        while True:
            attempt += 1
            if attempt > args.attempts:
                raise RuntimeError("too many VM attempts; see the log in the bucket")
            adopted = (waiting_requests(prefix, {z for _, z, _ in targets})
                       if attempt == 1 and not args.fresh else {})
            holder = (storage_text(f"{remote}/lock") or "").strip()
            for qr, (zone, tpu_type, mode, state) in adopted.items():
                live[qr] = (zone, tpu_type, mode)
                print(f"adopted {state.lower()} {qr} ({tpu_type} in {zone}, {mode})", flush=True)
            # A VM already working (it holds the lock) is the winner; keep its
            # lock so no other VM starts on the same queue.
            running = holder if adopted.get(holder, ("",) * 4)[3] == "ACTIVE" else None
            if not running:
                # The VM that starts first takes this lock; any other exits at once.
                gcloud("storage", "rm", f"{remote}/lock", "--quiet", check=False)
            for tpu_type, zone, mode in ([] if running else targets):
                if (zone, tpu_type, mode) in live.values():
                    continue
                family = tpu_type.split("-")[0]
                tag = "od-" if mode == "on-demand" else ""
                qr = f"{prefix}{stamp}-{attempt}-{tag}{family}-{zone.split('-')[1]}{zone[-1]}"
                metadata = ",".join(f"{k}={v}" for k, v in {
                    "job": remote, "tpu-name": qr, "qr-name": qr, "tpu-zone": zone,
                    "model": job["model"], "image": args.image,
                    "max-model-len": MAX_MODEL_LEN[family], "tp": chips(tpu_type),
                    "max-hours": args.max_hours, "concurrency": args.concurrency}.items())
                try:
                    gcloud("compute", "tpus", "queued-resources", "create", qr, f"--zone={zone}",
                           f"--node-id={qr}", f"--accelerator-type={tpu_type}",
                           f"--runtime-version={RUNTIME[family]}",
                           # Cloud TPU takes only full scope URLs, not gcloud's aliases.
                           "--scopes=https://www.googleapis.com/auth/cloud-platform",
                           f"--metadata={metadata}",
                           f"--metadata-from-file=startup-script={HERE / 'vm_job.sh'}",
                           f"--valid-until-duration={int(args.wait_hours * 3600)}s",
                           *([] if mode == "on-demand" else ["--spot"]), "--async")
                    live[qr] = (zone, tpu_type, mode)
                    print(f"queued {qr} ({tpu_type} in {zone}, {mode})", flush=True)
                except RuntimeError as error:
                    print(f"{tpu_type} in {zone}: not queued: {str(error)[-200:]}", flush=True)
            if not live:
                raise RuntimeError("no target accepted a queued request")

            # Wait for one request to become active.
            winner, last = running, {}
            while winner is None:
                time.sleep(60)
                for qr, (zone, tpu_type, mode) in list(live.items()):
                    state = qr_state(qr, zone)
                    if state != last.get(qr):
                        print(f"{time.strftime('%H:%M')} {tpu_type} {zone} {mode} {state or 'gone'}",
                              flush=True)
                        last[qr] = state
                    if state == "ACTIVE":
                        winner = qr
                        break
                    if state not in WAITING and state != "UNKNOWN":
                        live.pop(qr)
                if winner is None and not live:
                    raise RuntimeError("every queued request failed or expired")
            cancel(keep=winner)
            zone, tpu_type, mode = live[winner]
            print(f"{winner} is active ({tpu_type} in {zone}, {mode}); labeling", flush=True)

            started, done_before, lost = time.time(), -1, 0
            while True:
                time.sleep(60)
                code = storage_text(f"{remote}/exit-code")
                state = qr_state(winner, zone)
                done = len((storage_text(f"{remote}/results.jsonl") or "").splitlines())
                if done != done_before:
                    print(f"{time.strftime('%H:%M')} {state or 'gone'}: {done}/{job['requests']} "
                          f"results in the bucket", flush=True)
                    done_before = done
                if code is not None:
                    break
                # Only two lost readings in a row, a minute apart, end the VM.
                lost = lost + 1 if state in (None, "SUSPENDING", "SUSPENDED", "FAILED") else 0
                if lost >= 2:
                    break
            hours = (time.time() - started) / 3600
            hours_total += hours
            cost += hours * chips(tpu_type) * CHIP_HOUR_ON_DEMAND[tpu_type.split("-")[0]]
            if code is not None:
                # The VM is kept either way, for fixes or a rerun on it;
                # delete it by hand once the run is complete.
                live.pop(winner, None)
                print(f"finished with exit code {code.strip()}; VM {winner} in {zone} is kept. "
                      f"Delete it with: gcloud compute tpus queued-resources delete {winner} "
                      f"--zone={zone} --force", flush=True)
                break
            if qr_state(winner, zone) == "ACTIVE":
                raise RuntimeError(f"{winner} reads ACTIVE again; not deleting it")
            qr_delete(winner, zone)
            live.pop(winner, None)
            print("the VM was taken back; queueing again", flush=True)
    except KeyboardInterrupt:
        print("interrupted; cancelling waiting requests (a running VM is kept)", flush=True)
        raise
    finally:
        cancel(keep=winner)
        for name in ("results.jsonl", "log.txt", "vllm.log"):
            gcloud("storage", "cp", f"{remote}/{name}", str(args.run / name), "--quiet", check=False)
        summary = {"vm": winner, "attempts": attempt,
                   "tpu_hours": round(hours_total, 3),
                   "on_demand_cost_ceiling_usd": round(cost, 2)}
        (args.run / "session.json").write_text(json.dumps(summary, indent=1))
        print(f"TPU time {hours_total:.2f} h; at most ${summary['on_demand_cost_ceiling_usd']} "
              f"at on-demand prices. Results in {args.run}", flush=True)


if __name__ == "__main__":
    main()
