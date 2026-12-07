"""Run one labeling queue on a TPU VM.

    python -m structure_labels.session runs/structure/pilot

The TPU is requested as Cloud TPU *queued resources*, spot and on-demand,
for several (TPU type, zone) targets at once. Nothing is charged while a
request waits. The first request that becomes active wins and the rest are
cancelled; a lock in the bucket makes sure only one VM ever works on the
queue. The VM's startup script (``vm_job.sh``) labels the queue and copies
logs and results to the bucket. When all its work is done and saved, the
VM deletes itself (and the session deletes it too, in case that failed).
If anything goes wrong before then, the VM is kept so the failure can be
fixed on it, and the session prints the command that deletes it. Prompts
too long for a v6e's context are left for a second VM with a longer one.
If spot capacity is taken back, the session queues again and the new VM
resumes from the results in the bucket. Requests for the
same run already waiting or running are adopted, not doubled. Ctrl-C
cancels waiting requests. TPU time and an on-demand cost ceiling (for the
time this session watched) are written to ``session.json``.

The bucket exists only for the run: the session creates it, and when no VM
is kept it copies everything in it to ``RUN/bucket``, checks every object's
hash, deletes it, and confirms nothing billable is left in the project.
After a kept VM is fixed and its rerun has deleted it, ``--cleanup`` does
the same.
"""

import argparse
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import time

# Your Google Cloud project and a bucket name for it (the bucket is created
# and deleted per run), e.g. LISTENARC_GCP_BUCKET=gs://my-listenarc-tpu.
PROJECT = os.environ.get("LISTENARC_GCP_PROJECT", "")
BUCKET = os.environ.get("LISTENARC_GCP_BUCKET", "")
BUCKET_LOCATION = "us-east1"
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
# after Gemma 4 31B's weights, which vLLM said holds at most 60,672 tokens; a
# v6e-8 holds 176,768.
MAX_MODEL_LEN = {"v6e-4": 57_344, "v6e-8": 73_728, "v5p-8": 73_728}
IMAGE = "vllm/vllm-tpu:gemma4"
SHIPPED = ("__init__.py", "validate.py", "prompt.py", "serve_client.py")
HERE = Path(__file__).resolve().parent
WAITING = {"CREATING", "ACCEPTED", "PROVISIONING", "WAITING_FOR_RESOURCES"}


def chips(tpu_type: str) -> int:
    family, size = tpu_type.split("-")
    # v5p sizes count TensorCores, two per chip; v6e sizes count chips.
    return int(size) // 2 if family == "v5p" else int(size)


def require_project() -> None:
    if not PROJECT or not BUCKET.startswith("gs://"):
        raise SystemExit("set LISTENARC_GCP_PROJECT and LISTENARC_GCP_BUCKET (gs://...)")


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
                mode = ("on-demand" if "-od-" in parts[0] else
                        "flex-start" if "-fs-" in parts[0] else "spot")
                found[parts[0]] = (zone, parts[2] if len(parts) > 2 and parts[2] else "v6e-4", mode,
                                   parts[1])
    return found


def unanswered(run: Path, results: str) -> list[int]:
    """Prompt lengths of the queue's requests with no successful result."""
    answered = {r["request_id"] for r in map(json.loads, filter(None, results.splitlines()))
                if "error" not in r}
    return [r["prompt_tokens"] for r in map(json.loads, (run / "queue.jsonl").read_text().splitlines())
            if r["request_id"] not in answered]


def fits(tpu_type: str, prompt_tokens: int) -> bool:
    # The same room for the chat template and answer as serve_client leaves.
    return prompt_tokens + 2048 + 1024 <= MAX_MODEL_LEN[tpu_type]


def ensure_bucket() -> None:
    if subprocess.run(["gcloud", "storage", "buckets", "describe", BUCKET, f"--project={PROJECT}"],
                      capture_output=True).returncode:
        # No soft delete: deleted objects and the deleted bucket are not kept
        # (and billed) for a week afterwards.
        gcloud("storage", "buckets", "create", BUCKET, f"--project={PROJECT}",
               f"--location={BUCKET_LOCATION}", "--uniform-bucket-level-access",
               "--soft-delete-duration=0")
        print(f"created {BUCKET}", flush=True)


def tpu_requests(prefix: str = "") -> dict[str, tuple[str, str]]:
    """Every queued request and TPU VM in the project, in any zone: name -> (state, zone)."""
    found = {}
    for kind, state in (("queued-resources", "state.state"), ("tpu-vm", "state")):
        out = gcloud("compute", "tpus", kind, "list", "--zone=-",
                     f"--format=value(name.basename(),name.segment(3),{state})")
        for line in out.splitlines():
            name, zone, value = (line.split("\t") + ["", ""])[:3]
            if name.startswith(prefix):
                found.setdefault(name, (value, zone))
    return found


def billable_leftovers() -> list[str]:
    """TPUs, VMs, disks and buckets still in the project."""
    found = [f"TPU {n} ({s}, {z})" for n, (s, z) in tpu_requests().items()]
    for kind in ("instances", "disks"):
        found += [f"Compute Engine {kind[:-1]} {n}" for n in
                  gcloud("compute", kind, "list", "--format=value(name)").split()]
    found += [f"bucket {n}" for n in gcloud("storage", "buckets", "list", f"--project={PROJECT}",
                                            "--format=value(name)").split()]
    return found


def bucket_objects() -> dict[str, tuple[str, str, str]]:
    """Every object in the bucket: name -> (generation, MD5, CRC32C).

    Large uploads are composite objects, which have no MD5, only CRC32C.

    A failed listing raises, so it is never mistaken for an empty bucket.
    """
    result = subprocess.run(["gcloud", "storage", "ls", "-r", "--json", f"{BUCKET}/**"],
                            capture_output=True, text=True)
    if result.returncode:
        if "matched no objects" in result.stderr:
            return {}
        raise RuntimeError(f"could not list {BUCKET}: {result.stderr.strip()[-300:]}")
    return {m["name"]: (str(m.get("generation")), m.get("md5Hash"), m.get("crc32c"))
            for m in (o["metadata"] for o in json.loads(result.stdout) if "metadata" in o)}


def archive_and_delete_bucket(run: Path) -> None:
    """Copy everything in the bucket to RUN/bucket, check it, then delete the bucket.

    The bucket is deleted only when every object is here with a matching
    hash and the bucket has not changed since it was copied.
    """
    if subprocess.run(["gcloud", "storage", "buckets", "describe", BUCKET, f"--project={PROJECT}"],
                      capture_output=True).returncode:
        print(f"{BUCKET} is already deleted", flush=True)
        return
    dest = run / "bucket"
    dest.mkdir(parents=True, exist_ok=True)
    for _ in range(3):
        objects = bucket_objects()
        if objects:
            gcloud("storage", "cp", "-r", f"{BUCKET}/*", str(dest), "--quiet")
        for name, (_, md5, crc32c) in objects.items():
            local = dest / name
            if not local.exists():
                intact = False
            elif md5:
                intact = base64.b64encode(hashlib.md5(local.read_bytes()).digest()).decode() == md5
            else:
                intact = f"crc32c_hash: {crc32c}" in gcloud("storage", "hash", str(local), "--skip-md5")
            if not intact:
                raise RuntimeError(f"{name} did not copy intact; {BUCKET} is kept")
        # Anything written while copying would be lost with the bucket.
        if bucket_objects() == objects:
            break
    else:
        raise RuntimeError(f"{BUCKET} kept changing while it was copied; it is kept")
    gcloud("storage", "rm", "-r", BUCKET, "--quiet")
    print(f"copied {len(objects)} objects to {dest} (hashes checked) and deleted {BUCKET}",
          flush=True)


def clean_up(run: Path, prefix: str, kept: str | None) -> None:
    """Archive and delete the bucket unless a VM is kept, then check the project."""
    deadline = time.time() + 15 * 60
    while True:
        stray = {n: v for n, v in tpu_requests(prefix).items() if n != kept}
        if not stray or time.time() > deadline:
            break
        # A delete sent while a request is still provisioning can be dropped,
        # and failed requests stay listed until deleted, so send it again.
        for name, (_, zone) in stray.items():
            qr_delete(name, zone)
        time.sleep(60)
    if stray:
        raise RuntimeError(f"TPU requests still present after 15 minutes: {stray}; delete "
                           f"them and rerun with --cleanup. {BUCKET} is kept.")
    # The bucket is shared: another run's TPU may still be reading or writing it.
    others = sorted(n for n in tpu_requests() if not n.startswith(prefix))
    if kept:
        print(f"{BUCKET} is kept while {kept} is: fix the VM and rerun the queue on it, "
              f"then run this session again with --cleanup", flush=True)
    elif others:
        print(f"{BUCKET} is kept: other runs' TPUs are still in the project ({', '.join(others)}); "
              f"run this session again with --cleanup when they are gone", flush=True)
    else:
        archive_and_delete_bucket(run)
    left = billable_leftovers()
    print("nothing billable is left in the project" if not left else
          "still in the project: " + "; ".join(left), flush=True)


def lock_winner(remote: str, active: str, live: dict, since: dict[str, float]) -> str | None:
    """The request doing the work once `active` is ACTIVE: the VM holding the
    job's start lock (another active VM deletes itself as a duplicate). An
    active VM that has not taken the lock within 15 minutes is taken as is."""
    holder = (storage_text(f"{remote}/lock") or "").strip()
    if holder in live:
        return holder
    since.setdefault(active, time.time())
    return active if not holder and time.time() - since[active] > 15 * 60 else None


def storage_text(path: str) -> str | None:
    out = subprocess.run(["gcloud", "storage", "cat", path], capture_output=True, text=True)
    return out.stdout if out.returncode == 0 else None


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--target", action="append", metavar="TYPE@ZONE[@on-demand|@flex-start]",
                        help="TPU type, zone and mode to queue for; repeat for several")
    parser.add_argument("--concurrency", type=int, default=16)
    parser.add_argument("--max-hours", type=float, default=6, help="labeling time limit on the VM")
    parser.add_argument("--wait-hours", type=float, default=12, help="how long a request may queue")
    parser.add_argument("--image", default=IMAGE)
    parser.add_argument("--attempts", type=int, default=8, help="VMs started, counting preemptions")
    parser.add_argument("--fresh", action="store_true",
                        help="ignore existing requests (for example ones queued with an older script)")
    parser.add_argument("--cleanup", action="store_true",
                        help="only copy the bucket here, delete it and check the project")
    args = parser.parse_args()
    require_project()
    prefix = f"label-{args.run.name}-"
    if args.cleanup:
        clean_up(args.run, prefix, kept=None)
        return

    targets = ([(*t.split("@")[:2], t.split("@")[2] if t.count("@") == 2 else "spot")
                for t in args.target] if args.target else list(TARGETS))
    job = json.loads((args.run / "job.json").read_text())
    remote = f"{BUCKET}/jobs/{args.run.name}"
    ensure_bucket()
    (args.run / "code.tgz").write_bytes(code_archive())
    for local in ("queue.jsonl", "job.json", "code.tgz"):
        gcloud("storage", "cp", str(args.run / local), f"{remote}/input/{local}", "--quiet")
    gcloud("storage", "rm", f"{remote}/exit-code", "--quiet", check=False)

    stamp = time.strftime("%m%d-%H%M")
    cost, hours_total, attempt = 0.0, 0.0, 0
    live: dict[str, tuple[str, str, str]] = {}  # request name -> (zone, TPU type, mode)
    winner, winner_zone, kept, vms = None, "", None, []
    print(f"{job['requests']} requests; results go to {remote}/results.jsonl", flush=True)

    cancelled: dict[str, str] = {}  # request name -> zone, until it is gone

    def cancel(keep=None):
        for qr, (zone, _, _) in list(live.items()):
            if qr != keep:
                qr_delete(qr, zone)
                cancelled[qr] = zone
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
                if attempt > 1:
                    gcloud("storage", "rm", f"{remote}/exit-code", "--quiet", check=False)
            for tpu_type, zone, mode in ([] if running else targets):
                if (zone, tpu_type, mode) in live.values():
                    continue
                family = tpu_type.split("-")[0]
                tag = {"on-demand": "od-", "flex-start": "fs-"}.get(mode, "")
                qr = f"{prefix}{stamp}-{attempt}-{tag}{family}-{zone.split('-')[1]}{zone[-1]}"
                metadata = ",".join(f"{k}={v}" for k, v in {
                    "job": remote, "tpu-name": qr, "qr-name": qr, "tpu-zone": zone,
                    "model": job["model"], "image": args.image,
                    "max-model-len": MAX_MODEL_LEN[tpu_type], "tp": chips(tpu_type),
                    "max-hours": args.max_hours, "concurrency": args.concurrency}.items())
                # Flex-start (Dynamic Workload Scheduler, preview) waits for
                # capacity, then runs unpreempted until --max-run-duration, at
                # half the on-demand price. It needs gcloud alpha. The run
                # duration leaves an hour for loading the model.
                provisioning = {"on-demand": [], "spot": ["--spot"], "flex-start": [
                    "--provisioning-model=flex-start",
                    f"--max-run-duration={int((args.max_hours + 1) * 3600)}s"]}[mode]
                try:
                    gcloud(*(["alpha"] if mode == "flex-start" else []),
                           "compute", "tpus", "queued-resources", "create", qr, f"--zone={zone}",
                           f"--node-id={qr}", f"--accelerator-type={tpu_type}",
                           f"--runtime-version={RUNTIME[family]}",
                           # Cloud TPU takes only full scope URLs, not gcloud's aliases.
                           "--scopes=https://www.googleapis.com/auth/cloud-platform",
                           f"--metadata={metadata}",
                           f"--metadata-from-file=startup-script={HERE / 'vm_job.sh'}",
                           f"--valid-until-duration={int(args.wait_hours * 3600)}s",
                           *provisioning, "--async")
                    live[qr] = (zone, tpu_type, mode)
                    print(f"queued {qr} ({tpu_type} in {zone}, {mode})", flush=True)
                except RuntimeError as error:
                    print(f"{tpu_type} in {zone}: not queued: {str(error)[-200:]}", flush=True)
            if not live:
                raise RuntimeError("no target accepted a queued request")

            # Wait for one request to become active.
            winner, last, active_since = running, {}, {}
            while winner is None:
                time.sleep(60)
                for qr, (zone, tpu_type, mode) in list(live.items()):
                    state = qr_state(qr, zone)
                    if state != last.get(qr):
                        print(f"{time.strftime('%H:%M')} {tpu_type} {zone} {mode} {state or 'gone'}",
                              flush=True)
                        last[qr] = state
                    if state == "ACTIVE":
                        winner = lock_winner(remote, qr, live, active_since)
                        if winner:
                            break
                        continue
                    if state not in WAITING and state != "UNKNOWN":
                        live.pop(qr)
                if winner is None and not live:
                    raise RuntimeError("every queued request failed or expired")
            cancel(keep=winner)
            zone, tpu_type, mode = live[winner]
            print(f"{winner} is active ({tpu_type} in {zone}, {mode}); labeling", flush=True)
            vms.append(winner)
            winner_zone = zone

            started, done_before, lost = time.time(), -1, 0
            while True:
                time.sleep(60)
                # A delete sent while a request is still provisioning can be
                # dropped; resend it until the request is gone.
                for qr, qr_zone in list(cancelled.items()):
                    if qr_state(qr, qr_zone) is None:
                        cancelled.pop(qr)
                    else:
                        qr_delete(qr, qr_zone)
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
            if code is not None and code.strip() != "0":
                # Something went wrong before the work was done: keep the VM
                # so it can be fixed there; a successful rerun deletes it.
                live.pop(winner, None)
                kept = winner
                print(f"exit code {code.strip()}; VM {winner} in {zone} is kept for a fix. "
                      f"Rerun on it with: sudo bash /tmp/label-job/run.sh. Delete it with: "
                      f"gcloud compute tpus queued-resources delete {winner} "
                      f"--zone={zone} --force", flush=True)
                break
            if code is not None:
                # The VM deletes itself; this covers a failed self-delete.
                qr_delete(winner, zone)
                live.pop(winner, None)
                left = unanswered(args.run, storage_text(f"{remote}/results.jsonl") or "")
                print(f"{winner} finished and is deleted; {len(left)} requests left", flush=True)
                if not left:
                    winner = None
                    break
                # The rest are too long for that VM's context.
                targets = [t for t in targets if fits(t[0], max(left))]
                if not targets:
                    raise RuntimeError(f"no target has the context for a {max(left)}-token prompt")
                winner = None
                continue
            if qr_state(winner, zone) == "ACTIVE":
                kept = winner
                raise RuntimeError(f"{winner} reads ACTIVE again; not deleting it")
            qr_delete(winner, zone)
            live.pop(winner, None)
            print("the VM was taken back; queueing again", flush=True)
    except KeyboardInterrupt:
        print("interrupted; cancelling waiting requests (a running VM is kept)", flush=True)
        raise
    finally:
        # A VM still working when the session stops early (Ctrl-C, an error
        # here) is kept, as is one kept for a fix; it may need the bucket.
        if winner and not kept and qr_state(winner, winner_zone) in ("ACTIVE", "UNKNOWN"):
            kept = winner
        cancel(keep=winner)
        for name in ("results.jsonl", "log.txt", "vllm.log"):
            gcloud("storage", "cp", f"{remote}/{name}", str(args.run / name), "--quiet", check=False)
        summary = {"vms": vms, "kept": kept, "attempts": attempt,
                   "tpu_hours": round(hours_total, 3),
                   "on_demand_cost_ceiling_usd": round(cost, 2)}
        (args.run / "session.json").write_text(json.dumps(summary, indent=1))
        print(f"TPU time {hours_total:.2f} h; at most ${summary['on_demand_cost_ceiling_usd']} "
              f"at on-demand prices. Results in {args.run}", flush=True)
        clean_up(args.run, prefix, kept)


if __name__ == "__main__":
    main()
